import AppKit
import CryptoKit
import Foundation

/// The phone's newest photos, screenshots, videos and downloads, for the launcher's
/// "Recent on phone" strip. Thumbnails are made on the phone (helper `Thumbs`), so only a
/// few KB each cross Wi-Fi; photos are fetched in the background so they can be dragged
/// out as real files; bigger files are fetched when clicked.
struct PhoneFile: Identifiable, Hashable {
    let path: String
    let modified: Int
    let size: Int
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var ext: String { (name as NSString).pathExtension.lowercased() }
    var isVideo: Bool { ["mp4", "mov", "mkv", "webm", "3gp"].contains(ext) }
    var isImage: Bool { ["jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "dng"].contains(ext) }
    /// Cache key: changes if the file changes.
    var key: String {
        let h = SHA256.hash(data: Data("\(path)|\(modified)|\(size)".utf8))
        return h.prefix(10).map { String(format: "%02x", $0) }.joined()
    }
}

@MainActor
final class RecentFiles: ObservableObject {
    static let shared = RecentFiles()
    @Published private(set) var items: [PhoneFile] = []
    @Published private(set) var local: [String: URL] = [:]      // key → fetched file
    @Published private(set) var fetching: Set<String> = []
    @Published var message: String?
    private var busy = false
    private var lastRefresh = Date.distantPast

    static let folders = ["/sdcard/DCIM", "/sdcard/Pictures", "/sdcard/Download", "/sdcard/Movies", "/sdcard/Documents"]
    static let count = 12
    static let prefetchLimit = 25_000_000   // photos and small files: fetched ahead for drag

    private let root: URL = {
        let u = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("me.tinius.phonewindows/recent")
        try? FileManager.default.createDirectory(at: u.appendingPathComponent("thumbs"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: u.appendingPathComponent("files"), withIntermediateDirectories: true)
        return u
    }()

    func thumbnail(_ f: PhoneFile) -> NSImage? {
        let u = root.appendingPathComponent("thumbs/\(f.key).jpg")
        if let img = NSImage(contentsOf: u) { return img }
        // Non-media files: the Mac's icon for the type.
        return f.isImage || f.isVideo ? nil : NSWorkspace.shared.icon(for: .init(filenameExtension: f.ext) ?? .data)
    }

    func refresh(_ t: Transport, force: Bool = false) async {
        guard !busy, force || Date().timeIntervalSince(lastRefresh) > 15, let adb = Tools.adb else { return }
        busy = true
        defer { busy = false; lastRefresh = Date() }
        let s = t.serial
        let dirs = Self.folders.joined(separator: " ")
        // Newest files from the last 60 days, skipping hidden files and folders (.thumbnails, .pending-…).
        let cmd = "find \(dirs) -name '.*' -prune -o -type f -mtime -60 -exec stat -c '%Y|%s|%n' {} + 2>/dev/null | sort -rn | head -\(Self.count)"
        let r = await run(adb, ["-s", s, "shell", cmd], timeout: 30)
        let found: [PhoneFile] = r.out.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "|", maxSplits: 2).map(String.init)
            guard parts.count == 3, let m = Int(parts[0]), let sz = Int(parts[1]) else { return nil }
            return PhoneFile(path: parts[2], modified: m, size: sz)
        }
        guard !found.isEmpty || r.ok else { return }
        if found != items { items = found }
        await makeThumbnails(found, adb: adb, serial: s)
        prune()
        // Fetch photos and small files ahead so they can be dragged out as real files.
        for f in found where f.size <= Self.prefetchLimit && local[f.key] == nil {
            _ = await fetch(f, t)
        }
    }

    private func makeThumbnails(_ files: [PhoneFile], adb: String, serial s: String) async {
        let need = files.filter { ($0.isImage || $0.isVideo)
            && !FileManager.default.fileExists(atPath: root.appendingPathComponent("thumbs/\($0.key).jpg").path) }
        guard !need.isEmpty, let jar = Bundle.main.url(forResource: "icon-helper", withExtension: "jar") else { return }
        let list = root.appendingPathComponent("thumbs.list")
        try? need.map { "\($0.key)|\($0.path)" }.joined(separator: "\n").appending("\n")
            .write(to: list, atomically: true, encoding: .utf8)
        let remote = "/data/local/tmp/phonewindows-thumbs"
        _ = await run(adb, ["-s", s, "push", jar.path, "/data/local/tmp/phonewindows-icons.jar"], timeout: 30)
        _ = await run(adb, ["-s", s, "push", list.path, remote + ".list"], timeout: 30)
        _ = await run(adb, ["-s", s, "shell",
            "rm -rf \(remote); CLASSPATH=/data/local/tmp/phonewindows-icons.jar app_process / me.tinius.phonewindows.Thumbs \(remote) 240 < \(remote).list"],
            timeout: 120)
        _ = await run(adb, ["-s", s, "pull", remote + "/.", root.appendingPathComponent("thumbs").path], timeout: 60)
        _ = await run(adb, ["-s", s, "shell", "rm -rf \(remote) \(remote).list"], timeout: 10)
        objectWillChange.send()
    }

    /// Copy a file from the phone into the cache (once). Returns its local URL.
    func fetch(_ f: PhoneFile, _ t: Transport) async -> URL? {
        if let u = local[f.key], FileManager.default.fileExists(atPath: u.path) { return u }
        guard let adb = Tools.adb, !fetching.contains(f.key) else { return nil }
        fetching.insert(f.key)
        defer { fetching.remove(f.key) }
        let dir = root.appendingPathComponent("files/\(f.key)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(f.name)
        let r = await run(adb, ["-s", t.serial, "pull", "-a", f.path, dest.path], timeout: 600)
        guard r.ok, FileManager.default.fileExists(atPath: dest.path) else { return nil }
        local[f.key] = dest
        return dest
    }

    /// Click: copy to ~/Downloads and show it in Finder.
    func saveToDownloads(_ f: PhoneFile, _ t: Transport) async {
        message = "Copying \(f.name)…"
        guard let src = await fetch(f, t) else { message = "Couldn’t copy \(f.name) from the phone."; return }
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        var dest = downloads.appendingPathComponent(f.name)
        let base = (f.name as NSString).deletingPathExtension, ext = (f.name as NSString).pathExtension
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = downloads.appendingPathComponent("\(base) \(n)" + (ext.isEmpty ? "" : ".\(ext)"))
            n += 1
        }
        do {
            try FileManager.default.copyItem(at: src, to: dest)
            NSWorkspace.shared.activateFileViewerSelecting([dest])
            message = nil
        } catch {
            message = "Couldn’t save \(f.name): \(error.localizedDescription)"
        }
    }

    func open(_ f: PhoneFile, _ t: Transport) async {
        message = "Opening \(f.name)…"
        if let u = await fetch(f, t) { NSWorkspace.shared.open(u); message = nil }
        else { message = "Couldn’t copy \(f.name) from the phone." }
    }

    /// Keep the cache to what's listed now.
    private func prune() {
        let keep = Set(items.map(\.key))
        let fm = FileManager.default
        for sub in ["thumbs", "files"] {
            let dir = root.appendingPathComponent(sub)
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
                let key = (name as NSString).deletingPathExtension
                if !keep.contains(key) { try? fm.removeItem(at: dir.appendingPathComponent(name)) }
            }
        }
        local = local.filter { keep.contains($0.key) }
    }
}
