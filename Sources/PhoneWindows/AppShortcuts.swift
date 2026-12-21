import AppKit

/// Each app's launcher shortcuts (what a long press on its icon shows on the phone: "New tab",
/// "Home", a recent conversation…), read by the phone-side helper (Shortcuts.java) and kept in
/// memory only. Loaded with the rest of the menu when the phone connects.
@MainActor
final class AppShortcuts: ObservableObject {
    static let shared = AppShortcuts()

    struct Item: Identifiable, Equatable {
        let id: String
        let label: String
        let icon: NSImage?
    }

    @Published private(set) var byPackage: [String: [Item]] = [:]
    private var loadedAt = Date.distantPast
    private var loadedFor: String?
    private var loading = false

    func items(for package: String) -> [Item] { byPackage[package] ?? [] }

    /// At most once a minute per phone (dynamic shortcuts, like recent conversations, change).
    func refresh(_ t: Transport, packages: [String]) async {
        guard !loading, !packages.isEmpty, let adb = Tools.adb else { return }
        if loadedFor == t.serial, Date().timeIntervalSince(loadedAt) < 60 { return }
        loading = true
        defer { loading = false }
        guard await IconStore.shared.ensureHelper(t) else { return }
        var found: [String: [Item]] = [:]
        for batch in stride(from: 0, to: packages.count, by: 50).map({ Array(packages[$0..<min($0 + 50, packages.count)]) }) {
            let cmd = "CLASSPATH=\(IconStore.remoteJar) app_process / me.tinius.phonewindows.Shortcuts list " + batch.joined(separator: " ")
            let r = await run(adb, ["-s", t.serial, "shell", cmd], timeout: 60)
            for line in r.out.split(separator: "\n") {
                let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard f.count >= 3 else { continue }
                let icon = f.count > 3 ? Data(base64Encoded: f[3]).flatMap(NSImage.init(data:)) : nil
                found[f[0], default: []].append(Item(id: f[1], label: f[2], icon: icon))
            }
        }
        byPackage = found
        loadedAt = Date()
        loadedFor = t.serial
    }

    /// Starts a shortcut on a window's display. Returns nil, or the phone's error.
    func start(_ item: Item, package: String, display: Int, on t: Transport) async -> String? {
        guard let adb = Tools.adb, await IconStore.shared.ensureHelper(t) else { return "No phone helper." }
        // The id comes from the phone; quote it for the shell all the same.
        let id = "'" + item.id.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let r = await run(adb, ["-s", t.serial, "shell",
                                "CLASSPATH=\(IconStore.remoteJar) app_process / me.tinius.phonewindows.Shortcuts start '\(package.replacingOccurrences(of: "'", with: ""))' \(id) \(display)"],
                          timeout: 20)
        return r.out.contains("ok") ? nil : r.combined.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
