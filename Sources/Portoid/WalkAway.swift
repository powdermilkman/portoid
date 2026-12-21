import AppKit
import CoreBluetooth
import CryptoKit

/// Lock the Mac when the phone walks away. The Mac connects to the phone's Bluetooth LE service,
/// writes a random challenge and checks the answer (HMAC with the shared secret), so only this
/// phone counts; then it reads the signal strength every second. When its signal stays weaker than the chosen distance, or it goes quiet, the screen
/// locks. It re-arms only once the phone has been near again while the Mac is unlocked, so working
/// without the phone doesn't lock the Mac over and over.
@MainActor
final class WalkAwayLock: NSObject, ObservableObject {
    static let shared = WalkAwayLock()

    /// Smoothed signal strength (dBm) of the last few seconds; nil when the phone isn't heard.
    @Published private(set) var rssi: Int?
    @Published private(set) var state = "Off"

    private var central: CBCentralManager?
    private var samples: [(at: Date, rssi: Int)] = []
    private var lastHeard: Date?
    private var farSince: Date?
    private var armed = false
    private var screenLocked = false
    private var timer: Timer?
    private var rejected: [UUID: Date] = [:]
    private var proven = false
    private var challenge = Data()
    static let presenceID = CBUUID(string: "7b3e0005-5f2a-4c6d-9b1e-706f72746f69")
    private var phone: CBPeripheral?
    private var rssiTimer: Timer?

    static let enabledKey = "walkAwayLock"
    static let thresholdKey = "walkAwayThreshold"   // dBm; weaker than this counts as away
    static let delayKey = "walkAwayDelay"           // seconds away before locking
    static let quietLimit: TimeInterval = 12        // not heard at all for this long = away

    var enabled: Bool { Prefs.d.bool(forKey: Self.enabledKey) }
    var threshold: Int { Prefs.d.object(forKey: Self.thresholdKey) as? Int ?? -75 }
    var delay: TimeInterval { Prefs.d.object(forKey: Self.delayKey) as? Double ?? 8 }

    /// Settings changed, or the app started.
    func update() {
        if enabled && Keychain.get("secret") != nil { start() } else { stop() }
    }

    private func start() {
        guard central == nil else { return }
        // The always-on Bluetooth link has already proven it's this phone: use its signal.
        BluetoothLink.shared.onRSSI = { [weak self] v in self?.heard(v) }
        central = CBCentralManager(delegate: self, queue: .main)
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(locked), name: .init("com.apple.screenIsLocked"), object: nil)
        dnc.addObserver(self, selector: #selector(unlocked), name: .init("com.apple.screenIsUnlocked"), object: nil)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.evaluate() }
        }
        state = "Looking for the phone…"
        Self.log("on: lock below \(threshold) dBm after \(Int(delay)) s")
    }

    private func stop() {
        guard central != nil || timer != nil else {
            if !enabled { state = "Off" }
            return
        }
        if let phone { central?.cancelPeripheralConnection(phone) }
        phone = nil; proven = false; rssiTimer?.invalidate(); rssiTimer = nil
        BluetoothLink.shared.onRSSI = nil
        central?.stopScan(); central = nil
        timer?.invalidate(); timer = nil
        DistributedNotificationCenter.default().removeObserver(self)
        samples.removeAll(); rssi = nil; armed = false; farSince = nil
        state = enabled ? "Needs the phone connected once" : "Off"
        Self.log("off")
    }

    @objc private func locked() { screenLocked = true; armed = false; farSince = nil }
    @objc private func unlocked() { screenLocked = false; farSince = nil }

    private func heard(_ value: Int) {
        let now = Date()
        lastHeard = now
        samples.append((now, value))
        samples.removeAll { now.timeIntervalSince($0.at) > 10 }
        // Median of the last few seconds: one-off dips (a hand over the phone) don't count.
        let sorted = samples.map(\.rssi).sorted()
        rssi = sorted[sorted.count / 2]
        if Prefs.d.bool(forKey: "walkAwayDryRun"), Int(now.timeIntervalSince1970) % 5 == 0 { Self.log("heard \(value) dBm, median \(rssi!)") }
    }

    private func evaluate() {
        let now = Date()
        if let h = lastHeard, now.timeIntervalSince(h) > 15 { rssi = nil; samples.removeAll() }
        let quiet = lastHeard.map { now.timeIntervalSince($0) > Self.quietLimit } ?? true
        let near = !quiet && (rssi ?? -127) >= threshold
        if screenLocked { state = "Screen locked"; return }
        if near {
            farSince = nil
            if !armed { armed = true; Self.log("armed") }
            state = "Phone nearby · \(rssi ?? 0) dBm"
            return
        }
        guard armed else {
            state = quiet ? "Phone not heard; locks once it’s been near" : "Phone too far; locks once it’s been near"
            return
        }
        if farSince == nil { farSince = now }
        let left = delay - now.timeIntervalSince(farSince!)
        state = quiet ? "Phone not heard" : "Phone moving away · \(rssi ?? 0) dBm"
        if left <= 0 {
            Self.log(quiet ? "locking: phone not heard" : "locking: \(rssi ?? 0) dBm")
            armed = false; farSince = nil
            if Prefs.d.bool(forKey: "walkAwayDryRun") { Self.log("dry run: would lock now") }   // testing
            else { Self.lockScreen() }
        }
    }

    /// The same lock as the menu's Lock Screen (⌃⌘Q).
    static func lockScreen() {
        typealias Fn = @convention(c) () -> Void
        if let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
           let sym = dlsym(h, "SACLockScreenImmediate") {
            unsafeBitCast(sym, to: Fn.self)()
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["displaysleepnow"]
        try? p.run()
    }

    nonisolated static func log(_ s: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Portoid/walkaway.log")
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }
}

