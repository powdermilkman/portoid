import Foundation

/// The phone's own screen density (`wm density`: the override if one is set, else the physical one).
/// App windows must use exactly this: many apps (React Native ones like GasBuddy, Chime) measure
/// text with the main screen's density but draw it with the window's, so at any other density
/// their labels come out cut short ("HO…" for HOME).
enum PhoneDensity {
    nonisolated(unsafe) private static var cache: [String: (dpi: Int, at: Date)] = [:]
    private static let lock = NSLock()

    /// Cached for a minute; looked up (≈0.1 s) when missing.
    static func value(_ serial: String) -> Int? {
        if serial == "tunnel" { return last }   // no adb to ask (WindowTunnel): as last seen
        lock.lock(); let c = cache[serial]; lock.unlock()
        if let c, Date().timeIntervalSince(c.at) < 60 { return c.dpi }
        return lookup(serial)
    }

    /// Refreshes the cache off the main thread, so opening a window doesn't wait on adb.
    private static var last: Int? {
        let n = UserDefaults.standard.integer(forKey: "lastDensity")
        return n > 0 ? n : nil
    }

    static func refresh(_ serial: String) async {
        _ = await Task.detached { lookup(serial) }.value
    }

    @discardableResult
    private static func lookup(_ serial: String) -> Int? {
        guard let adb = Tools.adb else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = ["-s", serial, "shell", "wm density"]
        p.environment = Tools.environment
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 4, execute: killer)
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        killer.cancel()
        guard let dpi = parse(text) else { return nil }
        lock.lock(); cache[serial] = (dpi, Date()); lock.unlock()
        if last != dpi { UserDefaults.standard.set(dpi, forKey: "lastDensity") }
        return dpi
    }

    static func parse(_ text: String) -> Int? {
        func find(_ label: String) -> Int? {
            text.split(separator: "\n").first { $0.contains(label) }
                .flatMap { Int($0.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "") }
        }
        return find("Override density") ?? find("Physical density")
    }
}
