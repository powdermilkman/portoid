import Foundation
import PortoidTunnel

/// The unlock log (~/Library/Logs/Portoid/unlock.log): what Portoid did, never the PIN.
enum UnlockRequests {
    static func log(_ s: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Portoid/unlock.log")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }
}


/// The few things answering a prompt needs from the phone, over adb or (without debugging) as fixed
/// requests to Portoid's helper (Tunnel.java).
enum PromptPhone {
    case adb(String, Transport)
    case tunnel(Tunnel)

    private static func ask(_ t: Tunnel, _ request: String, then secret: String? = nil) async -> String? {
        await Task.detached {
            guard let s = try? t.open(request) else { return nil }
            defer { s.close() }
            if let secret { s.write(Data(secret.utf8)) }
            return s.read().map { String(decoding: $0, as: UTF8.self) }
        }.value
    }

    func promptUp() async -> Bool {
        switch self {
        case .adb(let adb, let t):
            let r = await run(adb, ["-s", t.serial, "shell", "dumpsys window windows | grep -c 'Window{.*BiometricPrompt}'"], timeout: 8)
            return (Int(r.out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) > 0
        case .tunnel(let t): return await Self.ask(t, "prompt-up") == "yes"
        }
    }
    func screenOff() async -> Bool {
        switch self {
        case .adb(_, let t): return await PhoneUnlocker.mainScreenOff(t)
        case .tunnel(let t): return await Self.ask(t, "screen") == "off"
        }
    }
    func setScreen(on: Bool) async {
        switch self {
        case .adb(let adb, let t):
            _ = await run(adb, ["-s", t.serial, "shell", "input -d 0 keyevent \(on ? "KEYCODE_WAKEUP" : "KEYCODE_SLEEP")"], timeout: 8)
        case .tunnel(let t): _ = await Self.ask(t, on ? "wake" : "sleep")
        }
    }
    func usePin() async -> String {
        switch self {
        case .adb(_, let t): return await Companion.promptUsePin(t)
        case .tunnel(let t): return await Self.ask(t, "use-pin") ?? "failed"
        }
    }
    func promptIds() async -> String {
        switch self {
        case .adb(_, let t): return await Companion.promptIds(t)
        case .tunnel(let t): return await Self.ask(t, "prompt-ids") ?? ""
        }
    }
    /// False if it wasn't typed: the system's own PIN entry didn't have focus.
    func type(pin: String) async -> Bool {
        switch self {
        case .adb(let adb, let t):
            // The PIN on adb's stdin, never on a command line, and only if the system's own PIN
            // entry has focus at that moment (checked in the same script, just before typing).
            let r = await runWithInput(adb, ["-s", t.serial, "shell"],
                                       input: PhoneUnlocker.guardedTyping(pin, requireTyping: true), timeout: 15)
            return !r.out.contains("pin-not-ready")
        case .tunnel(let t): return await Self.ask(t, "type-pin", then: pin) == "done"   // the helper checks the same
        }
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
    /// Without debugging: the helper sends the log lines, over one connection that stays open.
    private static var tunnel: Tunnel?
    private static var tunnelWatch: Tunnel.Stream?
    private static var tunnelRetry = Date.distantPast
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
        watchTunnel(device: device, sessions: sessions, catalog: catalog)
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
            guard let pkg = package(in: data) else { return }
            DispatchQueue.main.async {
                requested(by: pkg, device: device, sessions: sessions, catalog: catalog)
            }
        }
        do { try p.run() } catch { return }
        watcher = p
        watchedSerial = serial
    }

    nonisolated private static func package(in data: Data) -> String? {
        String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line -> String? in
            guard let a = line.range(of: "Package: ") else { return nil }
            return String(line[a.upperBound...].prefix { $0 != " " })
        }.last
    }

