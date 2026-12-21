import CoreWLAN
import AppKit
import CoreBluetooth
import CryptoKit
import Security

/// "Connect through the phone": switch on the phone's hotspot and join it from the Mac.
///
/// Only the shell user may switch tethering on, so Portoid keeps a small helper running on the
/// phone (started over adb; it lives until the phone restarts). With adb connected the Mac asks
/// it directly. With no network at all (so no adb), the Mac asks Portoid's phone app over
/// Bluetooth LE, which passes the request to the helper; requests carry an HMAC made with a
/// secret the Mac handed over adb. The hotspot's name and password are cached in the Keychain
/// whenever the phone is connected, so the Mac can join without asking the phone for them.
@MainActor
final class PhoneHotspot: NSObject, ObservableObject {
    static let shared = PhoneHotspot()

    @Published private(set) var busy = false
    @Published private(set) var joined = false
    @Published var status: String?

    private let helperPath = "/data/local/tmp/portoid-helper.jar"
    /// When each phone was last set up; redone after a while (the phone may have restarted).
    private var setUp: [String: Date] = [:]

    func resetSetup() { setUp.removeAll() }

    /// Settings changed: if the Bluetooth option flipped, set the phone up again on the next check.
    /// The phone's Bluetooth listener serves the hotspot button and walk-away lock.
    static var bluetoothWanted: Bool {
        Prefs.d.bool(forKey: Prefs.Key.hotspotBluetooth) || Prefs.d.bool(forKey: WalkAwayLock.enabledKey)
    }
    private var lastBluetoothPref = PhoneHotspot.bluetoothWanted
    func settingsChanged(device t: Transport?) {
        let now = Self.bluetoothWanted
        guard now != lastBluetoothPref else { return }
        lastBluetoothPref = now
        resetSetup()
        if let t { Task { await setup(t) } }
    }

    nonisolated static func log(_ s: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Portoid/hotspot.log")
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }

    var available: Bool { Keychain.get("wifi") != nil }

    /// Whether this Mac's Wi-Fi is on the phone's own hotspot (the name needs Location access;
    /// without it, only a hotspot Portoid joined itself counts).
    var macOnHotspot: Bool {
        if joined { return true }
        guard let creds = Keychain.get("wifi"),
              let o = try? JSONSerialization.jsonObject(with: creds) as? [String: String],
              let ssid = o["ssid"], let now = CWWiFiClient.shared().interface()?.ssid() else { return false }
        return now == ssid
    }

    // MARK: Setup, each time the phone connects over adb

    func setup(_ t: Transport) async {
        if let at = setUp[t.serial], Date().timeIntervalSince(at) < 300 { return }
        guard let adb = Tools.adb,
              let jar = Bundle.main.url(forResource: "icon-helper", withExtension: "jar"),
              let data = try? Data(contentsOf: jar) else { return }
        setUp[t.serial] = Date()
        let s = t.serial
        // The helper: copy it if it changed (restarting the running one), then start it if needed.
        let want = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let have = await run(adb, ["-s", s, "shell", "md5sum \(helperPath) 2>/dev/null"], timeout: 15).out
        if !have.hasPrefix(want) {
            _ = await run(adb, ["-s", s, "push", jar.path, helperPath], timeout: 60)
            _ = await run(adb, ["-s", s, "shell", "C=me.tinius.portoid.Daem; pkill -f \"${C}on serve\""], timeout: 15)
        }
        await startHelper(t, always: true)
        // Cache the hotspot's name and password.
        if let st = await helper(t, "hotspot-status"), let d = st.data(using: .utf8),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let ssid = o["ssid"] as? String, !ssid.isEmpty, let pass = o["passphrase"] as? String {
            Keychain.set("wifi", (try? JSONSerialization.data(withJSONObject: ["ssid": ssid, "passphrase": pass])) ?? Data())
            joined = joined && (o["on"] as? Bool ?? false)
        }
        // Bluetooth: Portoid's phone app listens for hotspot requests signed with a shared secret.
        let pkg = Companion.package
        for p in ["BLUETOOTH_ADVERTISE", "BLUETOOTH_CONNECT", "WRITE_SECURE_SETTINGS"] {
            _ = await run(adb, ["-s", s, "shell", "pm grant \(pkg) android.permission.\(p)"], timeout: 15)
        }
        if Self.bluetoothWanted {
            let secret = Keychain.get("secret") ?? {
                var b = [UInt8](repeating: 0, count: 32)
                _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
                let d = Data(b)
                Keychain.set("secret", d)
                return d
            }()
            let r = await Companion.hotspotBluetooth(t, secret: secret)
            Self.log("bluetooth listener: \(r ?? "no answer")")
            WalkAwayLock.shared.update()
            BluetoothLink.shared.update()
        } else {
            _ = await Companion.hotspotBluetooth(t, secret: nil)
        }
    }

