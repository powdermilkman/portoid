import AppKit

/// The Portoid companion app on the phone (companion/): a notification listener plus a
/// command receiver only the adb shell can call. It lets the Mac reply to notifications and
/// press their buttons. Installed and kept up to date by the launcher.
@MainActor
enum Companion {
    nonisolated static let package = "me.tinius.portoid.companion"
    /// The bundled app's version (written by build.sh from companion/AndroidManifest.xml).
    static let versionCode: Int = {
        guard let url = Bundle.main.url(forResource: "companion", withExtension: "version"),
              let s = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }()
    private static var ready: Set<String> = []     // serials checked this run
    private static var checking = false

    static func isReady(_ t: Transport) -> Bool { ready.contains(t.serial) }

    /// Install or update the app and turn on its notification access, once per connection.
    static func ensure(_ t: Transport) async {
        guard Prefs.d.bool(forKey: Prefs.Key.quickReply), !ready.contains(t.serial), !checking,
              let adb = Tools.adb,
              let apk = Bundle.main.url(forResource: "companion", withExtension: "apk") else { return }
        checking = true
        defer { checking = false }
        let s = t.serial
        let info = await run(adb, ["-s", s, "shell", "dumpsys package \(package) | grep -m1 versionCode="], timeout: 15)
        let installed = Int(info.out.components(separatedBy: "versionCode=").dropFirst().first?
            .prefix { $0.isNumber } ?? "") ?? 0
        _ = await run(adb, ["-s", s, "shell", Migration.phoneCommand()], timeout: 30)
        if installed < versionCode {
            let r = await run(adb, ["-s", s, "install", "-r", apk.path], timeout: 120)
            guard r.combined.contains("Success") || r.combined.contains("complete") else {
                NotificationForwarder.log("companion install failed: \(r.combined)")
                return
            }
            NotificationForwarder.log("companion installed (v\(versionCode))")
        }
        _ = await run(adb, ["-s", s, "shell", "cmd notification allow_listener \(package)/\(package).Listener"], timeout: 15)
        // Notifications Android marks sensitive (one-time codes, some messages) in full, not redacted.
        _ = await run(adb, ["-s", s, "shell", "appops set \(package) RECEIVE_SENSITIVE_NOTIFICATIONS allow"], timeout: 15)
        // Keep Android from stopping it in the background (Doze), so notifications arrive promptly.
        _ = await run(adb, ["-s", s, "shell", "cmd deviceidle whitelist +\(package)"], timeout: 15)
        await keepAwake(t)
        // Caller photos, labels and companies for calls.
        _ = await run(adb, ["-s", s, "shell", "pm grant \(package) android.permission.READ_CONTACTS"], timeout: 15)
        await setCalls(t)
        await PhoneHotspot.shared.setup(t)
        if (await command(t, ["--es", "cmd", "ping"]))?.text == "connected" {
            ready.insert(s)
        } else {
            NotificationForwarder.log("companion not connected yet")
        }
    }

    /// Register (or not) the companion as Telecom's call companion, so it can see and control calls.
    /// Telecom forgets this override when it restarts, so it's set again on every connection.
    /// Bluetooth hotspot requests: give the phone app the shared secret (nil switches it off).
    static func hotspotBluetooth(_ t: Transport, secret: Data?) async -> String? {
        if let secret {
            return await command(t, ["--es", "cmd", "hotspot-ble", "--es", "secret64", secret.base64EncodedString()])?.text
        }
        return await command(t, ["--es", "cmd", "hotspot-ble-off"])?.text
    }

    static func setCalls(_ t: Transport) async {
        guard let adb = Tools.adb else { return }
        let on = Prefs.d.bool(forKey: Prefs.Key.callsOnMac)
        // Telecom only binds a non-dialer call service whose app may manage ongoing calls (an
        // app op, which the shell can set; watch apps get it by pairing).
        let op = on ? "allow" : "default"
        // The companion override list keeps duplicates, so add only when missing (Telecom
        // forgets it on restart).
        let has = await run(adb, ["-s", t.serial, "shell", "dumpsys telecom | grep DefaultCallCompanionApps"], timeout: 15)
            .out.contains(package)
        var cmd = "appops set \(package) MANAGE_ONGOING_CALLS \(op)"
        if on && !has { cmd += "; cmd telecom add-or-remove-call-companion-app \(package) 1" }
        if !on && has { cmd += "; cmd telecom add-or-remove-call-companion-app \(package) 0" }
        _ = await run(adb, ["-s", t.serial, "shell", cmd], timeout: 15)
    }

    static func callControl(_ t: Transport?, op: String, digit: String?) async -> (ok: Bool, text: String) {
        var extras = ["--es", "cmd", "call", "--es", "op", op]
        if let digit { extras += ["--es", "digit", digit] }
        let r = await command(t, extras)
        return (r?.ok ?? false, r?.text ?? "no answer")
    }

    /// Now playing controls: play, pause, toggle, next, previous, seek (ms).
    static func media(_ t: Transport?, op: String, ms: Int? = nil) async -> Bool {
        var extras = ["--es", "cmd", "media", "--es", "op", op]
        if let ms { extras += ["--el", "ms", String(ms)] }
        return await command(t, extras)?.ok ?? false
    }

    /// Android's app freezer can freeze the companion even while it's the notification listener,
    /// which kills its live connection. Unfreeze it for the life of its process.
    static func keepAwake(_ t: Transport) async {
        guard let adb = Tools.adb else { return }
        _ = await run(adb, ["-s", t.serial, "shell", "am unfreeze --sticky \(package)"], timeout: 10)
    }

