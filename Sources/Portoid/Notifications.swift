import AppKit
import Foundation
import UserNotifications

/// One posted notification, parsed from `dumpsys notification --noredact`.
struct PhoneNotification {
    var key = ""
    var package = ""
    var importance = 3
    var flags: Set<String> = []
    var title: String?
    var text: String?
    var bigText: String?
    var subText: String?
    var conversationTitle: String?
    var interruptionTime: Int64 = 0
    var creationTime: Int64 = 0
    var intercepted = false
    var picture: Data?          // a "big picture" notification's image (JPEG), from the companion

    var isOngoing: Bool {
        !flags.isDisjoint(with: ["ONGOING_EVENT", "FOREGROUND_SERVICE", "NO_CLEAR"])
    }
    var isGroupSummary: Bool { flags.contains("GROUP_SUMMARY") }
    var body: String { bigText ?? text ?? "" }

    /// Parses the "Notification List" part of the dump.
    static func parse(_ dump: String) -> [PhoneNotification] {
        var result: [PhoneNotification] = []
        var cur: PhoneNotification?
        // A value may span lines (text with newlines): keep appending until the next field.
        var pendingField: WritableKeyPath<PhoneNotification, String?>?

        func value(_ s: Substring) -> String? {
            let v = s.trimmingCharacters(in: .whitespaces)
            if v == "null" { return nil }
            // `String (text)` / `SpannableString (text)`
            if let open = v.firstIndex(of: "("), v.hasSuffix(")") {
                return String(v[v.index(after: open)..<v.index(before: v.endIndex)])
            }
            if let open = v.firstIndex(of: "(") { return String(v[v.index(after: open)...]) }
            return v
        }
        func header(_ line: Substring, _ name: String) -> String? {
            guard let r = line.range(of: name + "=") else { return nil }
            let rest = line[r.upperBound...]
            return String(rest.prefix { $0 != " " && $0 != ":" })
        }

        let extrasFields: [(String, WritableKeyPath<PhoneNotification, String?>)] = [
            ("android.title=", \.title), ("android.text=", \.text), ("android.bigText=", \.bigText),
            ("android.subText=", \.subText), ("android.conversationTitle=", \.conversationTitle),
        ]

        for line in dump.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop { $0 == " " }
            let indent = line.count - trimmed.count

            if trimmed.hasPrefix("NotificationRecord(") {
                if let c = cur { result.append(c) }
                var n = PhoneNotification()
                n.package = header(trimmed, "pkg") ?? ""
                n.importance = Int(header(trimmed, "importance") ?? "") ?? 3
                n.key = header(trimmed, "key") ?? ""
                cur = n
                pendingField = nil
                continue
            }
            // End of the list section.
            if indent == 2 && !trimmed.isEmpty && cur != nil {
                if let c = cur { result.append(c) }
                cur = nil
                break
            }
            guard cur != nil else { continue }

            if let field = pendingField {
                // Fields inside extras sit at indent 16; "}" closes extras at 12.
                let isNewField = (indent == 16 && trimmed.range(of: #"^[\w.$]+="#, options: .regularExpression) != nil)
                    || (indent <= 12 && trimmed.hasPrefix("}"))
                    || (indent == 18 && trimmed.hasPrefix("["))
                if isNewField {
                    pendingField = nil
                } else {
                    var v = (cur![keyPath: field] ?? "") + "\n" + line
                    if v.hasSuffix(")") { v.removeLast(); pendingField = nil }
                    cur![keyPath: field] = v
                    continue
                }
            }

            if indent == 6 && trimmed.hasPrefix("flags=") {
                cur!.flags = Set(trimmed.dropFirst(6).split(separator: "|").map(String.init))
            } else if trimmed.hasPrefix("mInterruptionTimeMs=") {
                cur!.interruptionTime = Int64(trimmed.dropFirst(20)) ?? 0
            } else if trimmed.hasPrefix("mCreationTimeMs=") {
                cur!.creationTime = Int64(trimmed.dropFirst(16)) ?? 0
            } else if trimmed.hasPrefix("mIntercept=") {
                cur!.intercepted = trimmed.hasSuffix("true")
            } else {
                for (prefix, path) in extrasFields where trimmed.hasPrefix(prefix) {
                    let raw = trimmed.dropFirst(prefix.count)
                    cur![keyPath: path] = value(raw)
                    // Opened a "(" but no closing ")" on this line: the text continues.
                    if raw.contains("("), !raw.hasSuffix(")") { pendingField = path }
                }
            }
        }
        if let c = cur { result.append(c) }
        return result
    }
}

/// Polls the phone's notifications over ADB and shows new ones as Mac notifications,
/// with the Android app's icon attached. Clicking one opens that app in a window.
@MainActor
final class NotificationForwarder: NSObject, UNUserNotificationCenterDelegate {
    private let device: DeviceManager
    private let catalog: AppCatalog
    private let sessions: SessionManager
    private var seen: [String: Int64] = [:]   // key -> interruption time already shown
    private var baselineFor: String?          // phone we've taken a baseline for
    private var busy = false
    private var authorized = false
    private let stream = NotifyStream()

