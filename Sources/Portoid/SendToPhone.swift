import AppKit

/// Mac → phone: "Send to Phone" in every app's Services menu (right-click a link, selected
/// text or files in Finder), in the Share menu (the PhoneShare extension, through the Outbox
/// below), and the menu's own Send button. A web link opens on the phone straight away if it's
/// unlocked and on; otherwise it arrives as a silent notification to tap. Other text goes on
/// the phone's clipboard. Files go to the phone's Download folder.
@MainActor
final class SendToPhone: NSObject {
    static let shared = SendToPhone()
    weak var device: DeviceManager?

    func install() {
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
    }

    /// NSServices entry point (NSMessage "sendToPhone" in Info.plist).
    @objc func sendToPhone(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let files = (pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])
            ?? (pboard.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String])?
                .map { URL(fileURLWithPath: $0) }
            ?? []
        if !files.isEmpty {
            Task { await sendFiles(files) }
            return
        }
        let text = pboard.string(forType: .URL) ?? pboard.string(forType: .string) ?? ""
        guard !text.isEmpty else { error.pointee = "Nothing to send" as NSString; return }
        Task { await send(text) }
    }

    func send(_ raw: String, title: String? = nil) async {
        if device?.current == nil, BluetoothLink.shared.connected {
            // Over Bluetooth: a link as a notification to tap, text onto the clipboard.
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = Self.webURL(in: text) {
                let ok = await Companion.sendLink(nil, url: url.absoluteString, title: title)
                if !ok { SharedFromPhone.notify("Couldn’t send it", "The phone didn’t answer over Bluetooth.") }
            } else if await Companion.sendClip(nil, text: text) {
                SharedFromPhone.notify("Copied to your phone", text.count > 120 ? String(text.prefix(120)) + "…" : text)
            }
            return
        }
        guard let t = device?.current, let adb = Tools.adb else {
            SharedFromPhone.notify("Your phone isn’t connected", "Couldn’t send it.")
            return
        }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = Self.webURL(in: text) {
            let awake = await run(adb, ["-s", t.serial, "shell", "dumpsys power | grep -m1 mWakefulness="], timeout: 8)
                .out.contains("Awake")
            if awake, !(await PhoneUnlocker.isLocked(t)) {
                let q = "'" + url.absoluteString.replacingOccurrences(of: "'", with: "'\\''") + "'"
                _ = await run(adb, ["-s", t.serial, "shell", "am start -a android.intent.action.VIEW -d \(q)"], timeout: 10)
            } else {
                _ = await Companion.sendLink(t, url: url.absoluteString, title: title)
            }
        } else {
            // Plain text: onto the phone's clipboard (through the clipboard bridge's path).
            _ = await Companion.sendClip(t, text: text)
            SharedFromPhone.notify("Copied to your phone", text.count > 120 ? String(text.prefix(120)) + "…" : text)
        }
    }

    static func webURL(in text: String) -> URL? {
        if let u = URL(string: text), ["http", "https"].contains(u.scheme?.lowercased() ?? ""), u.host != nil { return u }
        let d = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let m = d?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        if let u = m?.url, ["http", "https"].contains(u.scheme?.lowercased() ?? "") { return u }
        return nil
    }

    // MARK: Files

    /// Copies Mac files (or folders) into the phone's Download folder under names not already
    /// taken there, asks the media index to pick them up, and says how it went. Used by the
    /// Services entry and the Share menu.
    func sendFiles(_ files: [URL]) async {
        guard !files.isEmpty else { return }
        guard let t = device?.current, let adb = Tools.adb else {
            SharedFromPhone.notify("Your phone isn’t connected", "Couldn’t send \(Self.describe(files.map(\.lastPathComponent))).")
            return
        }
        let dir = "/sdcard/Download"
        let listing = await run(adb, ["-s", t.serial, "shell", "ls -1a \(dir)"], timeout: 15)
        var taken = Set(listing.out.split(separator: "\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\r")) })
        var sent: [String] = [], failed: [String] = [], why = ""
        for file in files {
            let name = Self.uniqueName(Self.safeName(file.lastPathComponent), taken: taken)
            taken.insert(name)
            let remote = dir + "/" + name
            // adb push takes the remote path as is (no shell), so spaces and quotes are fine.
            let r = await run(adb, ["-s", t.serial, "push", file.path, remote], timeout: 1800)
            guard r.ok else {
                failed.append(file.lastPathComponent)
                if why.isEmpty { why = r.combined.trimmingCharacters(in: .whitespacesAndNewlines) }
                continue
            }
            sent.append(name)
            // Folders are left to the media index's own scan; the broadcast takes single files.
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue {
                let uri = "file://" + (remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote)
                _ = await run(adb, ["-s", t.serial, "shell",
                                    "am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d \(Self.shellQuote(uri))"],
                              timeout: 15)
            }
        }
        if !sent.isEmpty {
            let what = sent.count == 1 ? sent[0] : "\(sent.count) files"
            SharedFromPhone.notify("Sent \(what) to \(t.displayName)", "In Downloads on your phone.")
        }
        if !failed.isEmpty {
            SharedFromPhone.notify("Couldn’t send \(Self.describe(failed))", why.isEmpty ? "adb push failed." : why)
        }
    }

    private static func describe(_ names: [String]) -> String {
        names.count == 1 ? names[0] : "\(names.count) files"
    }

    private static func safeName(_ name: String) -> String {
        let n = name.replacingOccurrences(of: "/", with: "_")
        return n.isEmpty || n.hasPrefix(".") ? "shared" + n : n
    }

    /// "photo.jpg", then "photo 2.jpg", "photo 3.jpg"… whichever isn't in `taken`.
    static func uniqueName(_ name: String, taken: Set<String>) -> String {
        guard taken.contains(name) else { return name }
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var i = 2
        while true {
            let n = ext.isEmpty ? "\(stem) \(i)" : "\(stem) \(i).\(ext)"
            if !taken.contains(n) { return n }
            i += 1
        }
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: Share menu outbox

    /// What the Share extension leaves in Outbox/<id>/manifest.json (see Sources/PhoneShare).
    struct OutboxManifest: Codable {
        var kind: String          // files | url | text
        var items: [String]       // file names in the folder, links, or text
        var title: String?
    }

    static var outboxRoot: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: FinderSidebar.group)?
            .appendingPathComponent("Outbox", isDirectory: true)
    }

    /// portoid://send/<id>: sends what the Share extension left in the outbox, then deletes it.
    /// Portoid may have just been launched for it, so this waits for the phone first.
    func sendOutbox(_ id: String) {
        guard UUID(uuidString: id) != nil, let root = Self.outboxRoot else { return }
        Self.removeStaleOutboxes(root, keeping: id)
        let dir = root.appendingPathComponent(id, isDirectory: true)
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              let m = try? JSONDecoder().decode(OutboxManifest.self, from: data) else {
            try? FileManager.default.removeItem(at: dir)
            return
        }
        Task {
            await waitForPhone()
            switch m.kind {
            case "files":
                // Only names directly inside the folder.
                let files = m.items
                    .filter { !$0.isEmpty && !$0.contains("/") && $0 != "." && $0 != ".." && $0 != "manifest.json" }
                    .map { dir.appendingPathComponent($0) }
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
                await sendFiles(files)
            case "url":
                for link in m.items { await send(link, title: m.title) }
            case "text":
                await send(m.items.joined(separator: "\n"))
            default:
                break
            }
            try? FileManager.default.removeItem(at: dir)
        }
    }

    /// Up to 20 s for the phone to connect (as when Portoid was launched by the link).
    private func waitForPhone() async {
        guard let device else { return }
        let start = Date()
        while device.current == nil, Date().timeIntervalSince(start) < 20 {
            await device.refresh()
            if device.current == nil { try? await Task.sleep(for: .milliseconds(500)) }
        }
    }

    /// Outbox folders left from a day ago or more (Portoid quit mid-send, say).
    private static func removeStaleOutboxes(_ root: URL, keeping id: String) {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey]) else { return }
        for d in dirs where d.lastPathComponent != id {
            let created = (try? d.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            if Date().timeIntervalSince(created) > 86_400 { try? fm.removeItem(at: d) }
        }
    }
}