    /// The live connection keeps failing although the companion is installed: restart it
    /// (stop, rebind as the notification listener, unfreeze).
    static func restart(_ t: Transport) async {
        guard let adb = Tools.adb else { return }
        NotificationForwarder.log("restarting the companion (live connection not answering)")
        _ = await run(adb, ["-s", t.serial, "shell",
                            "am force-stop \(package); cmd notification allow_listener \(package)/\(package).Listener"], timeout: 15)
        try? await Task.sleep(for: .seconds(3))
        await keepAwake(t)
    }

    /// A link for the phone, as a silent notification to tap (used while it's locked).
    static func sendLink(_ t: Transport?, url: String, title: String?) async -> Bool {
        var extras = ["--es", "cmd", "link", "--es", "url", url]
        if let title, !title.isEmpty { extras += ["--es", "title", title] }
        return await command(t, extras)?.ok ?? false
    }

    /// Text onto the phone's clipboard.
    static func sendClip(_ t: Transport?, text: String) async -> Bool {
        await command(t, ["--es", "cmd", "clip", "--es", "text64", Data(text.utf8).base64EncodedString()])?.ok ?? false
    }

    /// Ring my phone: full volume even on silent, 30 s or until stopped.
    static func ring(_ t: Transport?, stop: Bool = false) async -> (ok: Bool, text: String) {
        let r = await command(t, ["--es", "cmd", stop ? "ring-stop" : "ring"])
        return (r?.ok ?? false, r?.text ?? "no answer")
    }

    /// A contact's photo for a phone number (nil if none, or the companion isn't set up).
    static func contactPhoto(_ t: Transport?, number: String) async -> NSImage? {
        guard let r = await command(t, ["--es", "cmd", "photo", "--es", "number", number]), r.ok,
              !r.text.isEmpty, let d = Data(base64Encoded: r.text) else { return nil }
        return NSImage(data: d)
    }

    struct Action { let index: Int; let reply: Bool; let title: String }

    static func actions(_ t: Transport?, key: String) async -> [Action] {
        guard t.map(isReady) ?? BluetoothLink.shared.connected, let r = await command(t, ["--es", "cmd", "actions", "--es", "key", key]), r.ok else { return [] }
        return r.text.split(separator: "\n").compactMap { line in
            let p = line.split(separator: "\t", maxSplits: 2).map(String.init)
            guard p.count == 3, let i = Int(p[0]) else { return nil }
            return Action(index: i, reply: p[1] == "reply", title: p[2])
        }
    }

    static func reply(_ t: Transport?, key: String, index: Int, text: String) async -> (ok: Bool, text: String) {
        let b64 = Data(text.utf8).base64EncodedString()
        let r = await command(t, ["--es", "cmd", "reply", "--es", "key", key, "--ei", "index", String(index), "--es", "text64", b64])
        return (r?.ok ?? false, r?.text ?? "no answer")
    }

    static func press(_ t: Transport?, key: String, index: Int) async -> (ok: Bool, text: String) {
        let r = await command(t, ["--es", "cmd", "action", "--es", "key", key, "--ei", "index", String(index)])
        return (r?.ok ?? false, r?.text ?? "no answer")
    }

    /// `am broadcast` to the companion; its answer comes back base64 in the result data.
    /// Taps "Use PIN" on the phone's fingerprint prompt: "ok", "no-prompt", "no-pin-option", "off".
    static func promptUsePin(_ t: Transport) async -> String {
        await command(t, ["--es", "cmd", "prompt-use-pin"])?.text ?? "failed"
    }

    /// Diagnostics: the phone screen's windows and the prompt's controls.
    static func promptIds(_ t: Transport) async -> String {
        await command(t, ["--es", "cmd", "prompt-ids"])?.text ?? ""
    }

    /// Over adb when the phone is connected that way; otherwise (or if adb doesn't answer) over the
    /// Bluetooth link, for the commands the phone app accepts there.
    private static func command(_ t: Transport?, _ extras: [String]) async -> (ok: Bool, text: String)? {
        if let t, let r = await adbCommand(t, extras) { return r }
        guard await BluetoothLink.shared.connected else { return nil }
        var fields: [String: Any] = [:]
        var i = 0
        while i + 2 < extras.count {
            let (flag, k, v) = (extras[i], extras[i + 1], extras[i + 2])
            fields[k] = flag == "--es" ? v : (Int(v) ?? 0)
            i += 3
        }
        return await BluetoothLink.shared.command(fields)
    }

    private static func adbCommand(_ t: Transport, _ extras: [String]) async -> (ok: Bool, text: String)? {
        guard let adb = Tools.adb else { return nil }
        // One shell string: quote each argument for the phone's shell.
        let q = (["am", "broadcast", "-n", "\(package)/.Command"] + extras)
            .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        let r = await run(adb, ["-s", t.serial, "shell", q], timeout: 15)
        guard let line = r.out.split(separator: "\n").last(where: { $0.contains("Broadcast completed") }) else { return nil }
        let ok = line.contains("result=1")
        var text = ""
        if let a = line.range(of: "data=\""), let b = line[a.upperBound...].firstIndex(of: "\"") {
            text = String(data: Data(base64Encoded: String(line[a.upperBound..<b])) ?? Data(), encoding: .utf8) ?? ""
        }
        return (ok, text)
    }
}
