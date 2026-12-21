import Foundation
import UserNotifications

/// The phone's battery, read with `dumpsys battery` on the launcher's regular check.
struct BatteryState: Equatable {
    var level: Int
    var charging: Bool      // plugged in and charging (or full on the charger)
    var source: String?     // "wall charger", "USB", "wireless", "dock"
    var amps: Double?       // current into the battery now (from the kernel's power supply)
    var volts: Double?

    /// Power going into the battery, when charging and the phone reports it.
    var chargeWatts: Double? {
        guard charging, let a = amps, let v = volts, a > 0.01 else { return nil }
        return a * v
    }
    var chargeText: String? {
        guard let w = chargeWatts else { return nil }
        return String(format: w < 10 ? "%.1f W" : "%.0f W", w)
    }
    var chargeDetail: String? {
        guard let a = amps, let v = volts, chargeWatts != nil else { return nil }
        return String(format: "%.2f A at %.2f V", a, v) + (source.map { " · \($0)" } ?? "")
    }

    var symbol: String {
        if charging { return "battery.100percent.bolt" }
        switch level {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    static func parse(_ dump: String) -> BatteryState? {
        var level: Int?, status = 0, powered = false, source: String?
        var sysfs: [Double] = []
        for line in dump.split(separator: "\n") {
            // After the dumpsys output: current_now (µA) and voltage_now (µV) from sysfs.
            if line.hasPrefix("pw-sysfs "), let v = Double(line.dropFirst(9).trimmingCharacters(in: .whitespaces)) {
                sysfs.append(v); continue
            }
            let p = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard p.count == 2 else { continue }
            switch p[0] {
            case "level": level = Int(p[1])
            case "status": status = Int(p[1]) ?? 0
            case "AC powered", "USB powered", "Wireless powered", "Dock powered":
                if p[1] == "true" {
                    powered = true
                    source = ["AC powered": "wall charger", "USB powered": "USB",
                              "Wireless powered": "wireless", "Dock powered": "dock"][p[0]]
                }
            default: break
            }
        }
        guard let level else { return nil }
        // BatteryManager status: 2 charging, 5 full.
        var b = BatteryState(level: level, charging: status == 2 || (status == 5 && powered), source: source)
        if sysfs.count == 2 {
            // Pixels report charging current as positive; some phones flip the sign.
            b.amps = abs(sysfs[0]) / 1_000_000
            b.volts = sysfs[1] / 1_000_000
        }
        return b
    }
}

@MainActor
enum BatteryMonitor {
    private static var lastAlert: Int?      // threshold already announced this discharge

    static func read(_ t: Transport) async -> BatteryState? {
        guard let adb = Tools.adb else { return nil }
        let sys = "/sys/class/power_supply/battery"
        let cmd = "dumpsys battery; for f in current_now voltage_now; do v=$(cat \(sys)/$f 2>/dev/null) && echo \"pw-sysfs $v\"; done"
        let r = await run(adb, ["-s", t.serial, "shell", cmd], timeout: 10)
        return r.ok ? BatteryState.parse(r.out) : nil
    }

    /// A Mac notification when the phone drops to 20% and again at 10% (once each per discharge).
    static func check(_ b: BatteryState, phone: String) {
        if b.charging || b.level > 25 { lastAlert = nil; return }
        guard Prefs.d.bool(forKey: Prefs.Key.batteryAlerts) else { return }
        for threshold in [10, 20] where b.level <= threshold {
            if let last = lastAlert, last <= threshold { return }
            lastAlert = threshold
            let c = UNMutableNotificationContent()
            c.title = "\(phone) battery low"
            c.body = "\(b.level)% remaining."
            c.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "battery-low", content: c, trigger: nil))
            return
        }
    }
}
