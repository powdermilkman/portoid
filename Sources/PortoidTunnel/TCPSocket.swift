import Darwin
import Foundation

/// Blocking TCP socket to the adb forward on localhost. Reads happen on our own threads.
public final class TCPSocket {
    private let fd: Int32
    private var closed = false
    private let lock = NSLock()

    private init(fd: Int32) { self.fd = fd }

    public static func connect(port: UInt16) -> TCPSocket? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard r == 0 else { Darwin.close(fd); return nil }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        return TCPSocket(fd: fd)
    }

    /// A connection taken from a listening socket on this Mac.
    public init(accepted fd: Int32) {
        self.fd = fd
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// To the phone itself (see Tunnel.swift); gives up after `timeout` seconds. Errno on failure.
    public static func connect(host: String, port: UInt16, timeout: Int32) -> (TCPSocket?, Int32) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return (nil, errno) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { Darwin.close(fd); return (nil, EINVAL) }
        var t = timeout
        setsockopt(fd, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &t, socklen_t(MemoryLayout<Int32>.size))
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard r == 0 else { let e = errno; Darwin.close(fd); return (nil, e) }
        return (TCPSocket(accepted: fd), 0)
    }

    /// Whatever has arrived (waits for at least a byte); nil at the end.
    public func readSome() -> Data? {
        var buf = Data(count: 64 * 1024)
        let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress!, $0.count, 0) }
        return r > 0 ? buf.prefix(r) : nil
    }

    public func read(_ n: Int) -> Data? {
        guard n > 0 else { return Data() }
        var buf = Data(count: n)
        var off = 0
        while off < n {
            let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + off, n - off, 0) }
            if r <= 0 { return nil }
            off += r
        }
        return buf
    }

    @discardableResult
    public func write(_ d: Data) -> Bool {
        var off = 0
        while off < d.count {
            let r = d.withUnsafeBytes { send(fd, $0.baseAddress! + off, d.count - off, 0) }
            if r <= 0 { return false }
            off += r
        }
        return true
    }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}

public extension Data {
    func u16(_ at: Int) -> UInt16 { (UInt16(self[startIndex + at]) << 8) | UInt16(self[startIndex + at + 1]) }
    func u32(_ at: Int) -> UInt32 { (0..<4).reduce(0) { ($0 << 8) | UInt32(self[startIndex + at + $1]) } }
    func u64(_ at: Int) -> UInt64 { (0..<8).reduce(0) { ($0 << 8) | UInt64(self[startIndex + at + $1]) } }
    mutating func put8(_ v: UInt8) { append(v) }
    mutating func put16(_ v: UInt16) { append(contentsOf: [UInt8(v >> 8), UInt8(v & 0xff)]) }
    mutating func put32(_ v: UInt32) { for s in stride(from: 24, through: 0, by: -8) { append(UInt8((v >> UInt32(s)) & 0xff)) } }
    mutating func put64(_ v: UInt64) { for s in stride(from: 56, through: 0, by: -8) { append(UInt8((v >> UInt64(s)) & 0xff)) } }
}