    private var helperChecked: [String: Date] = [:]

    /// Starts the helper if it isn't running. Called on every poll; checks the phone at most every
    /// 3 minutes, so the helper is there for a Bluetooth hotspot request even after hours connected.
    func startHelper(_ t: Transport, always: Bool = false) async {
        guard Self.bluetoothWanted || always, let adb = Tools.adb else { return }
        if !always, let at = helperChecked[t.serial], Date().timeIntervalSince(at) < 180 { return }
        guard setUp[t.serial] != nil else { return }   // the first setup pushes the helper
        helperChecked[t.serial] = Date()
        // The class name is split so this very command line (sh -c …) doesn't match itself.
        let find = "C=me.tinius.portoid.Daem; pgrep -f \"${C}on serve\""
        let r = await run(adb, ["-s", t.serial, "shell",
            "\(find) >/dev/null && echo running || (CLASSPATH=\(helperPath) setsid app_process / ${C}on serve </dev/null >/dev/null 2>&1 & sleep 1; \(find) >/dev/null && echo started || echo failed; tail -n 3 /data/local/tmp/portoid-helper.log 2>/dev/null)"],
            timeout: 20)
        let out = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        if always || out != "running" { Self.log("helper: \(out)") }
    }

    /// One command to the helper, run directly as the shell user over adb.
    private func helper(_ t: Transport, _ cmd: String) async -> String? {
        guard let adb = Tools.adb else { return nil }
        let r = await run(adb, ["-s", t.serial, "shell",
                                "CLASSPATH=\(helperPath) app_process / me.tinius.portoid.Daemon \(cmd)"], timeout: 30)
        guard let line = r.out.split(whereSeparator: \.isNewline).last.map(String.init) else { return nil }
        if line.hasPrefix("ok ") { return String(line.dropFirst(3)) }
        Self.log("helper \(cmd): \(line)")
        return nil
    }

    // MARK: Connect and disconnect (from the menu)

