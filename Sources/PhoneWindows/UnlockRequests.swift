import Foundation

/// The unlock log (~/Library/Logs/PhoneWindows/unlock.log): what Portoid did, never the PIN.
enum UnlockRequests {
    static func log(_ s: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PhoneWindows/unlock.log")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }
}


/// Fingerprint prompts for apps in Portoid windows. Android shows the prompt on the phone's own
/// screen, which is usually asleep while windows keep the phone "awake", so it times out unseen.
/// Found from the phone's log (BiometricService names the app as it checks the request), then:
/// screen on, Touch ID on the Mac, "Use PIN" on the prompt and the saved PIN.
@MainActor
enum FingerprintPrompts {
    private static var watcher: Process?
    private static var watchedSerial: String?
    private static var lastHandled: [String: Date] = [:]
    private static var busy = false
    private static var cleaned = false

    /// Called every few seconds and whenever a window opens: a log watcher runs while any window is open.
    static func keepWatching(device: DeviceManager, sessions: SessionManager, catalog: AppCatalog) {
        if !cleaned {
            // Watchers left behind by an earlier Portoid that didn't quit cleanly.
            cleaned = true
            let k = Process()
            k.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            k.arguments = ["-f", "logcat -T 1 -v brief BiometricService/PreAuthInfo"]
            try? k.run(); k.waitUntilExit()
        }
        let serial = device.current?.serial
        let want = serial != nil && !sessions.sessions.isEmpty
        if want, watcher?.isRunning == true, watchedSerial == serial { return }
        watcher?.terminate(); watcher = nil
        guard want, let serial, let adb = Tools.adb else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        // Only new lines (-T 1), only this one tag: next to nothing to send.
        p.arguments = ["-s", serial, "logcat", "-T", "1", "-v", "brief", "BiometricService/PreAuthInfo:D", "*:S"]
        p.environment = Tools.environment
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            // End of stream (the phone dropped off): stop, or this would be called in a tight loop.
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            let text = String(data: data, encoding: .utf8) ?? ""
            let packages = text.split(separator: "\n").compactMap { line -> String? in
                guard let a = line.range(of: "Package: ") else { return nil }
                return String(line[a.upperBound...].prefix { $0 != " " })
            }
            guard let pkg = packages.last else { return }
            DispatchQueue.main.async {
                requested(by: pkg, device: device, sessions: sessions, catalog: catalog)
            }
        }
        do { try p.run() } catch { return }
        watcher = p
        watchedSerial = serial
    }

    static func stop() { watcher?.terminate(); watcher = nil }

    /// Tells the app's window what's going on, so it can say so over the app (see the viewer's
    /// unlock panel): "touchid", "entering", "sensor" or "done".
    static func tellWindow(_ pkg: String, _ state: String) {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("me.tinius.phonewindows.unlock"), object: pkg,
            userInfo: ["state": state], deliverImmediately: true)
    }

    static func requested(by pkg: String, device: DeviceManager, sessions: SessionManager, catalog: AppCatalog) {
        guard !busy, let t = device.current, let adb = Tools.adb,
              sessions.sessions.contains(where: { $0.app.package == pkg }) else { return }
        if let last = lastHandled[pkg], Date().timeIntervalSince(last) < 15 { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            // Apps check first (canAuthenticate) and ask a moment later: wait for the prompt itself.
            var up = false
            for _ in 0..<10 {
                let r = await run(adb, ["-s", t.serial, "shell", "dumpsys window windows | grep -c 'Window{.*BiometricPrompt}'"], timeout: 8)
                if (Int(r.out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) > 0 { up = true; break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard up else { return }
            lastHandled[pkg] = Date()
            let app = catalog.apps.first { $0.package == pkg }?.name ?? "A phone app"
            @MainActor func touchSensorInstead(_ why: String) async {
                _ = await run(adb, ["-s", t.serial, "shell", "input -d 0 keyevent KEYCODE_WAKEUP"], timeout: 8)
                tellWindow(pkg, "sensor")
                UnlockRequests.log("fingerprint prompt from a window: \(why)")
                SharedFromPhone.notify("Touch the fingerprint sensor on your phone",
                                       "\(app) is asking for your fingerprint. The prompt is on the phone’s screen.")
            }
            guard Prefs.d.bool(forKey: Prefs.Key.unlockOnRequest), PINVault.has(t.deviceKey) else {
                await touchSensorInstead("no PIN saved"); return
            }
            UnlockRequests.log("fingerprint prompt from a window: asking for Touch ID")
            tellWindow(pkg, "touchid")
            let pin: String
            do {
                pin = try await Task.detached {
                    try PINVault.read(t.deviceKey, reason: "confirm it’s you for \(app) on your \(t.displayName)")
                }.value
            } catch {
                UnlockRequests.log("Touch ID cancelled"); tellWindow(pkg, "done"); return
            }
            guard pin.allSatisfy({ $0.isLetter || $0.isNumber }) else { tellWindow(pkg, "done"); return }
            tellWindow(pkg, "entering")
            // Put the phone's own screen back the way it was afterwards: apps in windows keep
            // running with it off, and it shouldn't stay lit in a pocket.
            let wasOff = await PhoneUnlocker.mainScreenOff(t)
            // Only now wake the phone's own screen (its display group sleeps apart from the windows'):
            // the prompt is drawn, and readable by the phone app, only while it's on. Not before
            // Touch ID: the locked phone would fall asleep again meanwhile, and sleep cancels the prompt.
            _ = await run(adb, ["-s", t.serial, "shell", "input -d 0 keyevent KEYCODE_WAKEUP"], timeout: 8)
            var tapped = "no-prompt"
            for _ in 0..<8 {   // the prompt is only readable, and complete, once the screen has drawn it
                tapped = await Companion.promptUsePin(t)
                if tapped == "ok" || tapped == "off" { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            UnlockRequests.log("Use PIN: \(tapped)")
            if tapped != "ok" {
                // What the prompt looked like (SystemUI's labels only), to see why.
                let ids = await Companion.promptIds(t)
                UnlockRequests.log("prompt: " + ids.split(separator: "\n").prefix(40).joined(separator: " | "))
            }
            // Never tap a guessed position: on the lock screen it could press anything.
            guard tapped == "ok" else { await touchSensorInstead("Use PIN: \(tapped)"); return }
            try? await Task.sleep(for: .milliseconds(800))
            // The PIN on adb's stdin, never on a command line, and only if the system's own PIN
            // entry has focus at that moment (checked in the same script, just before typing).
            let r = await runWithInput(adb, ["-s", t.serial, "shell"],
                                       input: PhoneUnlocker.guardedTyping(pin, requireTyping: true), timeout: 15)
            if r.out.contains("pin-not-ready") {
                UnlockRequests.log("didn't type the PIN: the PIN screen didn't have focus")
                await touchSensorInstead("PIN screen not focused"); return
            }
            UnlockRequests.log("entered the PIN for a fingerprint prompt")
            try? await Task.sleep(for: .milliseconds(1200))   // let the app move on first
            if wasOff {
                _ = await run(adb, ["-s", t.serial, "shell", "input -d 0 keyevent KEYCODE_SLEEP"], timeout: 8)
                UnlockRequests.log("turned the phone's screen back off")
            }
            tellWindow(pkg, "done")
        }
    }
}
