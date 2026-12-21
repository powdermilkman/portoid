import AppKit
import CoreLocation
import CoreWLAN
import Foundation

/// Sends the Mac's current Wi-Fi network (name, security and password) to the phone, which saves
/// it and joins it whenever it's in range. The password comes from the Mac's System keychain,
/// so macOS asks for an administrator's approval each time; it's passed to the phone over adb's
/// stdin, never on a command line, and isn't kept or logged.
@MainActor
enum ShareWiFi {
    /// Over adb when the phone is connected, otherwise over Bluetooth (needs the phone app's
    /// Bluetooth listener, set up over adb once: Settings → Sync → Hotspot).
    static func share(to t: Transport?) {
        Task {
            guard await LocationAccess.request() else {
                SharedFromPhone.notify("Portoid needs Location Services to read the Wi-Fi name",
                                       "macOS only gives apps the network’s name with location access. Turn on Portoid in System Settings → Privacy & Security → Location Services.")
                return
            }
            guard let (ssid, security) = currentNetwork() else {
                SharedFromPhone.notify("Couldn’t share Wi-Fi", "The Mac isn’t on a Wi-Fi network.")
                return
            }
            guard let kind = phoneSecurity(security) else {
                SharedFromPhone.notify("Couldn’t share “\(ssid)”",
                                       "Its security (\(security)) needs a sign-in the phone has to set up itself.")
                return
            }
            var password = ""
            if kind != "open" {
                guard let p = await keychainPassword(ssid) else {
                    return   // cancelled at macOS's prompt, or not saved: nothing to say
                }
                password = p
            }
            guard let t, let adb = Tools.adb else {
                let r = await BluetoothRequest.sendWiFi(ssid: ssid, security: kind, password: password)
                if r.hasPrefix("ok") {
                    SharedFromPhone.notify("Shared “\(ssid)” over Bluetooth",
                                           "The phone saved it and joins it whenever it’s in range.")
                } else {
                    SharedFromPhone.notify("Couldn’t share “\(ssid)” over Bluetooth",
                                           String(r.drop { $0 != " " }).trimmingCharacters(in: .whitespaces))
                }
                return
            }
            func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            let cmd = "cmd wifi add-network \(q(ssid)) \(kind)" + (kind == "open" ? "" : " \(q(password))")
            let r = await runWithInput(adb, ["-s", t.serial, "shell"], input: cmd + "\nexit\n", timeout: 20)
            if r.ok, !r.combined.lowercased().contains("error"), !r.combined.lowercased().contains("exception") {
                SharedFromPhone.notify("Shared “\(ssid)” with \(t.displayName)",
                                       "The phone saved it and joins it whenever it’s in range.")
            } else {
                SharedFromPhone.notify("Couldn’t share “\(ssid)”", "The phone didn’t accept it.")
            }
        }
    }

    /// The Wi-Fi network the Mac is on, and its security (CoreWLAN: needs location access).
    private static func currentNetwork() -> (String, String)? {
        guard let i = CWWiFiClient.shared().interface(), let ssid = i.ssid(), !ssid.isEmpty else { return nil }
        let security: String
        switch i.security() {
        case .none: security = "OPEN"
        case .OWE, .oweTransition: security = "OWE"
        case .wpa3Personal: security = "WPA3_SAE"
        case .wpa3Transition, .wpa2Personal, .wpaPersonalMixed, .wpaPersonal, .personal: security = "WPA2_PSK"
        case .unknown: security = "WPA2_PSK"
        default: security = "ENTERPRISE"   // WEP, dynamic WEP, 802.1X: not something the phone can save from a password
        }
        return (ssid, security)
    }

    /// The phone's name for it (`cmd wifi add-network … open|owe|wpa2|wpa3`), or nil if it needs
    /// a sign-in (enterprise networks).
    private static func phoneSecurity(_ mac: String) -> String? {
        let s = mac.uppercased()
        if s.contains("ENTERPRISE") || s.contains("8021X") || s.contains("EAP") { return nil }
        if s.isEmpty || s.contains("NONE") || s.contains("OPEN") { return s.contains("OWE") ? "owe" : "open" }
        if s.contains("WPA3") && !s.contains("WPA2") { return "wpa3" }
        return "wpa2"
    }

    /// From the System keychain: macOS asks for an administrator's name and password first.
    private static func keychainPassword(_ ssid: String) async -> String? {
        let r = await run("/usr/bin/security",
                          ["find-generic-password", "-D", "AirPort network password", "-a", ssid, "-w",
                           "/Library/Keychains/System.keychain"], timeout: 120)
        guard r.ok else { return nil }
        let p = r.out.trimmingCharacters(in: .newlines)
        return p.isEmpty ? nil : p
    }
}


/// Location access, asked for the first time it's needed (which also lists Portoid under
/// Location Services). macOS needs it before an app may read the Wi-Fi network's name.
@MainActor
final class LocationAccess: NSObject, CLLocationManagerDelegate {
    private static let shared = LocationAccess()
    private let manager = CLLocationManager()
    private var waiting: [CheckedContinuation<Bool, Never>] = []

    private override init() {
        super.init()
        manager.delegate = self
    }

    static func request() async -> Bool {
        let m = shared.manager
        switch m.authorizationStatus {
        case .authorizedAlways, .authorized: return true
        case .denied, .restricted: return false
        default: break
        }
        return await withCheckedContinuation { c in
            shared.waiting.append(c)
            NSApp.activate()   // so macOS's question comes to the front
            m.requestWhenInUseAuthorization()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        let s = m.authorizationStatus
        guard s != .notDetermined else { return }
        let ok = s == .authorizedAlways || s == .authorized
        Task { @MainActor in
            let w = self.waiting; self.waiting = []
            for c in w { c.resume(returning: ok) }
        }
    }
}
