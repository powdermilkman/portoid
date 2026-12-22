import Foundation

/// One line of `adb devices -l`. The same phone can show up several times:
/// over USB, as an IP:port, and as an mDNS service name.
struct Transport: Equatable {
    /// Preference order: a cable, then the phone's Wireless-debugging name (adb follows it when
    /// the phone's address or port changes), then a fixed IP:port (dies with the address).
    enum Kind: Int, Comparable {
        case usb = 0, mdns = 1, tcp = 2
        static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
        var label: String { ["USB", "Wi-Fi", "Wi-Fi (address)"][rawValue] }
    }

    let serial: String
    let state: String
    let model: String
    let device: String
    /// The name set on the phone (Settings → About phone → Device name), once read.
    var name: String? = nil

    var kind: Kind {
        if serial.contains("._adb") || serial.hasPrefix("adb-") { return .mdns }
        if serial.contains(":") { return .tcp }
        return .usb
    }
    var ready: Bool { state == "device" }
    /// Not adb at all: windows go through WindowTunnel.
    @MainActor var isTunnel: Bool { serial == WindowTunnel.serial }
    /// Identifies the physical phone across its transports.
    var deviceKey: String { "\(model)/\(device)" }
    var displayName: String { name ?? model.replacingOccurrences(of: "_", with: " ") }
}

@MainActor
final class DeviceManager: ObservableObject {
    enum Status: Equatable {
        case idle
        case searching
        case connected(Transport)
        case problem(String)
    }

    @Published private(set) var status: Status = .idle
    /// All phones currently ready, one transport each (the preferred one).
    @Published private(set) var phones: [Transport] = []
    @Published var locked = false
    @Published var battery: BatteryState?
    /// The phone is on the network with Wireless debugging on, but refuses this Mac's key.
    @Published private(set) var needsPairing = false

    private var busy = false

    var current: Transport? {
        if case .connected(let t) = status { return t }
        return nil
    }

    /// The phone app can be reached: over adb, or the Bluetooth link (no app windows then).
    var reachable: Bool { current != nil || BluetoothLink.shared.connected }

    func choose(_ t: Transport) {
        Prefs.preferredDevice = t.deviceKey
        status = .connected(t)
    }

    /// Find the phone and pick which connection to use. With `reconnect`,
    /// tries `adb connect` (mDNS first, then the saved address) when no phone is ready.
    func refresh(reconnect: Bool = true) async {
        guard !busy else { return }
        guard let adb = Tools.adb else {
            status = .problem("adb not found. Install it with: brew install android-platform-tools")
            return
        }
        busy = true
        defer { busy = false }
        if current == nil { status = .searching }

        await Tools.ensureAdbServer()
        var transports = await list(adb)
        // An IP:port left offline (the phone moved to a new address or port): drop it, so
        // nothing keeps trying it while the phone is reachable another way.
        let dead = transports.filter { $0.kind == .tcp && $0.state == "offline" }
        if !dead.isEmpty, transports.contains(where: \.ready) {
            for t in dead { _ = await run(adb, ["disconnect", t.serial], timeout: 5) }
            transports.removeAll { dead.contains($0) }
        }

        if !transports.contains(where: \.ready) && reconnect {
            await connect(adb, stale: transports)
            transports = await list(adb)
        }

        let ready = transports.filter(\.ready)
        // Best transport per physical phone: USB, then the mDNS name, then IP:port.
        var best: [String: Transport] = [:]
        for t in ready {
            if let b = best[t.deviceKey], b.kind <= t.kind { continue }
            best[t.deviceKey] = t
        }
        // The name the user gave the phone. Read each poll (cheap), so a rename shows up within ~20 s.
        for (key, t) in best {
            // The name set in Settings → About is the Bluetooth name; device_name can be left at the model.
            let r = await run(adb, ["-s", t.serial, "shell",
                "n=$(settings get secure bluetooth_name); case \"$n\" in ''|null) settings get global device_name;; *) echo \"$n\";; esac"], timeout: 10)
            let n = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            if !n.isEmpty, n != "null", !n.contains("rror") { best[key]?.name = n }
        }
        phones = best.values.sorted { $0.displayName < $1.displayName }

        if !phones.isEmpty, needsPairing { needsPairing = false }
        guard !phones.isEmpty else {
            if needsPairing {
                status = .problem("The phone doesn’t trust this Mac any more. Pair it again.")
            } else if let t = transports.first(where: { $0.state == "unauthorized" }) {
                status = .problem("\(t.serial) is unauthorized. Accept the debugging prompt on the phone.")
            } else if transports.contains(where: { $0.state == "offline" }) {
                status = .problem("Phone is offline. Turn Wireless debugging off and on, then Reconnect.")
            } else if PhoneHotspot.shared.macOnHotspot {
                status = .problem("The Mac is on the phone’s hotspot, but Android runs Wireless debugging only while the phone itself is on a Wi-Fi network. Join the phone to a Wi-Fi network (a car’s works), or use a USB cable.")
            } else {
                status = .problem("No phone found. Is Wireless debugging on, on the same Wi-Fi?")
            }
            return
        }

        let chosen = phones.first { $0.deviceKey == Prefs.preferredDevice } ?? phones[0]
        if chosen.kind == .tcp { Prefs.lastAddress = chosen.serial }
        if chosen.kind == .mdns,
           let addr = await mdnsServices(adb).first(where: { chosen.serial.hasPrefix($0.instance + ".") })?.address {
            // Remember the IP:port behind the mDNS name for next time.
            Prefs.lastAddress = addr
        }
        if status != .connected(chosen) { Self.log("using \(chosen.serial)"); status = .connected(chosen) }
        let isLocked = await PhoneUnlocker.isLocked(chosen)
        if locked != isLocked { locked = isLocked }
    }

