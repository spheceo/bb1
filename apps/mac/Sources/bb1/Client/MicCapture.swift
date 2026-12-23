import AVFoundation
import BB1Core
import CoreAudio
import CoreMedia

/// This Mac's microphone (the one picked in System Settings → Sound), in 5 ms chunks of 16-bit mono at 48 kHz.
/// Follows the choice when it changes (AirPods come and go).
final class MicCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    /// Each 240-frame chunk (on the capture's queue).
    var onChunk: ((Data) -> Void)?
    /// It can't be opened, and why.
    var onFailed: ((String) -> Void)?
    /// Send a steady tone instead of the microphone (`bb1 client --headless --mic-tone`), for tests.
    var useTone = false
    static let toneHz = 440.0

    /// Opening and closing; separate from the samples, because stopping waits for the last of those.
    private let control = DispatchQueue(label: "bb1.mic.control", qos: .userInitiated)
    private let samples = DispatchQueue(label: "bb1.mic.samples", qos: .userInteractive)
    private var session: AVCaptureSession?
    private var deviceID: String?
    private var running = false
    private var observers: [NSObjectProtocol] = []
    private var pending = Data()          // samples queue
    private var loggedFormat = false      // samples queue
    private var toneTimer: DispatchSourceTimer?

    func start() {
        control.async {
            guard !self.running else { return }
            self.running = true
            if self.useTone { self.startTone(); return }
            _ = MicCapture.watchDefaultInput
            let center = NotificationCenter.default
            for name in [MicCapture.inputChanged, AVCaptureDevice.wasDisconnectedNotification] {
                self.observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.reopenSoon(force: false)
                })
            }
            self.observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: nil, queue: nil) { [weak self] n in
                guard let self else { return }
                let failed = n.object as? AVCaptureSession
                Log.info("mic: capture stopped: \((n.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "?")")
                self.control.async { if failed === self.session { self.reopenSoon(force: true) } }
            })
            self.open()
        }
    }

    func stop() {
        control.async {
            guard self.running else { return }
            self.running = false
            self.observers.forEach(NotificationCenter.default.removeObserver)
            self.observers.removeAll()
            self.toneTimer?.cancel()
            self.toneTimer = nil
            self.close()
        }
    }

    // MARK: The microphone (control queue)

    /// The default microphone, but never bb1 mic itself: that would send the other computer's idea of silence back.
    private static func pick() -> AVCaptureDevice? {
        let device = AVCaptureDevice.default(for: .audio)
        if let device, device.uniqueID != MicDriver.microphoneUID { return device }
        return AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
            .devices.first { $0.uniqueID != MicDriver.microphoneUID }
    }

    private func open() {
        guard let device = MicCapture.pick() else { onFailed?("This Mac has no microphone."); return }
        let session = AVCaptureSession()
        do {
            let input = try AVCaptureDeviceInput(device: device)
            let output = AVCaptureAudioDataOutput()
            output.audioSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: AudioFormat.sampleRate, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            guard session.canAddInput(input), session.canAddOutput(output) else {
                onFailed?("\(device.localizedName) couldn't be opened.")
                return
            }
            session.addInput(input)
            session.addOutput(output)
            output.setSampleBufferDelegate(self, queue: samples)
        } catch {
            Log.info("mic: couldn't open \(device.localizedName): \(error.localizedDescription)")
            onFailed?("\(device.localizedName) couldn't be opened.")
            return
        }
        self.session = session
        deviceID = device.uniqueID
        session.startRunning()
        Log.info("mic: capturing (\(device.localizedName))")
    }

    private func close() {
        guard let session else { return }
        session.stopRunning()
        self.session = nil
        deviceID = nil
        samples.async { self.pending.removeAll(); self.loggedFormat = false }
        Log.info("mic: capture closed")
    }

    /// A moment later: a device that was just plugged in or out isn't settled yet.
    private func reopenSoon(force: Bool) {
        control.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.running else { return }
            guard force || self.session == nil || MicCapture.pick()?.uniqueID != self.deviceID else { return }
            self.close()
            self.open()
        }
    }

    // MARK: Samples

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              let block = CMSampleBufferGetDataBuffer(sample) else { return }
        if !loggedFormat {
            loggedFormat = true
            Log.info("mic: \(Int(asbd.mSampleRate)) Hz, \(asbd.mChannelsPerFrame) ch, \(asbd.mBitsPerChannel) bit")
        }
        guard asbd.mSampleRate == AudioFormat.sampleRate, asbd.mChannelsPerFrame == 1, asbd.mBitsPerChannel == 16 else { return }
        var data = Data(count: CMBlockBufferGetDataLength(block))
        let copied = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count, destination: base) == noErr
        }
        if copied { add(data) }
    }

    private func add(_ data: Data) {
        pending.append(data)
        while pending.count >= MicFormat.bytesPerPacket {
            onChunk?(Data(pending.prefix(MicFormat.bytesPerPacket)))
            pending = Data(pending.dropFirst(MicFormat.bytesPerPacket))
        }
    }

    // MARK: Test tone

    private func startTone() {
        var sent = 0
        let start = Clock.nowUs()
        let timer = DispatchSource.makeTimerSource(queue: samples)
        timer.schedule(deadline: .now(), repeating: 0.005, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            let due = Int(Double(Clock.nowUs() - start) / 1_000_000 * AudioFormat.sampleRate) / MicFormat.framesPerPacket
            while sent < due {
                var chunk = [Int16](repeating: 0, count: MicFormat.framesPerPacket)
                for i in chunk.indices {
                    let t = Double(sent * MicFormat.framesPerPacket + i) / AudioFormat.sampleRate
                    chunk[i] = Int16(sin(2 * .pi * MicCapture.toneHz * t) * 8000)
                }
                sent += 1
                self?.onChunk?(chunk.withUnsafeBufferPointer { Data(buffer: $0) })
            }
        }
        timer.resume()
        toneTimer = timer
        Log.info("mic: sending a test tone")
    }

    // MARK: Which microphone is picked

    private static let inputChanged = Notification.Name("bb1.defaultInputChanged")
    /// One listener for the app's lifetime, set up the first time a microphone is used.
    private static let watchDefaultInput: Void = {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .global()) { _, _ in
            NotificationCenter.default.post(name: inputChanged, object: nil)
        }
    }()
}