extension WalkAwayLock: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ c: CBCentralManager) {
        MainActor.assumeIsolated {
            switch c.state {
            case .poweredOn:
                c.scanForPeripherals(withServices: [BluetoothRequest.service],
                                     options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            case .unauthorized: state = "Portoid needs Bluetooth access (System Settings › Privacy)"
            case .poweredOff: state = "Bluetooth is off on the Mac"
            default: break
            }
        }
    }

    /// Something advertising Portoid's service: connect and ask it to prove it's this phone.
    nonisolated func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                                    advertisementData: [String: Any], rssi: NSNumber) {
        let v = rssi.intValue
        MainActor.assumeIsolated {
            if phone == p, proven, v < 0, v > -127 { heard(v) }
            else if p.identifier == BluetoothLink.shared.provenID, v < 0, v > -127 { heard(v) }
            // While the link is up it reports the signal; a second connection to the phone stalls.
            // Only an older phone app (no link) needs a connection of walk-away lock's own.
            guard phone == nil, BluetoothLink.shared.phoneHasNoLink else { return }
            if let at = rejected[p.identifier], Date().timeIntervalSince(at) < 300 { return }
            phone = p; proven = false
            c.connect(p)
            // One that vanished mid-connect would otherwise hold the slot for good.
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, self.phone == p, !self.proven else { return }
                Self.log("phone didn't answer in time")
                c.cancelPeripheralConnection(p)
                self.phone = nil
            }
        }
    }

    nonisolated func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        MainActor.assumeIsolated {
            p.delegate = self
            p.discoverServices([BluetoothRequest.service])
        }
    }

    nonisolated func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            if proven { Self.log("phone disconnected") }
            rssiTimer?.invalidate(); rssiTimer = nil
            if phone == p { phone = nil; proven = false }
        }
    }

    nonisolated func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated { if phone == p { phone = nil } }
    }

    private func reject(_ p: CBPeripheral, _ why: String) {
        Self.log("not the phone: \(why)")
        rejected[p.identifier] = Date()
        central?.cancelPeripheralConnection(p)
        if phone == p { phone = nil }
    }
}

extension WalkAwayLock: CBPeripheralDelegate {
    nonisolated func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            guard let svc = p.services?.first(where: { $0.uuid == BluetoothRequest.service }) else { return reject(p, "no service") }
            p.discoverCharacteristics([Self.presenceID], for: svc)
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor svc: CBService, error: Error?) {
        MainActor.assumeIsolated {
            guard let ch = svc.characteristics?.first(where: { $0.uuid == Self.presenceID }) else { return reject(p, "no presence") }
            var b = [UInt8](repeating: 0, count: 16)
            _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
            challenge = Data(b)
            p.writeValue(challenge, for: ch, type: .withResponse)
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            if let error { return reject(p, "challenge: \(error.localizedDescription)") }
            p.readValue(for: ch)
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            guard ch.uuid == Self.presenceID, let secret = Keychain.get("secret") else { return }
            var msg = Data("portoid presence v1".utf8)
            msg.append(challenge)
            let want = Data(HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: secret))).prefix(16)
            guard let got = ch.value, got == want else { return reject(p, "wrong proof") }
            proven = true
            Self.log("phone connected")
            rssiTimer?.invalidate()
            rssiTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                if p.state == .connected { p.readRSSI() }
            }
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didReadRSSI rssi: NSNumber, error: Error?) {
        guard error == nil, rssi.intValue < 0, rssi.intValue > -127 else { return }
        MainActor.assumeIsolated { heard(rssi.intValue) }
    }
}
