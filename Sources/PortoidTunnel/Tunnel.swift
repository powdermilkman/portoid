import CryptoKit
import Darwin
import Foundation

/// A window's way to the phone without Wireless debugging: an encrypted port on the phone's Wi-Fi or
/// hotspot address, opened by Portoid's helper there (helper/…/Tunnel.java has the protocol). The
/// launcher asks for it over the Bluetooth link and hands this process the address and key on stdin.
public final class Tunnel: @unchecked Sendable {
    let port: UInt16
    let key: SymmetricKey
    private(set) var host = ""
    private var candidates: [String]

    /// "<port> <address>[,<address>…] <base64 key>"
    public init?(_ line: String) {
        let f = line.split(separator: " ").map(String.init)
        guard f.count == 3, let p = UInt16(f[0]), let k = Data(base64Encoded: f[2]), k.count == 32 else { return nil }
        port = p
        candidates = f[1].split(separator: ",").map(String.init)
        key = SymmetricKey(data: k)
    }

    public struct Failure: Error, CustomStringConvertible { public let description: String }

    /// Finds the address that answers (the phone may be on Wi-Fi and host a hotspot at once).
    public func findPhone() throws {
        var errors: [String] = []
        for c in candidates {
            let (s, e) = TCPSocket.connect(host: c, port: port, timeout: 4)
            if let s { s.close(); host = c; return }
            errors.append("\(c): \(String(cString: strerror(e)))")
        }
        throw Failure(description: "Couldn’t reach the phone (\(errors.joined(separator: "; "))).")
    }

    /// One connection, for the one thing `request` names.
    public func open(_ request: String) throws -> Stream {
        let (s, e) = TCPSocket.connect(host: host, port: port, timeout: 5)
        guard let s else { throw Failure(description: "Couldn’t reach the phone: \(String(cString: strerror(e)))") }
        var mine = Data(count: 16)
        guard mine.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess,
              s.write(Data("PT1\n".utf8) + mine), let theirs = s.read(16) else {
            s.close(); throw Failure(description: "The phone closed the connection.")
        }
        func derive(_ way: String) -> SymmetricKey {
            SymmetricKey(data: HMAC<SHA256>.authenticationCode(
                for: Data("portoid tunnel v1 \(way)".utf8) + mine + theirs, using: key))
        }
        let stream = Stream(s, send: derive("m2p"), receive: derive("p2m"))
        guard stream.write(Data(request.utf8)), let r = stream.read() else {
            s.close(); throw Failure(description: "The phone didn’t accept the connection.")
        }
        let answer = String(decoding: r, as: UTF8.self)
        guard answer == "ok" else { s.close(); throw Failure(description: answer) }
        return stream
    }

    public final class Stream: @unchecked Sendable {
        private let s: TCPSocket
        private let sendKey: SymmetricKey, receiveKey: SymmetricKey
        private var sent: UInt64 = 0, received: UInt64 = 0
        private let lock = NSLock()

        fileprivate init(_ s: TCPSocket, send: SymmetricKey, receive: SymmetricKey) {
            self.s = s; sendKey = send; receiveKey = receive
        }

        private static func nonce(_ n: UInt64) -> AES.GCM.Nonce {
            var d = Data(count: 4); d.put64(n)
            return try! AES.GCM.Nonce(data: d)
        }

        /// The next message; nil at the end, or if it wasn't sealed with this window's key.
        public func read() -> Data? {
            guard let h = s.read(4) else { return nil }
            let n = Int(h.u32(0))
            guard n >= 16, n <= 64 * 1024 + 16, let d = s.read(n),
                  let box = try? AES.GCM.SealedBox(nonce: Self.nonce(received), ciphertext: d.prefix(n - 16), tag: d.suffix(16)),
                  let plain = try? AES.GCM.open(box, using: receiveKey) else { return nil }
            received += 1
            return plain
        }

        @discardableResult
        public func write(_ d: Data) -> Bool {
            lock.lock(); defer { lock.unlock() }
            var rest = d[...]
            repeat {
                let part = rest.prefix(64 * 1024)
                rest = rest.dropFirst(part.count)
                guard let box = try? AES.GCM.seal(part, using: sendKey, nonce: Self.nonce(sent)) else { return false }
                sent += 1
                var f = Data(capacity: part.count + 20)
                f.put32(UInt32(box.ciphertext.count + 16))
                f.append(box.ciphertext); f.append(box.tag)
                guard s.write(f) else { return false }
            } while !rest.isEmpty
            return true
        }

        public func close() { s.close() }
    }

    // MARK: Forward (what `adb forward` does): a port on this Mac's loopback to a socket on the phone

    private var listener: Int32 = -1

    public func forward(to name: String) throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, len) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        guard ok else { Darwin.close(fd); throw Failure(description: "Couldn’t open a local port.") }
        listener = fd
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { return }
                guard let self else { Darwin.close(c); return }
                let local = TCPSocket(accepted: c)
                // Before taking the next one: the window server tells its sockets (video, audio,
                // control) apart only by the order they arrive in.
                guard let up = try? self.open("connect " + name) else { local.close(); continue }
                Thread.detachNewThread {
                    Thread.detachNewThread {
                        while let d = local.readSome() { if !up.write(d) { break } }
                        up.close(); local.close()
                    }
                    while let d = up.read() { if !local.write(d) { break } }
                    up.close(); local.close()
                }
            }
        }
        return UInt16(bigEndian: a.sin_port)
    }

    public func stopForward() {
        guard listener >= 0 else { return }
        shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
        listener = -1
    }
}
