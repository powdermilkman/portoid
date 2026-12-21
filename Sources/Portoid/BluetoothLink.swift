import Foundation
import CoreBluetooth
import CryptoKit

/// Portoid's always-on Bluetooth link to the phone app (see companion/BleLink.java): an encrypted
/// LE L2CAP channel that carries notifications, calls, media and battery, and commands back,
/// when the phone isn't reachable over Wi-Fi or USB. App windows still need Wi-Fi or USB.
final class BluetoothLink: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, StreamDelegate, @unchecked Sendable {
    static let shared = BluetoothLink()
    static let psmID = CBUUID(string: "7b3e0006-5f2a-4c6d-9b1e-706f72746f69")

    /// Events from the phone (same JSON as the Wi-Fi stream, plus "battery"), on the main actor.
    @MainActor var onEvent: (([String: Any]) -> Void)?
    /// Called on the main actor when the link comes up or goes down.
    @MainActor var onChange: ((Bool) -> Void)?
    @MainActor private(set) var connected = false
    @MainActor private(set) var battery: (level: Int, charging: Bool)?
    /// The phone's Bluetooth name (what it's called in Settings → About → Device name).
    @MainActor private(set) var phoneName: String?
    /// The link's signal strength, read every second while it's up (walk-away lock uses it).
    @MainActor var onRSSI: ((Int) -> Void)?
    /// The phone this Mac has proven is its own (its adverts count for walk-away lock too).
    @MainActor private(set) var provenID: UUID?
    /// The phone's app predates the link: walk-away lock then makes its own connection.
    @MainActor private(set) var phoneHasNoLink = false

