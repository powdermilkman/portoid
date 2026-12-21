import AppKit
import Foundation

/// Live phone load for the menu: CPU, memory, storage and power draw, plus how much CPU
/// Portoid's own phone-side processes use. Read only while the menu is open.
struct PhoneStats: Equatable {
    var cpu: Double            // 0…1, all cores
    var portoidCPU: Double     // 0…1, Portoid's processes on the phone
    var ramUsed: Double        // bytes
    var ramTotal: Double
    var diskUsed: Double
    var diskTotal: Double
    var drawWatts: Double?     // power taken from the battery (nil while charging)

    static func bytes(_ b: Double) -> String {
        let gb = b / 1_073_741_824
        return gb >= 100 ? String(format: "%.0f GB", gb) : String(format: "%.1f GB", gb)
    }

    /// Two samples of /proc a second apart; Portoid's processes are the scrcpy servers,
    /// the phone helper and the companion app.
    static let script = #"""
    pids(){ pgrep -f 'com[.]genymobile[.]scrcpy[.]Server|me[.]tinius[.]phonewindows' </dev/null; }
    ticks(){ t=0; for p in $P; do s=$(cat /proc/$p/stat 2>/dev/null </dev/null) || continue; s=${s##*) }; set -- $s; t=$((t+${12}+${13})); done; echo $t; }
    P=$(pids)
    echo "c1 $(head -1 /proc/stat)"; echo "p1 $(ticks)"
    sleep 1
    echo "c2 $(head -1 /proc/stat)"; echo "p2 $(ticks)"
    grep -E "^(MemTotal|MemAvailable):" /proc/meminfo
    echo "df $(df -k /data | tail -1)"
    echo "bat $(cat /sys/class/power_supply/battery/current_now) $(cat /sys/class/power_supply/battery/voltage_now) $(cat /sys/class/power_supply/battery/status)"
    """#

    static func parse(_ out: String) -> PhoneStats? {
        var c1: [Double] = [], c2: [Double] = [], p1 = 0.0, p2 = 0.0
        var memTotal = 0.0, memAvail = 0.0, diskTotal = 0.0, diskUsed = 0.0, draw: Double?
        for line in out.split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let k = f.first else { continue }
            switch k {
            case "c1": c1 = f.dropFirst(2).compactMap(Double.init)
            case "c2": c2 = f.dropFirst(2).compactMap(Double.init)
            case "p1": p1 = Double(f.last ?? "") ?? 0
            case "p2": p2 = Double(f.last ?? "") ?? 0
            case "MemTotal:": memTotal = (Double(f[safe: 1] ?? "") ?? 0) * 1024
            case "MemAvailable:": memAvail = (Double(f[safe: 1] ?? "") ?? 0) * 1024
            case "df":
                if f.count >= 4 { diskTotal = (Double(f[2]) ?? 0) * 1024; diskUsed = (Double(f[3]) ?? 0) * 1024 }
            case "bat":
                if f.count >= 4, let a = Double(f[1]), let v = Double(f[2]), f[3] != "Charging", f[3] != "Full" {
                    draw = abs(a) / 1_000_000 * v / 1_000_000
                }
            default: break
            }
        }
        guard c1.count >= 4, c2.count == c1.count, memTotal > 0 else { return nil }
        // user nice system idle iowait irq softirq steal…
        let total = zip(c2, c1).map { $0 - $1 }.reduce(0, +)
        let idle = (c2[3] - c1[3]) + (c2.count > 4 ? c2[4] - c1[4] : 0)
        guard total > 0 else { return nil }
        let busy = max(0, min(1, (total - idle) / total))
        let mine = max(0, min(busy, (p2 - p1) / total))
        return PhoneStats(cpu: busy, portoidCPU: mine, ramUsed: memTotal - memAvail, ramTotal: memTotal,
                          diskUsed: diskUsed, diskTotal: diskTotal, drawWatts: draw)
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

@MainActor
final class PhoneStatsMonitor: ObservableObject {
    static let shared = PhoneStatsMonitor()
    @Published private(set) var stats: PhoneStats?
    private var task: Task<Void, Never>?

    /// Called when the menu opens; stops by itself when it closes.
    func start(_ t: Transport) {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let adb = Tools.adb else { return }
                let r = await run(adb, ["-s", t.serial, "shell", PhoneStats.script], timeout: 8)
                if Task.isCancelled { return }
                if r.ok, let s = PhoneStats.parse(r.out) { self?.stats = s }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func stop() { task?.cancel(); task = nil }

    /// One reading (on connect), so the menu's stats line is filled before it's first opened.
    func sampleOnce(_ t: Transport) async {
        guard task == nil, let adb = Tools.adb else { return }
        let r = await run(adb, ["-s", t.serial, "shell", PhoneStats.script], timeout: 8)
        if r.ok, let s = PhoneStats.parse(r.out) { stats = s }
    }
}
