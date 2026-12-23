import BB1Core
import CoreAudio
import Foundation

/// Plays a connected computer's microphone into the hidden half of "bb1 mic", so apps on this Mac hear it.
/// It opens that one device by its UID and nothing else, so it can't end up on the speakers.
final class MicPlayer {
    private let queue = DispatchQueue(label: "bb1.mic", qos: .userInitiated)
    private let buffer = AudioJitterBuffer()
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var wanted = false
    /// When the device last asked for sound; if it stops asking (macOS restarted its audio), it's opened again.
    private let lastAskedUs = Locked<UInt64>(0)
    private var packets = 0
    private var statsUs: UInt64 = 0

    /// `done` (on the player's queue): nil when it's playing, else why not.
    func start(_ done: @escaping (String?) -> Void) {
        queue.async {
            self.wanted = true
            self.buffer.clear()
            done(self.open())
        }
    }

    func stop() {
        queue.async {
            self.wanted = false
            self.close()
            self.buffer.clear()
        }
    }

    /// `pcm` is 240 frames of 16-bit mono. Each packet comes twice; the buffer drops the second one.
    func receive(seq: UInt32, pcm: Data) {
        queue.async {
            guard self.wanted else { return }
            var stereo = [Int16](repeating: 0, count: MicFormat.framesPerPacket * 2)
            pcm.withUnsafeBytes { raw in
                for i in 0..<min(raw.count / 2, MicFormat.framesPerPacket) {
                    let v = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                    stereo[i * 2] = v
                    stereo[i * 2 + 1] = v
                }
            }
            stereo.withUnsafeBufferPointer { self.buffer.write(seq: seq, $0) }
            self.packets += 1
            self.check()
        }
    }

    private func check() {
        let now = Clock.nowUs()
        let asked = lastAskedUs.get
        if now > asked, now - asked > 2_000_000 {
            Log.info("mic: bb1 mic stopped asking for sound; opening it again")
            close()
            _ = open()
        }
        if statsUs == 0 { statsUs = now }
        if now - statsUs > 10_000_000 {
            let s = buffer.takeStats()
            Log.info("mic: \(packets) packets in 10 s, \(s.concealed) gaps, \(s.underruns) dry, \(s.skipped) skipped, buffer \(s.bufferMs) ms")
            packets = 0
            statsUs = now
        }
    }

    private func open() -> String? {
        guard ioProc == nil else { return nil }
        lastAskedUs.with { $0 = Clock.nowUs() } // the next try is 2 s from now
        guard let id = MicDriver.device(uid: MicDriver.feedUID) else { return "bb1 mic isn't installed there." }
        let buffer = self.buffer, asked = self.lastAskedUs, scratch = Scratch()
        var proc: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcIDWithBlock(&proc, id, nil) { _, _, _, output, _ in
            asked.with { $0 = Clock.nowUs() }
            for out in UnsafeMutableAudioBufferListPointer(output) {
                guard let data = out.mData?.assumingMemoryBound(to: Float.self), out.mNumberChannels > 0 else { continue }
                let channels = Int(out.mNumberChannels)
                let frames = Int(out.mDataByteSize) / (MemoryLayout<Float>.size * channels)
                var done = 0
                while done < frames {
                    let n = min(frames - done, Scratch.frames)
                    buffer.read(left: scratch.left, right: scratch.right, frames: n)
                    for i in 0..<n {
                        for c in 0..<channels { data[(done + i) * channels + c] = scratch.left[i] }
                    }
                    done += n
                }
            }
        }
        guard status == noErr, let proc else {
            Log.info("mic: couldn't open bb1 mic (error \(status))")
            return "bb1 mic didn't open (error \(status))."
        }
        status = AudioDeviceStart(id, proc)
        guard status == noErr else {
            AudioDeviceDestroyIOProcID(id, proc)
            Log.info("mic: couldn't start bb1 mic (error \(status))")
            return "bb1 mic didn't start (error \(status))."
        }
        device = id
        ioProc = proc
        Log.info("mic: playing into bb1 mic")
        return nil
    }

    private func close() {
        guard let ioProc else { return }
        AudioDeviceStop(device, ioProc)
        AudioDeviceDestroyIOProcID(device, ioProc)
        self.ioProc = nil
        device = AudioObjectID(kAudioObjectUnknown)
        Log.info("mic: closed bb1 mic")
    }

    /// Room for the audio thread to work in, so it never allocates.
    private final class Scratch {
        static let frames = 4096
        let left = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        deinit { left.deallocate(); right.deallocate() }
    }
}

/// `bb1 mic listen [seconds]`: records from "bb1 mic" as any app would and says what it heard. For tests.
enum MicListener {
    static func run(seconds: Double) -> Never {
        guard let id = MicDriver.device(uid: MicDriver.microphoneUID) else {
            print("FAIL: there's no bb1 mic on this Mac"); exit(1)
        }
        let heard = Locked<[Float]>([])
        var proc: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcIDWithBlock(&proc, id, nil) { _, input, _, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let b = buffers.first, let data = b.mData?.assumingMemoryBound(to: Float.self), b.mNumberChannels > 0 else { return }
            let channels = Int(b.mNumberChannels)
            let frames = Int(b.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            heard.with { h in for i in 0..<frames { h.append(data[i * channels]) } }
        }
        guard status == noErr, let proc else { print("FAIL: couldn't open bb1 mic (error \(status))"); exit(1) }
        status = AudioDeviceStart(id, proc)
        guard status == noErr else { print("FAIL: couldn't start bb1 mic (error \(status))"); exit(1) }
        Thread.sleep(forTimeInterval: seconds)
        AudioDeviceStop(id, proc)
        AudioDeviceDestroyIOProcID(id, proc)

        let samples = heard.get
        guard !samples.isEmpty else { print("FAIL: bb1 mic gave no sound at all"); exit(1) }
        let power = samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)
        // How much of it is MicCapture's test tone, in half-second pieces (so a short gap doesn't hide it).
        let size = 24_000
        var tone = 0.0, pieces = 0
        for start in stride(from: 0, through: samples.count - size, by: size) {
            var re = 0.0, im = 0.0, total = 0.0
            for i in 0..<size {
                let v = Double(samples[start + i]), angle = 2 * Double.pi * MicCapture.toneHz * Double(i) / AudioFormat.sampleRate
                re += v * cos(angle); im += v * sin(angle); total += v * v
            }
            if total > 0 { tone += 2 * (re * re + im * im) / (Double(size) * total) }
            pieces += 1
        }
        let share = pieces > 0 ? tone / Double(pieces) : 0
        print(String(format: "heard %.1f s, level %.1f dB, %.0f%% test tone",
                     Double(samples.count) / AudioFormat.sampleRate, 10 * log10(max(power, 1e-12)), share * 100))
        exit(power > 1e-9 ? (share > 0.8 ? 0 : 2) : 3)
    }
}
