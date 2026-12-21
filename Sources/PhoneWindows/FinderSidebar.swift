import Foundation

/// The phone in Finder's sidebar (Locations), served by the PhoneFiles extension.
///
/// Finder labels a File Provider location with the file name of the app that contains the
/// extension, so the extension lives in a small background helper (PortoidPlace.app, inside
/// Portoid.app) that is copied to ~/Library/Application Support/Portoid/Places/<phone name>.app.
/// Portoid runs that copy for as long as it runs and tells it, over stdin, to add the phone, look
/// for changes (every poll) or remove it. If Portoid quits or crashes the helper's stdin closes and
/// it takes the phone out of Finder itself. The adb connection to use is passed through the shared
/// app-group defaults.
@MainActor
enum FinderSidebar {
    static let group = Bundle.main.object(forInfoDictionaryKey: "PortoidAppGroup") as? String ?? ""   // <Team ID>.me.tinius.phonewindows, set by build.sh
    private static var registered: Set<String> = []
    private static var helper: Process?
    private static var helperIn: FileHandle?
    private static var helperName: String?
    static var lastError: String?

    static func domainID(_ t: Transport) -> String { t.deviceKey.replacingOccurrences(of: "/", with: "_") }

    static func update(_ t: Transport?) {
        guard Prefs.d.bool(forKey: Prefs.Key.finderSidebar) else { return }
        guard let t else { return }
        let id = domainID(t)
        UserDefaults(suiteName: group)?.set(t.serial, forKey: "serial." + id)
        guard ensureHelper(named: t.displayName) else { return }
        if !registered.contains(id) {
            registered.insert(id)
            send("add\t\(id)\t\(t.displayName)")
        }
        send("signal\t\(id)")
    }

    /// Setting turned off: take the phone out of Finder.
    static func removeAll() {
        send("remove")
        registered.removeAll()
    }

    /// Quitting: close the helper's input; it removes the phone from Finder and exits. Waits up to
    /// 3 s so it's done before Portoid is gone.
    nonisolated static func removeAllAndWait() {
        MainActor.assumeIsolated {
            guard let p = helper else { return }
            try? helperIn?.close()
            let deadline = Date().addingTimeInterval(3)
            while p.isRunning && Date() < deadline { usleep(50_000) }
            helper = nil; helperIn = nil; registered.removeAll()
        }
    }

    // MARK: Helper

    private static var placesDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Portoid/Places", isDirectory: true)
    }
    private static var template: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Library/Places/PortoidPlace.app")
    }

    /// Makes sure the helper copy named after the phone exists, is current, and is running.
    private static func ensureHelper(named name: String) -> Bool {
        // A file name can't contain "/"; Finder shows ":" in a file name as "/", so the label still matches.
        let file = name.replacingOccurrences(of: "/", with: ":")
        if let p = helper, p.isRunning, helperName == file { return true }
        if helper != nil { removeAllAndWait() }

        let fm = FileManager.default
        let dest = placesDir.appendingPathComponent(file + ".app")
        do {
            // The app used to be called Mullion: its helper copies lived under Mullion/Places.
            let oldDir = placesDir.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Mullion")
            if fm.fileExists(atPath: oldDir.path) {
                for old in (try? fm.contentsOfDirectory(at: oldDir.appendingPathComponent("Places"), includingPropertiesForKeys: nil)) ?? []
                where old.pathExtension == "app" { unregister(old) }
                try? fm.removeItem(at: oldDir)
            }
            try fm.createDirectory(at: placesDir, withIntermediateDirectories: true)
            // Keep Spotlight from listing the copies as apps.
            fm.createFile(atPath: placesDir.appendingPathComponent(".metadata_never_index").path, contents: nil)
            // One phone at a time: drop copies under other names (an old or renamed phone).
            for old in (try? fm.contentsOfDirectory(at: placesDir, includingPropertiesForKeys: nil)) ?? []
            where old.pathExtension == "app" && old.lastPathComponent != dest.lastPathComponent {
                unregister(old)
                try? fm.removeItem(at: old)
            }
            if version(of: dest) != version(of: template) {
                try? fm.removeItem(at: dest)
                try fm.copyItem(at: template, to: dest)
                register(dest)
                log("helper copied as \(dest.lastPathComponent)")
            }
        } catch {
            lastError = error.localizedDescription
            log("helper copy failed: \(error)")
            return false
        }

        let p = Process()
        p.executableURL = dest.appendingPathComponent("Contents/MacOS/PortoidPlace")
        let input = Pipe()
        p.standardInput = input
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { proc in
            Task { @MainActor in
                if helper === proc { helper = nil; helperIn = nil; registered.removeAll() }
            }
        }
        do { try p.run() } catch {
            lastError = error.localizedDescription
            log("helper start failed: \(error)")
            return false
        }
        helper = p; helperIn = input.fileHandleForWriting; helperName = file
        registered.removeAll()
        lastError = nil
        return true
    }

    private static func send(_ line: String) {
        guard let h = helperIn else { return }
        do { try h.write(contentsOf: Data((line + "\n").utf8)) } catch { log("helper write failed: \(error)") }
    }

    private static func version(of app: URL) -> String? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleVersion"] as? String
    }

    private static let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    /// Tell macOS about the copy and its Finder extension right away.
    private static func register(_ app: URL) {
        runQuietly(lsregister, ["-f", app.path])
        runQuietly("/usr/bin/pluginkit", ["-a", app.appendingPathComponent("Contents/PlugIns/PhoneFiles.appex").path])
    }
    private static func unregister(_ app: URL) {
        runQuietly("/usr/bin/pluginkit", ["-r", app.appendingPathComponent("Contents/PlugIns/PhoneFiles.appex").path])
        runQuietly(lsregister, ["-u", app.path])
    }
    private static func runQuietly(_ tool: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    nonisolated static func log(_ s: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PhoneWindows/finder.log")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }
}
