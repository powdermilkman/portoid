import Foundation
import Network

/// App windows when Wireless debugging isn't there, e.g. on the phone's own hotspot (Android only
/// allows debugging while the phone is a guest on some Wi-Fi). Portoid's helper on the phone opens an
/// encrypted port for each window; it's asked over the Bluetooth link, with a new key every time.
/// See helper/…/Tunnel.java and PortoidViewer/Tunnel.swift.
@MainActor
final class WindowTunnel: ObservableObject {
    static let shared = WindowTunnel()

    /// The phone answers on a network this Mac is on too, so windows can open this way.
    @Published private(set) var available = false
    var onChange: (() -> Void)?

    static let serial = "tunnel"
    /// Stands in for an adb connection, so the rest of the app opens windows the usual way.
    var transport: Transport? {
        guard available, let key = Self.deviceKey else { return nil }
        let p = key.split(separator: "/", maxSplits: 1).map(String.init)
        guard p.count == 2 else { return nil }
        return Transport(serial: Self.serial, state: "device", model: p[0], device: p[1], name: Prefs.lastPhoneName)
    }

    /// The phone last connected over adb; before that was recorded, the one whose apps are saved.
    private static var deviceKey: String? {
        if let k = Prefs.d.string(forKey: "lastDeviceKey") { return k }
        let saved = Prefs.d.dictionaryRepresentation().keys.filter { $0.hasPrefix("apps.") }
        return saved.count == 1 ? String(saved[0].dropFirst(5)) : nil
    }

    private var probe: (port: UInt16, hosts: [String], at: Date)?
    private var checking = false
    private var lastCheck = Date.distantPast
    private var lastAsk = Date.distantPast
    private let paths = NWPathMonitor()

    func start() {
        paths.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.checkSoon() }
        }
        paths.start(queue: .main)
    }

    private var soon: Task<Void, Never>?

    /// Network and Bluetooth changes come in bursts: one check, once they've settled.
    func checkSoon() {
        soon?.cancel()
        soon = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { soon = nil; await check(force: true) }
        }
    }

    /// Asks the phone for a port: what a window needs to connect, as one line for its stdin.
    func request() async -> String? {
        guard let r = await ask() else { return nil }
        return "\(r.port) \(r.hosts.joined(separator: ",")) \(r.key)"
    }

    private func ask() async -> (port: UInt16, hosts: [String], key: String)? {
        guard BluetoothLink.shared.connected else { return nil }
        var b = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, b.count, &b) == errSecSuccess else { return nil }
        let key = Data(b).base64EncodedString()
        guard let r = await BluetoothLink.shared.command(["cmd": "tunnel-open", "key": key]) else { return nil }
        let f = r.text.split(separator: " ").map(String.init)
        guard r.ok, f.count == 3, f[0] == "ok", let port = UInt16(f[1]) else {
            if !r.text.contains("isn't on Wi-Fi") { PhoneHotspot.log("tunnel: \(r.text)") }
            return nil
        }
        return (port, f[2].split(separator: ",").map(String.init), key)
    }

    /// Whether the phone can be reached this way now. At most every 45 s, unless forced.
    func check(force: Bool = false) async {
        guard BluetoothLink.shared.connected else { set(false); return }
        guard !checking, force || Date().timeIntervalSince(lastCheck) > 45 else { return }
        checking = true
        defer { checking = false }
        lastCheck = Date()
        // An unused port closes after a minute, so one is good for the next checks too.
        if let p = probe, Date().timeIntervalSince(p.at) < 50 {
            for h in p.hosts where await Self.answers(h, p.port) { set(true); return }
        }
        // The phone allows eight at once: never ask for these faster than they close.
        guard Date().timeIntervalSince(lastAsk) > 15 else {
            set(false)
            lastCheck = .distantPast   // the next regular check (a few seconds) tries again
            return
        }
        lastAsk = Date()
        probe = await ask().map { ($0.port, $0.hosts, Date()) }
        guard let p = probe else { set(false); return }
        for h in p.hosts where await Self.answers(h, p.port) { set(true); return }
        set(false)
    }

    private func set(_ v: Bool) {
        guard v != available else { return }
        PhoneHotspot.log("tunnel: app windows \(v ? "available" : "not available") without debugging")
        available = v
        onChange?()
    }

    private static func answers(_ host: String, _ port: UInt16) async -> Bool {
        let c = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let q = DispatchQueue(label: "portoid.tunnel.probe")
        return await withCheckedContinuation { k in
            nonisolated(unsafe) var done = false   // only touched on q
            @Sendable func finish(_ ok: Bool) { if !done { done = true; c.cancel(); k.resume(returning: ok) } }
            c.stateUpdateHandler = { s in
                switch s {
                case .ready: finish(true)
                case .failed, .cancelled: finish(false)
                default: break
                }
            }
            c.start(queue: q)
            q.asyncAfter(deadline: .now() + 4) { finish(false) }
        }
    }
}
