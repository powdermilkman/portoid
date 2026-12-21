import FileProvider
import Foundation

/// Finder thumbnails for photos and videos that haven't been downloaded: made on the phone
/// by the helper (`Thumbs`, the same one the launcher's "Recent on phone" uses), so only a
/// few KB per file cross Wi-Fi instead of whole photos.
extension FileProviderExtension: NSFileProviderThumbnailing {
    static let thumbable: Set<String> = ["jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "bmp", "dng",
                                         "mp4", "mov", "mkv", "webm", "3gp"]
    static let remoteJar = "/data/local/tmp/phonewindows-icons.jar"

    func fetchThumbnails(for itemIdentifiers: [NSFileProviderItemIdentifier], requestedSize size: CGSize,
                         perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
                         completionHandler: @escaping (Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: Int64(itemIdentifiers.count))
        Shared.log("thumbnails requested: \(itemIdentifiers.count) at \(Int(size.width))x\(Int(size.height)): \(itemIdentifiers.prefix(3).map { ($0.rawValue as NSString).lastPathComponent })")
        queue.async {
            var wanted: [(Int, NSFileProviderItemIdentifier, String)] = []
            for (i, id) in itemIdentifiers.enumerated() {
                let path = PhoneItem.path(for: id)
                if Self.thumbable.contains((path as NSString).pathExtension.lowercased()) {
                    wanted.append((i, id, path))
                } else {
                    perThumbnailCompletionHandler(id, nil, nil)  // Finder uses the type's icon
                    progress.completedUnitCount += 1
                }
            }
            guard !wanted.isEmpty else { completionHandler(nil); return }
            do {
                let serial = try self.serial()
                try self.ensureHelper(serial)
                let px = Int(min(max(max(size.width, size.height), 128), 512))
                let tag = UUID().uuidString.prefix(8)
                let dir = "/data/local/tmp/pw-fp-thumbs-\(tag)"
                let list = FileManager.default.temporaryDirectory.appendingPathComponent("thumbs-\(tag).list")
                try wanted.map { "\($0.0)|\($0.2)" }.joined(separator: "\n").appending("\n")
                    .write(to: list, atomically: true, encoding: .utf8)
                try ADB.sync(serial).sendFile(list, to: dir + ".list")
                try? FileManager.default.removeItem(at: list)
                let out = try ADB.shell(serial, "CLASSPATH=\(Self.remoteJar) app_process / me.tinius.phonewindows.Thumbs \(dir) \(px) < \(dir).list 2>/dev/null")
                let ok = Set(out.split(separator: "\n").compactMap { $0.hasPrefix("ok ") ? Int($0.dropFirst(3)) : nil })
                let sync = try ADB.sync(serial)
                for (i, id, _) in wanted {
                    var data: Data?
                    if ok.contains(i) {
                        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("\(tag)-\(i).jpg")
                        try? sync.recv("\(dir)/\(i).jpg", to: tmp)
                        data = try? Data(contentsOf: tmp)
                        try? FileManager.default.removeItem(at: tmp)
                    }
                    perThumbnailCompletionHandler(id, data, nil)
                    progress.completedUnitCount += 1
                }
                _ = try? ADB.shell(serial, "rm -rf \(dir) \(dir).list")
                Shared.log("thumbnails made: \(ok.count) of \(wanted.count)")
                completionHandler(nil)
            } catch {
                Shared.log("thumbnails failed: \(error)")
                for (_, id, _) in wanted { perThumbnailCompletionHandler(id, nil, nil) }
                completionHandler(Self.mapped(error))
            }
        }
        return progress
    }

    /// Push the helper jar (bundled in the extension) if the phone doesn't have this version.
    func ensureHelper(_ serial: String) throws {
        guard let jar = Bundle.main.url(forResource: "icon-helper", withExtension: "jar") else {
            throw ADBError("helper missing from extension")
        }
        let size = (try? jar.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let sync = try ADB.sync(serial)
        if let e = try sync.stat(Self.remoteJar), e.size == UInt64(size) { return }
        try sync.sendFile(jar, to: Self.remoteJar)
    }
}
