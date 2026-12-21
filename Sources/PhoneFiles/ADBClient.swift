import Foundation

/// A small client for the local adb server (127.0.0.1:5037), so the sandboxed File Provider
/// extension can reach the phone without running the adb binary: `host:transport` to pick
/// the phone, `shell:` for commands, and the sync protocol (LIS2/STA2/RECV/SEND) for files.
/// Blocking; call off the main thread.
struct ADBError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

final class ADBSocket {
    private let fd: Int32

    init(port: UInt16 = 5037) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ADBError("socket failed") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard ok else { Darwin.close(fd); throw ADBError("adb server isn’t running") }
    }

    deinit { Darwin.close(fd) }

    func write(_ d: Data) throws {
        try d.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                guard n > 0 else { throw ADBError("write failed") }
                off += n
            }
        }
    }

    func read(_ count: Int) throws -> Data {
        var d = Data(count: count)
        var got = 0
        try d.withUnsafeMutableBytes { raw in
            while got < count {
                let n = Darwin.read(fd, raw.baseAddress! + got, count - got)
                guard n > 0 else { throw ADBError("connection closed") }
                got += n
            }
        }
        return d
    }

    func readToEnd() -> Data {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }

    /// Smart-socket request: 4 hex digits of length, then the text; answer OKAY or FAIL.
    func request(_ s: String) throws {
        let body = Data(s.utf8)
        try write(Data(String(format: "%04x", body.count).utf8) + body)
        let status = String(decoding: try read(4), as: UTF8.self)
        if status == "OKAY" { return }
        let len = Int(String(decoding: try read(4), as: UTF8.self), radix: 16) ?? 0
        throw ADBError(String(decoding: try read(len), as: UTF8.self))
    }
}

struct RemoteEntry {
    let name: String
    let mode: UInt32
    let size: UInt64
    let mtime: Int64
    var isDirectory: Bool { mode & 0o170000 == 0o040000 }
    var isFile: Bool { mode & 0o170000 == 0o100000 }
    var isSymlink: Bool { mode & 0o170000 == 0o120000 }
}

enum ADB {
    static func transport(_ serial: String) throws -> ADBSocket {
        let s = try ADBSocket()
        try s.request("host:transport:" + serial)
        return s
    }

    /// Run a shell command; returns its output.
    @discardableResult
    static func shell(_ serial: String, _ cmd: String) throws -> String {
        let s = try transport(serial)
        try s.request("shell:" + cmd)
        return String(decoding: s.readToEnd(), as: UTF8.self)
    }

    /// Single-quote for the phone's shell.
    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func sync(_ serial: String) throws -> SyncSession {
        let s = try transport(serial)
        try s.request("sync:")
        return SyncSession(socket: s)
    }
}

final class SyncSession {
    private let s: ADBSocket
    init(socket: ADBSocket) { s = socket }
    deinit { try? s.write(Self.header("QUIT", 0)) }

    private static func header(_ id: String, _ len: Int) -> Data {
        var d = Data(id.utf8)
        var l = UInt32(len).littleEndian
        d.append(Data(bytes: &l, count: 4))
        return d
    }
    private func send(_ id: String, _ path: String) throws {
        let p = Data(path.utf8)
        try s.write(Self.header(id, p.count) + p)
    }
    private func u32(_ d: Data, _ o: Int) -> UInt32 { d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) }.littleEndian }
    private func u64(_ d: Data, _ o: Int) -> UInt64 { d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt64.self) }.littleEndian }

    private func failMessage() throws -> ADBError {
        let len = Int(u32(try s.read(4), 0))
        return ADBError(String(decoding: try s.read(len), as: UTF8.self))
    }

    /// LIS2 entries: id(4) error dev ino mode nlink uid gid size atime mtime ctime namelen, then name.
    func list(_ path: String) throws -> [RemoteEntry] {
        try send("LIS2", path)
        var out: [RemoteEntry] = []
        while true {
            let id = String(decoding: try s.read(4), as: UTF8.self)
            if id == "FAIL" { throw try failMessage() }
            let body = try s.read(72)
            let namelen = Int(u32(body, 68))
            if id == "DONE" { break }
            guard id == "DNT2" else { throw ADBError("unexpected \(id)") }
            let name = String(decoding: try s.read(namelen), as: UTF8.self)
            if name == "." || name == ".." { continue }
            out.append(RemoteEntry(name: name, mode: u32(body, 20), size: u64(body, 36),
                                   mtime: Int64(bitPattern: u64(body, 52))))
        }
        return out
    }

    /// STA2: id(4) error dev ino mode nlink uid gid size atime mtime ctime. nil if missing.
    func stat(_ path: String) throws -> RemoteEntry? {
        try send("STA2", path)
        let id = String(decoding: try s.read(4), as: UTF8.self)
        if id == "FAIL" { throw try failMessage() }
        guard id == "STA2" else { throw ADBError("unexpected \(id)") }
        let body = try s.read(68)
        let error = u32(body, 0)
        if error != 0 { return nil }
        return RemoteEntry(name: (path as NSString).lastPathComponent, mode: u32(body, 20),
                           size: u64(body, 36), mtime: Int64(bitPattern: u64(body, 52)))
    }

    /// Download `path` into the local file `to`.
    func recv(_ path: String, to url: URL, progress: ((Int64) -> Void)? = nil) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        try send("RECV", path)
        var total: Int64 = 0
        while true {
            let id = String(decoding: try s.read(4), as: UTF8.self)
            let len = Int(u32(try s.read(4), 0))
            switch id {
            case "DATA":
                let chunk = try s.read(len)
                fh.write(chunk)
                total += Int64(len)
                progress?(total)
            case "DONE": return
            case "FAIL": throw ADBError(String(decoding: try s.read(len), as: UTF8.self))
            default: throw ADBError("unexpected \(id)")
            }
        }
    }

    /// Upload the local file `from` to `path` (created or replaced).
    func sendFile(_ url: URL, to path: String, mode: Int = 0o644, mtime: Date = Date(),
                  progress: ((Int64) -> Void)? = nil) throws {
        try send("SEND", "\(path),\(mode | 0o100000)")
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var total: Int64 = 0
        while let chunk = try fh.read(upToCount: 64 * 1024), !chunk.isEmpty {
            try s.write(Self.header("DATA", chunk.count) + chunk)
            total += Int64(chunk.count)
            progress?(total)
        }
        try s.write(Self.header("DONE", Int(mtime.timeIntervalSince1970)))
        let id = String(decoding: try s.read(4), as: UTF8.self)
        let len = Int(u32(try s.read(4), 0))
        if id == "FAIL" { throw ADBError(String(decoding: try s.read(len), as: UTF8.self)) }
        guard id == "OKAY" else { throw ADBError("unexpected \(id)") }
    }
}