    func toggle(device t: Transport?) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            if joined { await turnOff(t) } else { await turnOn(t) }
        }
    }

    func turnOn(_ t: Transport?) async {
        guard let creds = Keychain.get("wifi"),
              let o = try? JSONSerialization.jsonObject(with: creds) as? [String: String],
              let ssid = o["ssid"], let pass = o["passphrase"] else {
            status = "Connect the phone over Wi-Fi or USB once first."
            return
        }
        status = "Turning on the hotspot…"
        var ok = false
        if let t, await helper(t, "hotspot-on") != nil { ok = true }
        if !ok {
            let r = await BluetoothRequest.send(on: true)
            Self.log("bluetooth on: \(r)")
            ok = r.hasPrefix("ok")
            if !ok { status = Self.explain(r); return }
        }
        status = "Joining \(ssid)…"
        if await Self.join(ssid: ssid, password: pass) {
            joined = true
            status = nil
        } else {
            status = "The hotspot is on, but the Mac couldn’t join \(ssid). Choose it in the Wi-Fi menu."
        }
    }

    func turnOff(_ t: Transport?) async {
        status = "Turning off the hotspot…"
        var ok = false
        if let t, await helper(t, "hotspot-off") != nil { ok = true }
        if !ok {
            let r = await BluetoothRequest.send(on: false)
            Self.log("bluetooth off: \(r)")
            ok = r.hasPrefix("ok")
        }
        joined = false
        status = ok ? nil : "Couldn’t reach the phone to turn its hotspot off."
    }

    /// Test hook (`defaults write me.tinius.portoid hotspotTest ble|join`, then launch):
    /// "ble" switches the hotspot on and off over Bluetooth only; "join" also joins it from the Mac.
    func runTest(_ mode: String) async {
        Self.log("test \(mode): start")
        if mode == "ble" {
            Self.log("test ble on: \(await BluetoothRequest.send(on: true))")
            try? await Task.sleep(for: .seconds(6))
            Self.log("test ble off: \(await BluetoothRequest.send(on: false))")
        } else if mode == "join" {
            await turnOn(nil)
            Self.log("test join: joined=\(joined) status=\(status ?? "-")")
            let ports = await run("/usr/sbin/networksetup", ["-getairportnetwork", "en0"], timeout: 15).out
            Self.log("test join: \(ports.trimmingCharacters(in: .whitespacesAndNewlines))")
            let ping = await run("/sbin/ping", ["-c", "2", "-t", "5", "1.1.1.1"], timeout: 10)
            Self.log("test join: internet \(ping.ok ? "reachable" : "not reachable")")
            try? await Task.sleep(for: .seconds(3))
            await turnOff(nil)
            Self.log("test join: off joined=\(joined) status=\(status ?? "-")")
        }
        Self.log("test \(mode): done")
    }

    private static func explain(_ r: String) -> String {
        if r.contains("helper not running") { return "Portoid’s helper on the phone isn’t running (it stops when the phone restarts). Connect the phone over Wi-Fi or USB once." }
        if r.contains("prove it’s yours") { return "A phone answered over Bluetooth but not with this Mac’s key. Connect the phone over Wi-Fi or USB once to set it up again." }
        if r.contains("not found") { return "Couldn’t find the phone over Bluetooth. Is Bluetooth on, and the phone nearby?" }
        if r.contains("Bluetooth is off") || r.contains("unauthorized") { return r }
        return "Couldn’t turn on the hotspot (\(r))."
    }

    /// Joins the phone's hotspot through CoreWLAN, retrying while the hotspot starts. The
    /// password stays in this process (networksetup would put it on a command line, where
    /// every process on the Mac can read it); networksetup is the fallback only when CoreWLAN
    /// can't see network names (no Location access).
    static func join(ssid: String, password: String) async -> Bool {
        let joined: Bool? = await Task.detached { () async -> Bool? in
            guard let wifi = CWWiFiClient.shared().interface() else { return nil }
            var sawNames = false
            for _ in 0..<8 {
                if let found = try? wifi.scanForNetworks(withName: ssid), let net = found.first {
                    do { try wifi.associate(to: net, password: password); return true }
                    catch { Self.log("join: \(error.localizedDescription)") }
                    sawNames = true
                } else if let all = try? wifi.scanForNetworks(withName: nil), all.contains(where: { $0.ssid != nil }) {
                    sawNames = true   // names are visible; the hotspot just isn't up yet
                }
                try? await Task.sleep(for: .seconds(3))
            }
            return sawNames ? false : nil
        }.value
        if let joined { return joined }
        log("join: CoreWLAN can't see network names; using networksetup")
        let ports = await run("/usr/sbin/networksetup", ["-listallhardwareports"], timeout: 15).out
        var iface = "en0"
        let lines = ports.components(separatedBy: "\n")
        for (i, l) in lines.enumerated() where l.contains("Wi-Fi") && i + 1 < lines.count {
            iface = lines[i + 1].replacingOccurrences(of: "Device: ", with: "").trimmingCharacters(in: .whitespaces)
        }
        for _ in 0..<8 {
            let r = await run("/usr/sbin/networksetup", ["-setairportnetwork", iface, ssid, password], timeout: 40)
            if r.ok && !r.combined.localizedCaseInsensitiveContains("could not") && !r.combined.contains("Error") { return true }
            log("join: \(r.combined.trimmingCharacters(in: .whitespacesAndNewlines))")
            try? await Task.sleep(for: .seconds(3))
        }
        return false
    }
}

// MARK: Bluetooth LE request