    private static func watchTunnel(device: DeviceManager, sessions: SessionManager, catalog: AppCatalog) {
        let want = device.current == nil && WindowTunnel.shared.transport != nil && !sessions.sessions.isEmpty
        guard want else { tunnelWatch?.close(); tunnelWatch = nil; tunnel = nil; return }
        guard tunnelWatch == nil, Date() > tunnelRetry else { return }
        tunnelRetry = Date().addingTimeInterval(20)
        Task { @MainActor in
            guard let line = await WindowTunnel.shared.request(), let t = Tunnel(line) else { return }
            let opened: Result<Tunnel.Stream, Error> = await Task.detached {
                Result { try t.findPhone(); return try t.open("prompts") }
            }.value
            guard case .success(let s) = opened else {
                if case .failure(let e) = opened { UnlockRequests.log("can't watch for fingerprint prompts without debugging: \(e)") }
                tunnelRetry = Date().addingTimeInterval(120)
                return
            }
            tunnel = t
            tunnelWatch = s
            UnlockRequests.log("watching for fingerprint prompts without debugging")
            Thread.detachNewThread {
                while let d = s.read() {
                    guard let pkg = package(in: d) else { continue }
                    DispatchQueue.main.async { requested(by: pkg, device: device, sessions: sessions, catalog: catalog) }
                }
                DispatchQueue.main.async { if tunnelWatch === s { tunnelWatch = nil; tunnel = nil } }
            }
        }
    }

    static func stop() { watcher?.terminate(); watcher = nil; tunnelWatch?.close(); tunnelWatch = nil }

    /// Tells the app's window what's going on, so it can say so over the app (see the viewer's
    /// unlock panel): "touchid", "entering", "sensor" or "done".
    static func tellWindow(_ pkg: String, _ state: String) {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("me.tinius.portoid.unlock"), object: pkg,
            userInfo: ["state": state], deliverImmediately: true)
    }

    static func requested(by pkg: String, device: DeviceManager, sessions: SessionManager, catalog: AppCatalog) {
        let phone: PromptPhone
        let t: Transport
        if let c = device.current, let adb = Tools.adb { phone = .adb(adb, c); t = c }
        else if let tunnel, let c = WindowTunnel.shared.transport { phone = .tunnel(tunnel); t = c }
        else { return }
        guard !busy, sessions.sessions.contains(where: { $0.app.package == pkg }) else { return }
        if let last = lastHandled[pkg], Date().timeIntervalSince(last) < 15 { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            // Apps check first (canAuthenticate) and ask a moment later: wait for the prompt itself.
            var up = false
            for _ in 0..<10 {
                if await phone.promptUp() { up = true; break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard up else { return }
            lastHandled[pkg] = Date()
            let app = catalog.apps.first { $0.package == pkg }?.name ?? "A phone app"
            @MainActor func touchSensorInstead(_ why: String) async {
                await phone.setScreen(on: true)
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
            let wasOff = await phone.screenOff()
            // Only now wake the phone's own screen (its display group sleeps apart from the windows'):
            // the prompt is drawn, and readable by the phone app, only while it's on. Not before
            // Touch ID: the locked phone would fall asleep again meanwhile, and sleep cancels the prompt.
            await phone.setScreen(on: true)
            var tapped = "no-prompt"
            for _ in 0..<8 {   // the prompt is only readable, and complete, once the screen has drawn it
                tapped = await phone.usePin()
                if tapped == "ok" || tapped == "off" { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            UnlockRequests.log("Use PIN: \(tapped)")
            if tapped != "ok" {
                // What the prompt looked like (SystemUI's labels only), to see why.
                let ids = await phone.promptIds()
                UnlockRequests.log("prompt: " + ids.split(separator: "\n").prefix(40).joined(separator: " | "))
            }
            // Never tap a guessed position: on the lock screen it could press anything.
            guard tapped == "ok" else { await touchSensorInstead("Use PIN: \(tapped)"); return }
            try? await Task.sleep(for: .milliseconds(800))
            guard await phone.type(pin: pin) else {
                UnlockRequests.log("didn't type the PIN: the PIN screen didn't have focus")
                await touchSensorInstead("PIN screen not focused"); return
            }
            UnlockRequests.log("entered the PIN for a fingerprint prompt")
            try? await Task.sleep(for: .milliseconds(1200))   // let the app move on first
            if wasOff {
                await phone.setScreen(on: false)
                UnlockRequests.log("turned the phone's screen back off")
            }
            tellWindow(pkg, "done")
        }
    }
}