    private func list(_ adb: String) async -> [Transport] {
        let r = await run(adb, ["devices", "-l"], timeout: 10)
        return r.out.split(separator: "\n").dropFirst().compactMap { line in
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2 else { return nil }
            var props: [String: String] = [:]
            for p in parts.dropFirst(2) {
                let kv = p.split(separator: ":", maxSplits: 1).map(String.init)
                if kv.count == 2 { props[kv[0]] = kv[1] }
            }
            return Transport(serial: parts[0], state: parts[1],
                             model: props["model"] ?? parts[0],
                             device: props["device"] ?? "")
        }
    }

    /// Wireless debugging services: macOS Bonjour first (current), then `adb mdns services`
    /// (can be stale), then legacy tcpip ones.
    private func mdnsServices(_ adb: String) async -> [(instance: String, address: String)] {
        let bonjour = await Bonjour.find("_adb-tls-connect._tcp.", seconds: 2)
        let r = await run(adb, ["mdns", "services"], timeout: 8)
        var tls: [(String, String)] = bonjour.map { ($0.name, $0.address) }
        var plain: [(String, String)] = []
        for line in r.out.split(separator: "\n") {
            let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard cols.count >= 3, cols[2].contains(":") else { continue }
            if cols[1].hasPrefix("_adb-tls-connect"), !tls.contains(where: { $0.1 == cols[2] }) { tls.append((cols[0], cols[2])) }
            else if cols[1].hasPrefix("_adb._tcp") { plain.append((cols[0], cols[2])) }
        }
        return (tls + plain).map { (instance: $0.0, address: $0.1) }
    }

    private func connect(_ adb: String, stale: [Transport]) async {
        // An old IP:port left offline (e.g. Wireless debugging restarted on a new port).
        for t in stale where t.kind == .tcp && t.state == "offline" {
            _ = await run(adb, ["disconnect", t.serial], timeout: 5)
        }
        let saved = Prefs.lastAddress
        let savedHost = saved.split(separator: ":").first.map(String.init) ?? ""
        let services = await mdnsServices(adb)
        var candidates = services.map(\.address)
        // Same host as last time first.
        candidates.sort { a, b in a.hasPrefix(savedHost + ":") && !b.hasPrefix(savedHost + ":") }
        if !saved.isEmpty && !candidates.contains(saved) { candidates.append(saved) }

        var refusedTLS = false
        var tried: [String] = []
        defer { if needsPairing || !tried.contains(where: { $0.contains("connected to") }) {
            // Logged only when it changes, so a long outage is a line or two, not one every 5 s.
            let summary = "no phone ready; adverts: \(services.map(\.address)); tried: \(tried)"
            if summary != lastConnectLog { lastConnectLog = summary; Self.log(summary) }
        } }
        for addr in candidates {
            let r = await run(adb, ["connect", addr], timeout: 8)
            let answer = r.combined.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
            tried.append("\(addr) → \(answer.isEmpty ? "no answer" : String(answer.prefix(80)))")
            if r.combined.contains("connected to") { needsPairing = false; Self.log("connected to \(addr)"); lastConnectLog = ""; return }
            // Wireless debugging is advertising this port but the connection was refused:
            // the TLS handshake failed because the phone no longer trusts our key.
            if services.contains(where: { $0.address == addr }), r.combined.contains("failed to connect") {
                refusedTLS = await Self.portOpen(addr)
            }
        }
        needsPairing = refusedTLS
    }

    private var lastConnectLog = ""

    /// Connection troubles, for working out later why the phone wasn't found.
    static func log(_ s: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Portoid/connection.log")
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }

    /// A plain TCP connect, to tell "nothing there" from "there, but refused us".
    private static func portOpen(_ addr: String) async -> Bool {
        let parts = addr.split(separator: ":")
        guard parts.count == 2, let port = UInt16(parts[1]) else { return false }
        let host = String(parts[0])
        return await Task.detached {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var a = sockaddr_in()
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian
            inet_pton(AF_INET, host, &a.sin_addr)
            return withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        }.value
    }
}