/// One signed command to Portoid's phone app over Bluetooth LE (see companion/Hotspot.java).
final class BluetoothRequest: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    static let service = CBUUID(string: "7b3e0001-5f2a-4c6d-9b1e-706f72746f69")
    static let nonceID = CBUUID(string: "7b3e0002-5f2a-4c6d-9b1e-706f72746f69")
    static let commandID = CBUUID(string: "7b3e0003-5f2a-4c6d-9b1e-706f72746f69")
    static let resultID = CBUUID(string: "7b3e0004-5f2a-4c6d-9b1e-706f72746f69")
    static let presenceID = CBUUID(string: "7b3e0005-5f2a-4c6d-9b1e-706f72746f69")

    /// The command written for a given nonce (see companion/Hotspot.java), or nil to give up.
    private let command: (Data, Data) -> Data?
    private let secret: Data
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var chars: [CBUUID: CBCharacteristic] = [:]
    private var done: ((String) -> Void)?
    private var sent = false
    /// Phones that failed the presence check (someone else's Portoid nearby): skipped.
    fileprivate var rejected: Set<UUID> = []
    private var challenge = Data()
    private let queue = DispatchQueue(label: "portoid.ble")

    private init(secret: Data, command: @escaping (Data, Data) -> Data?) {
        self.secret = secret
        self.command = command
    }

    /// Whether the phone app has been given the shared secret (set up over adb once).
    static var ready: Bool { Keychain.get("secret") != nil }

    /// Through the always-on Bluetooth link when it's up (a second connection to the same phone
    /// stalls), else a one-off connection.
    private static func overLink(_ fields: [String: Any]) async -> String? {
        guard await BluetoothLink.shared.connected, let r = await BluetoothLink.shared.command(fields) else { return nil }
        if !r.ok && r.text.contains("not over Bluetooth") { return nil }   // an older phone app
        PhoneHotspot.log("bluetooth: sent over the link")
        return r.ok ? r.text : "error \(r.text)"
    }

    static func send(on: Bool) async -> String {
        if let r = await overLink(["cmd": on ? "hotspot-on" : "hotspot-off"]) { return r }
        return await send { nonce, secret in
            let byte: UInt8 = on ? 0x31 : 0x30
            var msg = nonce
            msg.append(byte)
            var value = Data([byte])
            value.append(contentsOf: HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: secret)))
            return value
        }
    }

    /// A Wi-Fi network for the phone to save, encrypted (AES-GCM) with a key made from the secret.
    static func sendWiFi(ssid: String, security: String, password: String) async -> String {
        if let r = await overLink(["cmd": "wifi-add", "security": security,
                                   "ssid64": Data(ssid.utf8).base64EncodedString(),
                                   "pass64": Data(password.utf8).base64EncodedString()]) { return r }
        return await send { nonce, secret in
            let key = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data("portoid wifi v1".utf8),
                                                                            using: SymmetricKey(data: secret))))
            var plain = Data(ssid.utf8); plain.append(0)
            plain.append(Data(security.utf8)); plain.append(0)
            plain.append(Data(password.utf8))
            // A fresh random IV from the Mac each time (never one the other side supplies); the
            // phone's one-use nonce goes in the authenticated data, so a replay fails.
            var aad = Data([0x57]); aad.append(nonce)
            let iv = AES.GCM.Nonce()
            guard let box = try? AES.GCM.seal(plain, using: key, nonce: iv, authenticating: aad) else { return nil }
            var value = Data([0x57])   // "W"
            value.append(contentsOf: iv)
            value.append(box.ciphertext)
            value.append(box.tag)
            return value
        }
    }

    private static func send(_ command: @escaping (Data, Data) -> Data?) async -> String {
        guard let secret = Keychain.get("secret") else { return "error not set up" }
        let req = BluetoothRequest(secret: secret, command: command)
        return await withCheckedContinuation { c in
            req.queue.async {
                var finished = false
                req.done = { r in
                    guard !finished else { return }
                    finished = true
                    // Tear everything down so a late Bluetooth event can't act on this request.
                    if let p = req.peripheral { p.delegate = nil; req.central.cancelPeripheralConnection(p) }
                    req.central.stopScan()
                    req.central.delegate = nil
                    req.done = nil
                    req.peripheral = nil
                    c.resume(returning: r)
                }
                req.central = CBCentralManager(delegate: req, queue: req.queue)
                req.queue.asyncAfter(deadline: .now() + 60) {
                    guard let done = req.done else { return }
                    done(req.rejected.isEmpty
                         ? "error phone not found over Bluetooth"
                         : "error a phone answered over Bluetooth but couldn’t prove it’s yours")
                }
                // CoreBluetooth sometimes stops reporting a phone it already saw: restart the scan
                // every 10 seconds while nothing is connected.
                func rescan() {
                    req.queue.asyncAfter(deadline: .now() + 10) {
                        guard req.done != nil else { return }
                        if req.peripheral == nil, req.central.state == .poweredOn {
                            req.central.stopScan()
                            req.central.scanForPeripherals(withServices: [Self.service])
                        }
                        rescan()
                    }
                }
                rescan()
            }
        }
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn: PhoneHotspot.log("bluetooth: scanning"); c.scanForPeripherals(withServices: [Self.service])
        case .poweredOff: done?("error Bluetooth is off on the Mac")
        case .unauthorized: done?("error Portoid isn’t allowed to use Bluetooth (System Settings → Privacy & Security → Bluetooth)")
        case .unsupported: done?("error no Bluetooth LE")
        default: break
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        guard peripheral == nil, !rejected.contains(p.identifier) else { return }
        PhoneHotspot.log("bluetooth: found a phone (signal \(rssi))")
        peripheral = p
        c.stopScan()
        p.delegate = self
        c.connect(p)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) { p.discoverServices([Self.service]) }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        PhoneHotspot.log("bluetooth: connect failed: \(error?.localizedDescription ?? "-"); trying again")
        retry(p)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == Self.service }) else { done?("error service not found"); return }
        p.discoverCharacteristics([Self.nonceID, Self.commandID, Self.resultID, Self.presenceID], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for c in s.characteristics ?? [] { chars[c.uuid] = c }
        // First make sure it's this Mac's phone: it must answer a random challenge with the
        // shared secret. Nothing is sent to a phone that can't.
        guard let pc = chars[Self.presenceID] else { done?("error characteristic not found"); return }
        var b = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        challenge = Data(b)
        p.writeValue(challenge, for: pc, type: .withResponse)
    }

    /// The link dropped before an answer: connect again (until the overall time runs out).
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard done != nil, p.identifier == peripheral?.identifier else { return }
        PhoneHotspot.log("bluetooth: link dropped: \(error?.localizedDescription ?? "-"); trying again")
        retry(p)
    }

    private func retry(_ p: CBPeripheral) {
        p.delegate = nil
        peripheral = nil
        chars = [:]
        if sent { done?("error the Bluetooth link dropped after the request was sent"); return }
        central.scanForPeripherals(withServices: [Self.service])
    }

    /// Not our phone: let it go and look for another.
    private func reject(_ p: CBPeripheral) {
        PhoneHotspot.log("bluetooth: that phone didn’t prove the shared secret; looking for another")
        rejected.insert(p.identifier)
        p.delegate = nil
        central.cancelPeripheralConnection(p)
        peripheral = nil
        chars = [:]
        central.scanForPeripherals(withServices: [Self.service])
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if c.uuid == Self.presenceID {
            var msg = Data("portoid presence v1".utf8)
            msg.append(challenge)
            let want = Data(HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: secret)).prefix(16))
            guard error == nil, let got = c.value, got == want, let n = chars[Self.nonceID] else { reject(p); return }
            p.readValue(for: n)
            return
        }
        if c.uuid == Self.nonceID, !sent, let nonce = c.value, let cmd = chars[Self.commandID] {
            sent = true
            guard let value = command(nonce, secret) else { done?("error couldn’t build the request"); return }
            // One write, no long-write procedure (the phone accepts single writes only).
            guard value.count <= p.maximumWriteValueLength(for: .withResponse) else {
                done?("error too long for this Bluetooth link"); return
            }
            p.writeValue(value, for: cmd, type: .withResponse)
        } else if c.uuid == Self.resultID {
            let r = String(decoding: c.value ?? Data(), as: UTF8.self)
            if r == "pending" || r == "idle" {
                queue.asyncAfter(deadline: .now() + 0.5) { p.readValue(for: c) }
            } else {
                done?(r)
            }
        }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        if c.uuid == Self.presenceID {
            if error != nil { reject(p) } else { p.readValue(for: c) }
            return
        }
        if let error { done?("error request refused: \(error.localizedDescription)"); return }
        if let r = chars[Self.resultID] { p.readValue(for: r) }
    }
}

// MARK: Keychain

enum Keychain {
    private static let service = "me.tinius.portoid.hotspot"

    static func get(_ account: String) -> Data? {
        var out: AnyObject?
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    static func set(_ account: String, _ data: Data) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        if SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
            var add = q
            add[kSecValueData as String] = data
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}
