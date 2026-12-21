import Foundation

/// Runs `PhoneWindowsViewer --clipboard` (a windowless control-only session that keeps the
/// Mac and phone clipboards in step) while a phone is connected and the setting is on.
@MainActor
final class ClipboardSync {
    static let shared = ClipboardSync()
    private var process: Process?
    private var serial: String?
    private var failures = 0
    private var retryAfter = Date.distantPast

    /// Call on every poll with the current transport (nil when disconnected).
    func update(_ t: Transport?) {
        let wanted = Prefs.d.bool(forKey: Prefs.Key.shareClipboard) ? t : nil
        if let p = process, p.isRunning, serial == wanted?.serial { return }
        stop()
        guard let t = wanted, Date() >= retryAfter,
              let viewer = Bundle.main.url(forAuxiliaryExecutable: "PhoneWindowsViewer"),
              let server = Bundle.main.url(forResource: "scrcpy-server", withExtension: nil),
              let adb = Tools.adb else { return }
        let version = (try? String(contentsOf: server.appendingPathExtension("version"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "5.1"
        let p = Process()
        p.executableURL = viewer
        p.arguments = ["--clipboard", "--serial", t.serial, "--server", server.path,
                       "--server-version", version, "--adb", adb]
        let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PhoneWindows")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent("clipboard.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let fh = try? FileHandle(forWritingTo: logURL)
        p.standardOutput = fh
        p.standardError = fh
        p.standardInput = FileHandle.nullDevice
        let started = Date()
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                // Back off if it keeps dying right away; otherwise the next poll restarts it.
                if Date().timeIntervalSince(started) < 10 {
                    self.failures += 1
                    self.retryAfter = Date().addingTimeInterval(min(300, 20 * Double(self.failures)))
                } else {
                    self.failures = 0
                }
            }
        }
        do {
            try p.run()
            process = p
            serial = t.serial
        } catch {
            process = nil
        }
    }

    func stop() {
        if let p = process, p.isRunning { p.interrupt() }
        process = nil
        serial = nil
    }
}