    private let queue = DispatchQueue(label: "portoid.link")
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var chars: [CBUUID: CBCharacteristic] = [:]
    private var challenge = Data()
    private var channel: CBL2CAPChannel?
    private var input: InputStream?
    private var output: OutputStream?
    private var inBuf = Data()
    private var outBuf = Data()
    private var secret = Data()
    private var mc = Data()
    private var sendKey: SymmetricKey?
    private var recvKey: SymmetricKey?
    private var sendCounter: UInt64 = 0
    private var recvCounter: UInt64 = 0
    private var ready = false
    private var wanted = false
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<(ok: Bool, text: String)?, Never>] = [:]
    private var rejected: Set<UUID> = []

    static func log(_ s: String) { PhoneHotspot.log("link: \(s)") }

    // MARK: Start / stop

    /// Keep the link up while there's a shared secret (set up over adb with the Bluetooth option).
    @MainActor func update() {
        let want = PhoneHotspot.bluetoothWanted && Keychain.get("secret") != nil
        queue.async {
            // Already on: look for the phone now (e.g. its app was just updated over adb).
            if want == self.wanted { if want, !self.ready { self.scan() }; return }
            self.wanted = want
            if want {
                self.secret = Keychain.get("secret") ?? Data()
                if self.central == nil { self.central = CBCentralManager(delegate: self, queue: self.queue) }
                else if self.central?.state == .poweredOn { self.scan() }
            } else {
                self.teardown("switched off")
                self.central?.stopScan()
            }
        }
    }

    private func scan() {
        guard wanted, let c = central, c.state == .poweredOn, peripheral == nil else { return }
        if !c.isScanning { Self.log("scanning") }
        c.scanForPeripherals(withServices: [BluetoothRequest.service])
    }

    private func teardown(_ why: String) {
        let was = ready
        ready = false
        input?.close(); output?.close()
        input = nil; output = nil; channel = nil
        inBuf.removeAll(); outBuf.removeAll()
        sendKey = nil; recvKey = nil
        if let p = peripheral { p.delegate = nil; central?.cancelPeripheralConnection(p) }
        peripheral = nil
        chars = [:]
        for (_, c) in pending { c.resume(returning: nil) }
        pending.removeAll()
        if was { Self.log("down: \(why)") }
        Task { @MainActor in
            self.connected = false
            if was { self.onChange?(false) }
        }
    }

    /// Drop and look again after a pause (the phone may be out of range for a while).
    private func retry(_ why: String) {
        if !ready { Self.log("retrying: \(why)") }
        teardown(why)
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in self?.scan() }
    }

    // MARK: Bluetooth LE

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        Self.log("Bluetooth state \(c.state.rawValue)")
        if c.state == .poweredOn { scan() } else { teardown("Bluetooth \(c.state.rawValue)") }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        guard wanted, peripheral == nil, !rejected.contains(p.identifier) else { return }
        Self.log("found the phone (signal \(rssi)); connecting")
        peripheral = p
        c.stopScan()
        p.delegate = self
        c.connect(p)
        // Any step can stall (a connection that never completes, a read never answered): start over.
        queue.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.peripheral === p, !self.ready else { return }
            self.retry("connecting took too long")
        }
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        Self.log("connected; checking it's this Mac's phone")
        p.discoverServices([BluetoothRequest.service])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        retry("connect failed")
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p.identifier == peripheral?.identifier else { return }
        retry("disconnected")
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == BluetoothRequest.service }) else { retry("no service"); return }
        p.discoverCharacteristics([BluetoothRequest.presenceID, Self.psmID], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for c in s.characteristics ?? [] { chars[c.uuid] = c }
        guard let pc = chars[BluetoothRequest.presenceID], chars[Self.psmID] != nil else {
            // An older phone app without the link: try again later, quietly.
            Self.log("the phone app has no link yet (older version); trying again in a minute")
            Task { @MainActor in self.phoneHasNoLink = true }
            teardown("phone app has no link yet")
            queue.asyncAfter(deadline: .now() + 60) { [weak self] in self?.scan() }
            return
        }
        var b = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        challenge = Data(b)
        p.writeValue(challenge, for: pc, type: .withResponse)
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        if c.uuid == BluetoothRequest.presenceID {
            if error != nil { retry("presence write failed") } else { p.readValue(for: c) }
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if c.uuid == BluetoothRequest.presenceID {
            var msg = Data("portoid presence v1".utf8)
            msg.append(challenge)
            let want = Data(HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: secret)).prefix(16))
            guard error == nil, c.value == want, let psm = chars[Self.psmID] else {
                Self.log("a phone that isn't this Mac's answered; ignoring it")
                rejected.insert(p.identifier)
                retry("not our phone")
                return
            }
            Self.log("proven; opening the channel")
            p.readValue(for: psm)
        } else if c.uuid == Self.psmID {
            guard let v = c.value, v.count == 2 else { retry("no PSM"); return }
            let psm = CBL2CAPPSM(UInt16(v[v.startIndex]) << 8 | UInt16(v[v.startIndex + 1]))
            guard psm != 0 else { retry("phone isn't listening"); return }
            p.openL2CAPChannel(psm)
        }
    }

    func peripheral(_ p: CBPeripheral, didOpen ch: CBL2CAPChannel?, error: Error?) {
        guard let ch, error == nil else { retry("channel: \(error?.localizedDescription ?? "-")"); return }
        channel = ch
        input = ch.inputStream
        output = ch.outputStream
        for s in [input as Stream?, output as Stream?] {
            guard let s else { continue }
            s.delegate = self
            if let i = s as? InputStream { CFReadStreamSetDispatchQueue(i, queue) }
            if let o = s as? OutputStream { CFWriteStreamSetDispatchQueue(o, queue) }
            s.open()
        }
        var b = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        mc = Data(b)
        var hello = Data("PL1".utf8)
        hello.append(mc)
        write(hello)
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.channel === ch, !self.ready else { return }
            self.retry("handshake timed out")
        }
    }

    private func readRSSI() {
        guard ready, let p = peripheral else { return }
        p.readRSSI()
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.readRSSI() }
    }

    func peripheral(_ p: CBPeripheral, didReadRSSI rssi: NSNumber, error: Error?) {
        let v = rssi.intValue
        guard error == nil, v < 0, v > -127 else { return }
        Task { @MainActor in self.onRSSI?(v) }
    }

    // MARK: Streams and frames

    func stream(_ s: Stream, handle e: Stream.Event) {
        switch e {
        case .hasBytesAvailable:
            guard let i = input else { return }
            var buf = [UInt8](repeating: 0, count: 4096)
            while i.hasBytesAvailable {
                let n = i.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                inBuf.append(contentsOf: buf[0..<n])
            }
            consume()
        case .hasSpaceAvailable:
            flush()
        case .errorOccurred:
            retry("channel error: \(s.streamError?.localizedDescription ?? "-")")
        case .endEncountered:
            retry("the phone closed the channel")
        default:
            break
        }
    }

    private func write(_ d: Data) {
        outBuf.append(d)
        flush()
    }

    private func flush() {
        guard let o = output, o.hasSpaceAvailable, !outBuf.isEmpty else { return }
        let n = outBuf.withUnsafeBytes { o.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: outBuf.count) }
        if n > 0 { outBuf.removeFirst(n) }
    }

    private func key(_ label: String, _ pc: Data) -> Data {
        var m = Data(label.utf8); m.append(mc); m.append(pc)
        return Data(HMAC<SHA256>.authenticationCode(for: m, using: SymmetricKey(data: secret)))
    }

    private func nonce(_ n: UInt64) -> AES.GCM.Nonce {
        var d = Data(repeating: 0, count: 4)
        withUnsafeBytes(of: n.bigEndian) { d.append(contentsOf: $0) }
        return try! AES.GCM.Nonce(data: d)
    }

    private func consume() {
        if !ready {
            guard inBuf.count >= 32 else { return }
            let pc = Data(inBuf.prefix(16))
            let proof = Data(inBuf.dropFirst(16).prefix(16))
            inBuf.removeFirst(32)
            guard key("portoid link v1 phone", pc).prefix(16) == proof else { retry("phone failed the handshake"); return }
            write(Data(key("portoid link v1 mac", pc).prefix(16)))
            sendKey = SymmetricKey(data: key("portoid link v1 m2p", pc))
            recvKey = SymmetricKey(data: key("portoid link v1 p2m", pc))
            sendCounter = 0; recvCounter = 0
            ready = true
            Self.log("up")
            readRSSI()
            let name = peripheral?.name
            let id = peripheral?.identifier
            Task { @MainActor in
                self.provenID = id
                self.phoneHasNoLink = false
                if let name, !name.isEmpty { self.phoneName = name }
                self.connected = true
                self.onChange?(true)
            }
        }
        while inBuf.count >= 4 {
            let len = Int(inBuf.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            guard len >= 16, len <= 1 << 20 else { retry("bad frame"); return }
            guard inBuf.count >= 4 + len else { return }
            let frame = Data(inBuf.dropFirst(4).prefix(len))
            inBuf.removeFirst(4 + len)
            guard let k = recvKey,
                  let box = try? AES.GCM.SealedBox(nonce: nonce(recvCounter), ciphertext: frame.dropLast(16), tag: frame.suffix(16)),
                  let plain = try? AES.GCM.open(box, using: k) else { retry("frame failed to decrypt"); return }
            recvCounter += 1
            guard let obj = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else { continue }
            receive(obj)
        }
    }

    private func receive(_ o: [String: Any]) {
        let type = o["type"] as? String
        if type == "reply", let id = (o["id"] as? NSNumber)?.intValue, let c = pending.removeValue(forKey: id) {
            c.resume(returning: (o["ok"] as? Bool ?? false, o["text"] as? String ?? ""))
            return
        }
        if type == "hello" { return }
        Task { @MainActor in
            if type == "battery", let l = (o["level"] as? NSNumber)?.intValue {
                self.battery = (l, o["charging"] as? Bool ?? false)
            }
            self.onEvent?(o)
        }
    }

    private func send(_ o: [String: Any]) -> Bool {
        guard ready, let k = sendKey, let plain = try? JSONSerialization.data(withJSONObject: o),
              let box = try? AES.GCM.seal(plain, using: k, nonce: nonce(sendCounter)) else { return false }
        sendCounter += 1
        var sealed = box.ciphertext
        sealed.append(box.tag)
        var head = Data()
        withUnsafeBytes(of: UInt32(sealed.count).bigEndian) { head.append(contentsOf: $0) }
        write(head + sealed)
        return true
    }

    /// One command to the phone app over the link (the same names and extras as over adb), or nil
    /// if the link is down or the phone doesn't answer within 15 seconds.
    func command(_ fields: [String: Any]) async -> (ok: Bool, text: String)? {
        await withCheckedContinuation { (c: CheckedContinuation<(ok: Bool, text: String)?, Never>) in
            queue.async {
                let id = self.nextID
                self.nextID += 1
                var o = fields
                o["id"] = id
                self.pending[id] = c
                if !self.send(o) { self.pending.removeValue(forKey: id)?.resume(returning: nil); return }
                self.queue.asyncAfter(deadline: .now() + 15) {
                    self.pending.removeValue(forKey: id)?.resume(returning: nil)
                }
            }
        }
    }
}
