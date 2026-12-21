import Foundation

/// macOS's own Bonjour, as a fallback for `adb mdns services` (adb's discovery went stale
/// when Wireless debugging restarted on a new port, while Bonjour saw the change at once).
@MainActor
final class Bonjour: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    struct Service: Hashable { let name: String; let host: String; let port: Int
        var address: String { "\(host):\(port)" } }

    private let browser = NetServiceBrowser()
    private var pending: [NetService] = []
    private var found: [Service] = []

    /// Browse `type` (e.g. "_adb-tls-connect._tcp.") for `seconds` and resolve what appears.
    static func find(_ type: String, seconds: Double = 2.5) async -> [Service] {
        let b = Bonjour()
        return await b.run(type, seconds: seconds)
    }

    private func run(_ type: String, seconds: Double) async -> [Service] {
        browser.delegate = self
        browser.searchForServices(ofType: type, inDomain: "local.")
        try? await Task.sleep(for: .seconds(seconds))
        browser.stop()
        pending.forEach { $0.stop() }
        return found
    }

    nonisolated func netServiceBrowser(_ b: NetServiceBrowser, didFind s: NetService, moreComing: Bool) {
        MainActor.assumeIsolated {
            pending.append(s)
            s.delegate = self
            s.resolve(withTimeout: 2)
        }
    }

    nonisolated func netServiceDidResolveAddress(_ s: NetService) {
        MainActor.assumeIsolated {
            for data in s.addresses ?? [] {
                guard let ip = Self.ipv4(data) else { continue }
                let svc = Service(name: s.name, host: ip, port: s.port)
                if !found.contains(svc) { found.append(svc) }
            }
        }
    }

    private static func ipv4(_ data: Data) -> String? {
        data.withUnsafeBytes { raw -> String? in
            guard let sa = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self),
                  sa.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
            var addr = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
            return String(cString: buf)
        }
    }
}

/// "Pair device with QR code": the Mac shows a QR code with a service name and password;
/// the phone scans it and advertises `_adb-tls-pairing._tcp` under that name; the Mac then
/// runs `adb pair ip:port password`. Same scheme Android Studio uses.
@MainActor
final class QRPairing: ObservableObject {
    static let shared = QRPairing()
    enum State: Equatable { case waiting, pairing, done, failed(String) }
    var isRunning: Bool { task != nil && (state == .waiting || state == .pairing) }
    @Published var state: State = .waiting
    @Published private(set) var name = QRPairing.newName()
    private(set) var password = QRPairing.newPassword()
    static func newName() -> String { "portoid-" + String(UUID().uuidString.prefix(6)).lowercased() }
    static func newPassword() -> String { String((0..<10).map { _ in "abcdefghjkmnpqrstuvwxyz23456789".randomElement()! }) }
    var qrText: String { "WIFI:T:ADB;S:\(name);P:\(password);;" }
    private var task: Task<Void, Never>?

    func start(onPaired: @escaping () -> Void) {
        task?.cancel()
        if state != .waiting { name = Self.newName(); password = Self.newPassword() }  // fresh code for a retry
        state = .waiting
        Self.log("showing QR code for \(name)")
        task = Task { [weak self] in
            guard let self else { return }
            // Wait (up to ~3 min) for the phone to advertise our service name.
            for _ in 0..<60 {
                if Task.isCancelled { return }
                if let svc = await Bonjour.find("_adb-tls-pairing._tcp.", seconds: 3)
                    .first(where: { $0.name == self.name }) {
                    self.state = .pairing
                    Self.log("phone advertised \(svc.address); running adb pair")
                    guard let adb = Tools.adb else { self.state = .failed("adb not found"); return }
                    let r = await run(adb, ["pair", svc.address, self.password], timeout: 20)
                    Self.log("adb pair: \(r.combined.trimmingCharacters(in: .whitespacesAndNewlines))")
                    if r.combined.contains("Successfully paired") {
                        self.state = .done
                        onPaired()
                    } else {
                        self.state = .failed(r.combined.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    return
                }
            }
            Self.log("gave up: phone never advertised \(self.name)")
            self.state = .failed("The phone didn’t show up. Try again for a new code.")
        }
    }

    func cancel() {
        if task != nil, state == .waiting || state == .pairing { Self.log("cancelled (menu closed)") }
        task?.cancel()
    }

    static func log(_ s: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PhoneWindows/pairing.log")
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }
}
