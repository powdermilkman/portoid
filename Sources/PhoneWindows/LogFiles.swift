import Foundation

/// Keeps ~/Library/Logs/PhoneWindows small: a log over 2 MB is cut to its last 512 KB.
/// Run at launch and hourly (the app runs for weeks; the logs only ever append).
enum LogFiles {
    nonisolated(unsafe) private static var lastTrim = Date.distantPast

    static func trimIfDue() {
        guard Date().timeIntervalSince(lastTrim) > 3600 else { return }
        lastTrim = Date()
        DispatchQueue.global(qos: .utility).async { trimAll() }
    }

    private static func trimAll() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PhoneWindows")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        for f in files where f.pathExtension == "log" {
            guard let size = (try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 2_000_000,
                  let h = try? FileHandle(forReadingFrom: f) else { continue }
            try? h.seek(toOffset: UInt64(size - 512_000))
            let tail = (try? h.readToEnd()) ?? Data()
            try? h.close()
            // Start at a whole line.
            let start = tail.firstIndex(of: 0x0A).map { tail.index(after: $0) } ?? tail.startIndex
            try? Data(tail[start...]).write(to: f, options: .atomic)
        }
    }
}