    init(device: DeviceManager, catalog: AppCatalog, sessions: SessionManager) {
        self.device = device
        self.catalog = catalog
        self.sessions = sessions
        super.init()
        UNUserNotificationCenter.current().delegate = self
        stream.onEvent = { [weak self] e in self?.handle(e) }
        // The Bluetooth link carries the same events (the phone sends them both ways while both
        // are up; repeats are dropped in handle).
        BluetoothLink.shared.onEvent = { [weak self] e in self?.handle(e) }
    }

    /// A live event from the companion app (arrives the moment the phone posts it).
    private var recent: [String: Date] = [:]

    private func handle(_ e: [String: Any]) {
        if e["type"] as? String == "battery" { return }
        // The same notification event can arrive over Wi-Fi and Bluetooth: act on it once.
        if let key = e["key"] as? String, let type = e["type"] as? String, type == "posted" || type == "removed" {
            let id = "\(type) \(key) \((e["time"] as? NSNumber)?.int64Value ?? 0) \((e["text"] as? String)?.hashValue ?? 0)"
            let now = Date()
            recent = recent.filter { now.timeIntervalSince($0.value) < 60 }
            if recent[id] != nil { return }
            recent[id] = now
        }
        if e["type"] as? String == "call" { CallCenter.shared.update(e); return }
        if e["type"] as? String == "media" { NowPlaying.shared.update(e); return }
        if ["link", "text", "file"].contains(e["type"] as? String ?? "") { SharedFromPhone.handle(e, device: device); return }
        guard Prefs.d.bool(forKey: Prefs.Key.forwardNotifications), authorized,
              device.reachable, let key = e["key"] as? String else { return }
        let t = device.current
        if e["type"] as? String == "removed" {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [key])
            seen.removeValue(forKey: key)
            return
        }
        var n = PhoneNotification()
        n.key = key
        n.package = e["package"] as? String ?? ""
        n.title = e["title"] as? String
        n.text = e["text"] as? String
        n.bigText = e["bigText"] as? String
        n.subText = e["subText"] as? String
        n.conversationTitle = e["conversationTitle"] as? String
        n.importance = e["importance"] as? Int ?? 3
        n.intercepted = e["intercepted"] as? Bool ?? false
        if let p = e["picture"] as? String { n.picture = Data(base64Encoded: p) }
        if e["ongoing"] as? Bool == true { n.flags.insert("ONGOING_EVENT") }
        if e["summary"] as? Bool == true { n.flags.insert("GROUP_SUMMARY") }
        let time = (e["time"] as? NSNumber)?.int64Value ?? 0
        n.interruptionTime = time
        n.creationTime = time
        seen[key] = time
        let actions = (e["actions"] as? [[String: Any]] ?? []).compactMap { a -> Companion.Action? in
            guard let i = a["index"] as? Int, let title = a["title"] as? String else { return nil }
            return Companion.Action(index: i, reply: a["reply"] as? Bool ?? false, title: title)
        }
        guard e["alert"] as? Bool == true, passes(n) else { return }
        let delay = time > 0 ? Int(Date().timeIntervalSince1970 * 1000) - Int(time) : -1
        Task {
            await show(n, on: t, actions: actions)
            Self.log("forwarded live \(n.package) imp=\(n.importance) (\(delay) ms after posting)")
        }
    }

    private func passes(_ n: PhoneNotification) -> Bool {
        n.package != "android" && !n.isOngoing && !n.isGroupSummary && !n.intercepted
            && (Prefs.d.bool(forKey: Prefs.Key.includeSilent) || n.importance >= 3)
            && (n.title != nil || !n.body.isEmpty)
    }

