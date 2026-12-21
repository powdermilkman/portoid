import AppKit
import UserNotifications

/// Things shared from the phone with "Open on Mac" (the companion's Share sheet entry):
/// links open in the Mac's browser, text goes on the clipboard, files are copied into
/// ~/Downloads (the phone's temporary copy is then removed).
@MainActor
enum SharedFromPhone {
    /// Any phone app can use the share target without the user's say: one link or text every
    /// few seconds at most, so an app can't flood the Mac with them.
    private static var lastShare = Date.distantPast

    static func handle(_ e: [String: Any], device: DeviceManager) {
        let type = e["type"] as? String
        if type == "link" || type == "text" {
            guard Date().timeIntervalSince(lastShare) > 3 else { return }
            lastShare = Date()
        }
        switch type {
        case "link":
            guard let s = e["url"] as? String, let url = URL(string: s),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
            NSWorkspace.shared.open(url)
        case "text":
            guard let text = e["text"] as? String else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            notify("Copied from your phone", text.count > 120 ? String(text.prefix(120)) + "…" : text)
        case "file":
            guard let path = e["path"] as? String, path.hasPrefix("/storage/emulated/0/Download/Portoid/"),
                  !path.contains(".."), let name = e["name"] as? String, let t = device.current else { return }
            Task { await pull(path, name: name, from: t) }
        default: break
        }
    }

    private static func pull(_ path: String, name: String, from t: Transport) async {
        guard let adb = Tools.adb else { return }
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let dest = uniqueURL(downloads.appendingPathComponent(safe(name)))
        let r = await run(adb, ["-s", t.serial, "pull", path, dest.path], timeout: 600)
        guard FileManager.default.fileExists(atPath: dest.path) else {
            notify("Couldn’t copy \(name) from your phone", r.combined.trimmingCharacters(in: .whitespacesAndNewlines))
            return
        }
        // Marked as downloaded, like a file from the web: Gatekeeper checks it before it opens.
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload,
                                       kLSQuarantineAgentNameKey as String: "Portoid"]
        var marked = dest
        try? marked.setResourceValues(values)
        // Remove the phone's temporary copy, and tell the media index it's gone.
        _ = await run(adb, ["-s", t.serial, "shell",
                            "rm -f '\(path.replacingOccurrences(of: "'", with: "'\\''"))'"], timeout: 15)
        NSWorkspace.shared.activateFileViewerSelecting([dest])
    }

    private static func safe(_ name: String) -> String {
        let n = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return n.isEmpty || n.hasPrefix(".") ? "shared" + n : n
    }

    private static func uniqueURL(_ url: URL) -> URL {
        var u = url, i = 2
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        while FileManager.default.fileExists(atPath: u.path) {
            u = url.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)")
            i += 1
        }
        return u
    }

    static func notify(_ title: String, _ body: String) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}
