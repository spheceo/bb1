import AppKit
import BB1Core
import CoreAudio
import Foundation

/// "bb1 mic", the virtual microphone apps on this Mac record from (apps/mac/driver, inside bb1.app).
/// macOS only loads audio devices from a system folder, so putting it there asks for the admin password once.
/// Main thread, except `isUsable` and `device(uid:)`.
enum MicDriver {
    static let changed = Notification.Name("bb1.micDriverChanged")
    /// What apps record from, and the hidden device bb1 plays into (names from driver/bb1-mic.c).
    static let microphoneUID = "bb1 mic_UID"
    static let feedUID = "bb1 mic_2_UID"

    private static let folder = "/Library/Audio/Plug-Ins/HAL"
    private static let installed = URL(fileURLWithPath: folder + "/bb1-mic.driver", isDirectory: true)
    private static var bundled: URL? { Bundle.main.url(forResource: "bb1-mic", withExtension: "driver") }

    private static var busy = false
    private static var error: String?

    /// For Settings: "missing", "outdated", "installing", "ready" or "failed" (with why).
    /// nil: this copy of bb1 has no driver to install (`swift run`).
    static var status: (state: String, error: String?)? {
        let mine = bundled.flatMap(version), there = version(installed)
        if mine == nil && there == nil { return nil }
        if busy { return ("installing", nil) }
        if let error { return ("failed", error) }
        guard let there else { return ("missing", nil) }
        return (there < (mine ?? 0) ? "outdated" : "ready", nil)
    }

    static var isInstalled: Bool { version(installed) != nil }

    /// macOS has loaded it: a connected computer's microphone can be played into it. Any thread.
    static var isUsable: Bool { device(uid: feedUID) != nil }

    private static func version(_ driver: URL) -> Int? {
        let info = NSDictionary(contentsOf: driver.appendingPathComponent("Contents/Info.plist"))
        return (info?["CFBundleVersion"] as? String).flatMap(Int.init)
    }

    /// The device with this UID (hidden ones can only be found this way).
    static func device(uid: String) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var name = uid as CFString
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &name) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
        }
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    // MARK: Installing

    static func install() {
        guard let source = bundled else { return }
        run("""
            set -e
            mkdir -p \(folder)
            rm -rf \(installed.path)
            /usr/bin/ditto --noqtn \(Installer.quote(source.path)) \(installed.path)
            chown -R root:wheel \(installed.path)
            chmod -R go-w \(installed.path)
            /usr/bin/killall coreaudiod || true
            """, prompt: "bb1 wants to add a microphone called bb1 mic to this Mac.", expect: true)
    }

    static func remove() {
        run("""
            set -e
            rm -rf \(installed.path)
            /usr/bin/killall coreaudiod || true
            """, prompt: "bb1 wants to remove bb1 mic from this Mac.", expect: false)
    }

    /// Runs the script as root (macOS asks for the password), then waits for the device to come or go.
    /// Restarting coreaudiod makes macOS look at its audio devices again; sound stops for a second.
    private static func run(_ script: String, prompt: String, expect: Bool) {
        guard !busy else { return }
        busy = true
        error = nil
        notify()
        DispatchQueue.global(qos: .userInitiated).async {
            let failure = runAsAdmin(script, prompt: prompt)
            if failure == nil {
                let deadline = Date().addingTimeInterval(15)
                while isUsable != expect && Date() < deadline { usleep(250_000) }
            }
            let usable = isUsable
            DispatchQueue.main.async {
                busy = false
                switch failure {
                case .cancelled?: break
                case .failed(let why)?: error = why
                case nil:
                    if usable != expect { error = expect ? "It's installed, but macOS hasn't loaded it. Restart this Mac to finish." : "Restart this Mac to finish removing it." }
                }
                Log.info("mic: \(expect ? "install" : "remove"): \(failure.map { "\($0)" } ?? "done"), device \(usable ? "there" : "not there")")
                notify()
            }
        }
    }

    private enum Failure { case cancelled, failed(String) }

    private static func runAsAdmin(_ script: String, prompt: String) -> Failure? {
        func literal(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", "do shell script \(literal(script)) with prompt \(literal(prompt)) with administrator privileges"]
        let errors = Pipe()
        task.standardOutput = FileHandle.nullDevice
        task.standardError = errors
        do { try task.run() } catch { return .failed("Couldn't ask for the password: \(error.localizedDescription)") }
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        task.waitUntilExit()
        if task.terminationStatus == 0 { return nil }
        if text.contains("-128") { return .cancelled }
        Log.info("mic: the script failed: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
        return .failed("That didn't work. Try again, or look in the logs.")
    }

    private static func notify() { NotificationCenter.default.post(name: changed, object: nil) }
}