    /// For --self-test: parse the phone's list and show the newest one on the Mac.
    func testParse() async -> [PhoneNotification] {
        guard let t = device.current, let adb = Tools.adb else { return [] }
        let r = await run(adb, ["-s", t.serial, "shell",
            "dumpsys notification --noredact | sed -n '/Notification List:/,/Notification attention state:/p'"], timeout: 15)
        return PhoneNotification.parse(r.out)
    }

    func testShow(_ n: PhoneNotification) async -> Bool {
        guard let t = device.current else { return false }
        authorized = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
        if authorized { await show(n, on: t) }
        return authorized
    }

    private var streamMisses = 0
    private var lastRestart = Date.distantPast

    func poll() async {
        guard Prefs.d.bool(forKey: Prefs.Key.forwardNotifications),
              let t = device.current, let adb = Tools.adb, !busy else { return }
        busy = true
        defer { busy = false }
        if !authorized {
            authorized = (try? await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])) ?? false
            if !authorized { return }
        }

        // Live events from the companion app replace polling while they flow.
        if Companion.isReady(t) {
            await stream.ensure(t)
            if stream.connected { baselineFor = nil; streamMisses = 0; return }
            // Not answering for ~20 s: restart the companion (at most every 2 minutes).
            streamMisses += 1
            if streamMisses >= 4, Date().timeIntervalSince(lastRestart) > 120 {
                streamMisses = 0
                lastRestart = Date()
                await Companion.restart(t)
            }
        } else if stream.connected {
            stream.stop()
        }

        // Only the list section; keeps the transfer small.
        let r = await run(adb, ["-s", t.serial, "shell",
            "dumpsys notification --noredact | sed -n '/Notification List:/,/Notification attention state:/p'"],
            timeout: 15)
        guard r.ok, r.out.contains("Notification List") else { return }
        let all = PhoneNotification.parse(r.out)

        // First look at this phone: remember what's already there instead of replaying it.
        let firstPass = baselineFor != t.deviceKey
        baselineFor = t.deviceKey

        var current = Set<String>()
        for n in all {
            current.insert(n.key)
            guard passes(n) else { continue }
            let stamp = max(n.interruptionTime, n.creationTime)
            if seen[n.key] == stamp { continue }
            // Updates that didn't alert on the phone (e.g. progress) aren't shown again.
            if let old = seen[n.key], n.interruptionTime <= old { seen[n.key] = stamp; continue }
            seen[n.key] = stamp
            if !firstPass {
                await show(n, on: t)
                Self.log("forwarded \(n.package) imp=\(n.importance)")
            }
        }
        if firstPass {
            let s = await UNUserNotificationCenter.current().notificationSettings()
            Self.log("started: \(all.count) on phone; Mac permission=\(s.authorizationStatus.rawValue) alertStyle=\(s.alertStyle.rawValue) (0 none, 1 banner, 2 alert)")
        }

        // Dismissed on the phone: take it away on the Mac too.
        let gone = seen.keys.filter { !current.contains($0) }
        if !gone.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: gone)
            for k in gone { seen.removeValue(forKey: k) }
        }
    }

    /// One category per distinct set of buttons; macOS needs them registered up front.
    private static var categories: [String: UNNotificationCategory] = [:]
    static func category(for actions: [Companion.Action], code: String? = nil) async -> String {
        let id = "pw." + (code.map { "copy\($0)|" } ?? "")
            + actions.map { "\($0.index)\($0.reply ? "r" : "a")\($0.title)" }.joined(separator: "|")
        if categories[id] == nil {
            var buttons: [UNNotificationAction] = actions.prefix(code == nil ? 4 : 3).map { a in
                a.reply
                    ? UNTextInputNotificationAction(identifier: "a\(a.index)", title: a.title, options: [],
                                                    textInputButtonTitle: "Send", textInputPlaceholder: a.title)
                    : UNNotificationAction(identifier: "a\(a.index)", title: a.title, options: [])
            }
            if let code {
                buttons.insert(UNNotificationAction(identifier: "copy", title: "Copy \(code)", options: []), at: 0)
                // Codes change every time: forget the previous code's category.
                for k in categories.keys where k.hasPrefix("pw.copy") { categories.removeValue(forKey: k) }
            }
            categories[id] = UNNotificationCategory(identifier: id, actions: buttons, intentIdentifiers: [])
            UNUserNotificationCenter.current().setNotificationCategories(Set(categories.values))
            // Registration is asynchronous; give it a moment before the notification uses it.
            try? await Task.sleep(for: .milliseconds(300))
        }
        return id
    }

    /// Puts a one-time code on the clipboard, marked so clipboard managers and the phone
    /// bridge treat it as transient.
    static func copy(_ code: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(code, forType: .string)
        pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))
    }

    /// ~/Library/Logs/Portoid/notifications.log
    static func log(_ s: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Portoid/notifications.log")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }

    private func show(_ n: PhoneNotification, on t: Transport?, actions known: [Companion.Action]? = nil) async {
        let appName = catalog.apps.first { $0.package == n.package }?.name ?? n.package
        let content = UNMutableNotificationContent()
        content.title = n.conversationTitle ?? n.title ?? appName
        content.subtitle = n.conversationTitle != nil ? (n.title ?? appName) : appName
        if content.subtitle == content.title { content.subtitle = "" }
        content.body = n.body
        content.threadIdentifier = n.package
        content.userInfo = ["package": n.package, "key": n.key]
        // Reply and other buttons, through the companion app.
        let actions: [Companion.Action]
        if let known { actions = known } else { actions = await Companion.actions(t, key: n.key) }
        // One-time code: a "Copy 482913" button, or copied straight away if that's turned on.
        let code = OneTimeCode.find(in: [n.title, n.body].compactMap { $0 }.joined(separator: " "))
        if let code {
            content.userInfo["code"] = code
            if Prefs.d.bool(forKey: Prefs.Key.copyCodes) {
                Self.copy(code)
                content.subtitle = content.subtitle.isEmpty ? "Code copied" : content.subtitle + " · Code copied"
            }
            Self.log("one-time code in \(n.package)")
        }
        if !actions.isEmpty || code != nil {
            content.categoryIdentifier = await Self.category(for: actions, code: code)
        }
        if !actions.isEmpty { Self.log("buttons for \(n.package): \(actions.count)") }
        if n.importance >= 3 { content.sound = .default }

        // The notification's own picture (a camera snapshot, a photo) when it has one, else the
        // app's icon. Attachments are moved into the notification store, so hand them a copy.
        if let pic = n.picture {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pw-\(UUID().uuidString).jpg")
            if (try? pic.write(to: tmp)) != nil,
               let att = try? UNNotificationAttachment(identifier: "picture", url: tmp) {
                content.attachments = [att]
                Self.log("picture for \(n.package) (\(pic.count / 1024) KB)")
            }
        }
        if content.attachments.isEmpty, let icon = IconStore.shared.url(for: n.package) {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("pw-\(UUID().uuidString).png")
            if (try? FileManager.default.copyItem(at: icon, to: tmp)) != nil,
               let att = try? UNNotificationAttachment(identifier: "icon", url: tmp) {
                content.attachments = [att]
            }
        }
        let req = UNNotificationRequest(identifier: n.key, content: content, trigger: nil)
        do { try await UNUserNotificationCenter.current().add(req) }
        catch { Self.log("macOS refused \(n.package): \(error)") }
    }

    // Show banners even when the launcher is the active app.
    private func showError(_ msg: String) async {
        let c = UNMutableNotificationContent()
        c.title = "Portoid"
        c.body = msg
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    // Click: open that app in a window.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let pkg = info["package"] as? String else { return }
        let id = response.actionIdentifier
        if id == "copy", let code = info["code"] as? String {
            await MainActor.run { Self.copy(code) }
            return
        }
        if id.hasPrefix("a"), let index = Int(id.dropFirst()), let key = info["key"] as? String {
            let text = (response as? UNTextInputNotificationResponse)?.userText
            await MainActor.run {
                guard device.reachable else { return }
                let t = device.current
                Task {
                    let r = text != nil
                        ? await Companion.reply(t, key: key, index: index, text: text!)
                        : await Companion.press(t, key: key, index: index)
                    Self.log("\(text != nil ? "reply" : "action") \(index) on \(pkg): \(r.ok ? "sent" : "failed: \(r.text)")")
                    if !r.ok { await self.showError("Couldn’t send to \(pkg): \(r.text)") }
                }
            }
            return
        }
        await MainActor.run {
            guard let t = device.current else { return }
            let app = catalog.apps.first { $0.package == pkg }
                ?? AndroidApp(name: pkg, package: pkg, system: false)
            Task { await sessions.openUnlocking(app, on: t, device: device) }
        }
    }
}
