import AppKit
import Foundation

enum Prefs {
    enum Key {
        static let preferredDevice = "preferredDevice"
        static let unlockOnRequest = "unlockOnRequest"
        static let lastAddress = "lastAddress"
        static let pinned = "pinned"
        static let launches = "launches"
        static let showFrequent = "showFrequent"
        static let showSystem = "showSystemApps"
        static let displaySize = "displaySize"
        static let flexDisplay = "flexDisplay"
        static let hideDecorations = "hideDecorations"
        static let imeLocal = "imeLocal"
        static let keepOnClose = "keepAppOnClose"
        static let audio = "audioMode"
        static let bitrate = "bitrate"
        static let codec = "codec"
        static let smoothMotion = "smoothMotion"
        static let batteryInMenuBar = "batteryInMenuBar"
        static let underTitlebar = "underTitlebar"
        static let barAboveApps = "titleBarAboveApps"   // packages that keep the bar above the app
        static let batteryAlerts = "batteryAlerts"
        static let turnScreenOff = "turnScreenOff"
        static let extraArgs = "extraArgs"
        static let hotkey = "hotkeyEnabled"
        static let quality = "quality"
        static let forwardNotifications = "forwardNotifications"
        static let includeSilent = "includeSilentNotifications"
        static let engine = "windowEngine"
        static let shareClipboard = "shareClipboard"
        static let showRecent = "showRecentFiles"
        static let finderSidebar = "finderSidebar"
        static let quickReply = "quickReply"
        static let callsOnMac = "callsOnMac"
        static let callAudioOnMac = "callAudioOnMac"
        static let copyCodes = "copyCodes"
        static let phoneMediaKeys = "phoneMediaKeys"
        static let hotspotBluetooth = "hotspotBluetooth"
        static let spotlightApps = "spotlightApps"
    }

    static let d = UserDefaults.standard

    static func registerDefaults() {
        d.register(defaults: [
            Key.lastAddress: "",
            Key.displaySize: "1080x1920",
            Key.flexDisplay: false,
            Key.hideDecorations: true,
            Key.imeLocal: true,
            Key.keepOnClose: false,
            Key.audio: AudioMode.off.rawValue,
            Key.bitrate: "8M",
            Key.codec: "h264",
            Key.smoothMotion: true,
            Key.batteryInMenuBar: true,
            Key.underTitlebar: true,
            Key.batteryAlerts: true,
            Key.turnScreenOff: false,
            Key.extraArgs: "",
            Key.hotkey: true,
            Key.showSystem: false,
            Key.quality: Quality.balanced.rawValue,
            Key.forwardNotifications: true,
            Key.unlockOnRequest: true,
            Key.includeSilent: false,
            Key.engine: "native",
            Key.shareClipboard: true,
            Key.showRecent: true,
            Key.finderSidebar: true,
            Key.quickReply: true,
            Key.callsOnMac: true,
            Key.callAudioOnMac: true,
            Key.copyCodes: false,
            Key.phoneMediaKeys: true,
            Key.hotspotBluetooth: true,
            Key.spotlightApps: true,
        ])
    }

    static var preferredDevice: String {
        get { d.string(forKey: Key.preferredDevice) ?? "" }
        set { d.set(newValue, forKey: Key.preferredDevice) }
    }
    /// The phone's name as last seen over adb (shown while only Bluetooth reaches it).
    static var lastPhoneName: String? {
        get { d.string(forKey: "lastPhoneName") }
        set { if d.string(forKey: "lastPhoneName") != newValue { d.set(newValue, forKey: "lastPhoneName") } }
    }
    static var lastAddress: String {
        get { d.string(forKey: Key.lastAddress) ?? "" }
        set { d.set(newValue, forKey: Key.lastAddress) }
    }
}

/// Window presets: fewer pixels so the phone renders and encodes less. Each preset's dpi
/// gives the same layout (about 720 dp wide, a bit roomier than the phone's own screen);
/// the Density setting overrides it. Custom uses the size and bit rate fields.
enum Quality: String, CaseIterable {
    case low, balanced, high, custom
    var label: String {
        switch self {
        case .low: "Light on the phone (540×960)"
        case .balanced: "Balanced (720×1280)"
        case .high: "Sharp (1080×1920)"
        case .custom: "Custom"
        }
    }
    var preset: (size: String, dpi: String, bitrate: String)? {
        switch self {
        case .low: ("540x960", "120", "2M")
        case .balanced: ("720x1280", "160", "4M")
        case .high: ("1080x1920", "240", "8M")
        case .custom: nil
        }
    }
}

enum AudioMode: String, CaseIterable {
    case off, firstWindow, all
    var label: String {
        switch self {
        case .off: "Off"
        case .firstWindow: "First open window only"
        case .all: "Every window"
        }
    }
}

struct AndroidApp: Codable, Identifiable, Hashable {
    let name: String
    let package: String
    let system: Bool

    /// "com.example.app": letters, digits and underscores in dot-separated parts.
    static func isPackageName(_ s: String) -> Bool {
        s.count <= 255 && s.range(of: #"^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$"#, options: .regularExpression) != nil
    }
    var id: String { package }
}

@MainActor
final class AppCatalog: ObservableObject {
    @Published private(set) var apps: [AndroidApp] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published var pinned: [String] = UserDefaults.standard.stringArray(forKey: Prefs.Key.pinned) ?? [] {
        didSet { UserDefaults.standard.set(pinned, forKey: Prefs.Key.pinned) }
    }
    private var loadedKey: String?

    // MARK: Frequent apps

    /// When each app was opened from the launcher (newest last, capped), and this week's
    /// foreground minutes on the phone itself, which seeds the list before there's history.
    private var launches: [String: [Double]] =
        (UserDefaults.standard.dictionary(forKey: Prefs.Key.launches) as? [String: [Double]]) ?? [:]
    @Published private(set) var phoneMinutes: [String: Double] = [:]
    private var usageFetched: Date?

    func recordLaunch(_ app: AndroidApp) {
        var times = launches[app.package] ?? []
        times.append(Date().timeIntervalSince1970)
        launches[app.package] = Array(times.suffix(30))
        UserDefaults.standard.set(launches, forKey: Prefs.Key.launches)
        objectWillChange.send()
    }

    /// When the app was last opened from Portoid (launcher, Spotlight, a link).
    func lastLaunch(_ package: String) -> Date? {
        launches[package]?.last.map { Date(timeIntervalSince1970: $0) }
    }

    /// Each launch counts like 10 minutes on the phone, halving in weight every week.
    func score(_ package: String) -> Double {
        let now = Date().timeIntervalSince1970
        let opened = (launches[package] ?? []).reduce(0) { $0 + pow(0.5, (now - $1) / (7 * 86400)) }
        return opened * 10 + (phoneMinutes[package] ?? 0)
    }

    func frequent(among apps: [AndroidApp], limit: Int = 6) -> [AndroidApp] {
        apps.filter { !isPinned($0) && !homeApps.contains($0.package) && score($0.package) >= 1 }
            .sorted { score($0.package) > score($1.package) }
            .prefix(limit).map { $0 }
    }

    /// This week's usage from the phone, at most every 15 minutes.
    func refreshUsage(_ t: Transport) async {
        if let d = usageFetched, Date().timeIntervalSince(d) < 900 { return }
        guard let adb = Tools.adb else { return }
        usageFetched = Date()
        let r = await run(adb, ["-s", t.serial, "shell",
            "dumpsys usagestats | sed -n '/In-memory weekly stats/,/In-memory monthly stats/p' | grep -o 'package=[^ ]* totalTimeUsed=\"[0-9:]*\"' | sort -u"],
            timeout: 20)
        var minutes: [String: Double] = [:]
        for line in r.out.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count == 2 else { continue }
            let pkg = String(parts[0].dropFirst("package=".count))
            let fields = parts[1].split(separator: "\"").dropFirst().first?.split(separator: ":").compactMap { Double($0) } ?? []
            // "MM:SS" or "H:MM:SS"
            let secs = fields.reduce(0) { $0 * 60 + $1 }
            minutes[pkg] = max(minutes[pkg] ?? 0, secs / 60)
        }
        if !minutes.isEmpty { phoneMinutes = minutes }
        // Home-screen apps (launchers) aren't worth suggesting: they're the phone's own screen.
        let home = await run(adb, ["-s", t.serial, "shell",
            "cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.HOME"], timeout: 15)
        homeApps = Set(home.out.split(separator: "\n").compactMap { line in
            line.contains("/") ? String(line.split(separator: "/")[0]).trimmingCharacters(in: .whitespaces) : nil
        })
    }
    @Published var homeApps: Set<String> = []

    func isPinned(_ app: AndroidApp) -> Bool { pinned.contains(app.package) }

    /// Apps that draw their own controls under the title bar can keep it above them instead.
    @Published var barAbove: [String] = UserDefaults.standard.stringArray(forKey: Prefs.Key.barAboveApps) ?? [] {
        didSet { UserDefaults.standard.set(barAbove, forKey: Prefs.Key.barAboveApps) }
    }
    func toggleBarAbove(_ app: AndroidApp) {
        if let i = barAbove.firstIndex(of: app.package) { barAbove.remove(at: i) } else { barAbove.append(app.package) }
    }
    func togglePin(_ app: AndroidApp) {
        if let i = pinned.firstIndex(of: app.package) { pinned.remove(at: i) } else { pinned.append(app.package) }
    }

    /// The list saved from last time, for windows without adb.
    func showCached(for t: Transport) {
        guard loadedKey != t.deviceKey || apps.isEmpty,
              let data = UserDefaults.standard.data(forKey: cacheKey(t)),
              let cached = try? JSONDecoder().decode([AndroidApp].self, from: data) else { return }
        loadedKey = t.deviceKey
        apps = cached
        IconStore.shared.use(t)
    }

    /// Show the cached list for this phone, and fetch a fresh one if none is cached.
    func ensureLoaded(for t: Transport) async {
        if loadedKey != t.deviceKey {
            loadedKey = t.deviceKey
            if let data = UserDefaults.standard.data(forKey: cacheKey(t)),
               let cached = try? JSONDecoder().decode([AndroidApp].self, from: data) {
                apps = cached
            } else {
                apps = []
            }
        }
        if apps.isEmpty { await refresh(t) }
    }

    func refresh(_ t: Transport) async {
        guard let scrcpy = Tools.scrcpy else {
            error = "scrcpy not found. Install it with: brew install scrcpy"
            return
        }
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let r = await run(scrcpy, ["-s", t.serial, "--list-apps"], timeout: 60)
        let parsed = Self.parse(r.combined)
        if parsed.isEmpty {
            error = "Couldn’t list apps: " + Self.lastError(r.combined)
            return
        }
        error = nil
        apps = parsed
        loadedKey = t.deviceKey
        if let data = try? JSONEncoder().encode(parsed) {
            UserDefaults.standard.set(data, forKey: cacheKey(t))
        }
    }

    private func cacheKey(_ t: Transport) -> String { "apps." + t.deviceKey }

    /// Lines look like ` * Settings      com.android.settings` (`*` system, `-` user).
    static func parse(_ text: String) -> [AndroidApp] {
        var seen = Set<String>()
        var result: [AndroidApp] = []
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("* ") || line.hasPrefix("- ") else { continue }
            let system = line.hasPrefix("*")
            let rest = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
            guard let space = rest.lastIndex(where: { $0 == " " || $0 == "\t" }) else { continue }
            let pkg = String(rest[rest.index(after: space)...])
            let name = rest[..<space].trimmingCharacters(in: .whitespaces)
            guard pkg.contains("."), !seen.contains(pkg) else { continue }
            seen.insert(pkg)
            result.append(AndroidApp(name: name.isEmpty ? pkg : name, package: pkg, system: system))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func lastError(_ text: String) -> String {
        let lines = text.split(separator: "\n").map(String.init)
        return lines.last(where: { $0.contains("ERROR") || $0.contains("error") })
            ?? lines.last ?? "no output"
    }
}

/// Windows that aren't one app: the phone's whole screen, and its camera. Each has a stable id
/// in place of a package name, so sessions, window frames and Dock wrappers track them like apps.
enum SpecialWindow: String, CaseIterable {
    case phoneScreen = "portoid.phone-screen"
    case camera = "portoid.camera"

    var name: String {
        switch self {
        case .phoneScreen: "Phone screen"
        case .camera: "Phone camera"
        }
    }
    var symbol: String {
        switch self {
        case .phoneScreen: "iphone"
        case .camera: "camera"
        }
    }
    var app: AndroidApp { AndroidApp(name: name, package: rawValue, system: false) }

    init?(package: String) { self.init(rawValue: package) }

    /// The symbol drawn white on a dark rounded square, for the Dock and the launcher.
    @MainActor var icon: NSImage {
        let size = NSSize(width: 256, height: 256)
        return NSImage(size: size, flipped: false) { r in
            NSColor(srgbRed: 0.16, green: 0.17, blue: 0.2, alpha: 1).setFill()
            NSBezierPath(roundedRect: r.insetBy(dx: 8, dy: 8), xRadius: 56, yRadius: 56).fill()
            let config = NSImage.SymbolConfiguration(pointSize: 120, weight: .regular)
                .applying(.init(paletteColors: [.white]))
            if let sym = NSImage(systemSymbolName: self.symbol, accessibilityDescription: self.name)?
                .withSymbolConfiguration(config) {
                let s = sym.size
                sym.draw(in: NSRect(x: (r.width - s.width) / 2, y: (r.height - s.height) / 2, width: s.width, height: s.height))
            }
            return true
        }
    }
}

/// One scrcpy process showing one app on its own virtual display.
final class Session: Identifiable, ObservableObject {
    let id = UUID()
    let app: AndroidApp
    let serial: String
    let process: Process
    let started = Date()
    let audio: Bool
    var log = ""
    var input: FileHandle?  // the window's stdin: where to reach the phone without adb
    var displayId: Int?     // the phone's virtual display for this window (Swift viewer)

    init(app: AndroidApp, serial: String, process: Process, audio: Bool) {
        self.app = app
        self.serial = serial
        self.process = process
        self.audio = audio
    }
}

@MainActor
final class SessionManager: ObservableObject {
    @Published private(set) var sessions: [Session] = []
    private var opening: Set<String> = []
    @Published var error: String?

    func session(for app: AndroidApp) -> Session? {
        sessions.first { $0.app.package == app.package }
    }

    /// Opens the app, unlocking first (Touch ID + saved PIN) only when apps can't run
    /// yet: after a reboot, before the first unlock. A normal lock screen doesn't stop
    /// apps on virtual displays, so the phone is left locked with its screen off.
    func openUnlocking(_ app: AndroidApp, on t: Transport, device: DeviceManager,
                       forceAudio: Bool = false, restart: Bool = false) async {
        if t.isTunnel { open(app, on: t, forceAudio: forceAudio, restart: restart); return }
        // Mirroring the phone's own screen needs it on and past the lock screen, or the window is black.
        if SpecialWindow(package: app.package) == .phoneScreen, session(for: app) == nil || restart {
            if await PhoneUnlocker.isLocked(t) {
                switch await PhoneUnlocker.unlock(t) {
                case .unlocked: device.locked = false
                case .noPIN: error = "The phone is locked. Unlock it, or save its PIN in Settings so Portoid can."
                case .cancelled: return
                case .stillLocked: error = "Couldn’t unlock the phone. Check the PIN saved in Settings."
                }
            } else {
                await PhoneUnlocker.wake(t)
            }
            open(app, on: t, forceAudio: forceAudio, restart: restart)
            return
        }
        await PhoneDensity.refresh(t.serial)
        if session(for: app) == nil || restart, await PhoneUnlocker.appsNeedUnlock(t) {
            switch await PhoneUnlocker.unlock(t) {
            case .unlocked: device.locked = false
            case .noPIN: error = "The phone needs its first unlock since restarting. Unlock it, or save its PIN in Settings."
            case .cancelled: return
            case .stillLocked: error = "Couldn’t unlock the phone. Check the PIN saved in Settings."
            }
        }
        open(app, on: t, forceAudio: forceAudio, restart: restart)
    }

    /// Opens the phone's messaging app (whichever holds the SMS role) in a window, at a
    /// conversation with `number`. The compose intent is sent to that window's own display, so
    /// the phone's screen isn't touched. Nothing is sent: it only opens the conversation.
    /// The phone's messaging app (the SMS role holder, e.g. Google Messages) in a window.
    func openMessagingApp(on t: Transport, device: DeviceManager) async {
        guard let adb = Tools.adb else { return }
        let role = await run(adb, ["-s", t.serial, "shell", "cmd role get-role-holders android.app.role.SMS"], timeout: 10)
        let pkg = role.out.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard !pkg.isEmpty, let (app, _) = resolveApp?(pkg) else {
            error = "No messaging app is set on the phone."
            return
        }
        if let s = session(for: app) { focus(s) } else { await openUnlocking(app, on: t, device: device) }
    }

    func message(_ number: String, on t: Transport, device: DeviceManager) async {
        guard let adb = Tools.adb else { return }
        let digits = Contacts.dialable(number)
        guard !digits.isEmpty else { return }
        let role = await run(adb, ["-s", t.serial, "shell", "cmd role get-role-holders android.app.role.SMS"], timeout: 10)
        let pkg = role.out.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard !pkg.isEmpty, let (app, _) = resolveApp?(pkg) else {
            error = "No messaging app is set on the phone."
            return
        }
        if let s = session(for: app) { focus(s) } else { await openUnlocking(app, on: t, device: device) }
        // Wait for the window's display (a new window takes a second or two).
        var display: Int?
        for _ in 0..<60 {
            if let d = session(for: app)?.displayId { display = d; break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard let display else { error = "Couldn’t open \(app.name)."; return }
        let uri = "smsto:" + digits.replacingOccurrences(of: "#", with: "%23")
        let r = await run(adb, ["-s", t.serial, "shell",
                                "am start --display \(display) -a android.intent.action.SENDTO -d '\(uri)'"], timeout: 15)
        if r.combined.contains("Error") { error = "Couldn’t open the conversation: \(r.combined)" }
    }

    /// One of an app's launcher shortcuts, in the app's window (opened first if needed).
    func openShortcut(_ item: AppShortcuts.Item, of app: AndroidApp, on t: Transport, device: DeviceManager) async {
        if let s = session(for: app) { focus(s) } else { await openUnlocking(app, on: t, device: device) }
        var display: Int?
        for _ in 0..<60 {
            if let d = session(for: app)?.displayId { display = d; break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard let display else { error = "Couldn’t open \(app.name)."; return }
        if let e = await AppShortcuts.shared.start(item, package: app.package, display: display, on: t) {
            error = "Couldn’t open “\(item.label)”: \(e)"
        }
    }

    /// The phone's whole screen or its camera in a window (one of each; focused if already open).
    /// The phone screen wakes and unlocks the phone first (see openUnlocking).
    func open(_ special: SpecialWindow, on t: Transport, device: DeviceManager) async {
        await openUnlocking(special.app, on: t, device: device)
    }

    /// Looks up an app by package and the phone's current connection (set by the app delegate).
    var resolveApp: ((String) -> (AndroidApp, Transport)?)?

    /// A window's app opened another app in its own task (a link opening the browser): give that
    /// app a window. Its task moves over, so it keeps the page it opened.
    private func handoff(task: Int, package: String, from s: Session) {
        if let other = sessions.first(where: { $0.app.package == package && $0.id != s.id }) {
            if s.serial != WindowTunnel.serial, let d = other.displayId, let adb = Tools.adb {
                Task { _ = await run(adb, ["-s", other.serial, "shell", "am", "display", "move-stack", "\(task)", "\(d)"], timeout: 10) }
            }
            focus(other)
            return
        }
        guard let (app, t) = resolveApp?(package) else { return }
        open(app, on: t, moveTask: task)
    }

    func open(_ app: AndroidApp, on t: Transport, forceAudio: Bool = false, restart: Bool = false, moveTask: Int? = nil,
              tunnel: String? = nil) {
        if !restart, let s = session(for: app) { focus(s); return }
        if t.isTunnel, tunnel == nil {
            guard opening.insert(app.package).inserted else { return }
            Task {
                defer { opening.remove(app.package) }
                guard let line = await WindowTunnel.shared.request() else {
                    error = "Couldn’t reach the phone to open \(app.name)."
                    return
                }
                open(app, on: t, forceAudio: forceAudio, restart: restart, moveTask: moveTask, tunnel: line)
            }
            return
        }
        if restart, let s = session(for: app) { close(s) }
        guard let scrcpy = Tools.scrcpy else {
            error = "scrcpy not found. Install it with: brew install scrcpy"
            return
        }
        let mode = AudioMode(rawValue: Prefs.d.string(forKey: Prefs.Key.audio) ?? "") ?? .off
        let special = SpecialWindow(package: app.package)
        // The whole-phone and camera windows are silent.
        let audio = special == nil
            && (forceAudio || mode == .all || (mode == .firstWindow && !sessions.contains(where: \.audio)))

        let p = Process()
        // The Swift viewer, unless scrcpy is chosen in Settings.
        let native = (t.isTunnel || Prefs.d.string(forKey: Prefs.Key.engine) != "scrcpy")
            && Bundle.main.url(forResource: "scrcpy-server", withExtension: nil) != nil
        // Run from the app's own wrapper bundle (its icon and name in the Dock and ⌘-Tab).
        if native, let exe = AppWrappers.executable(for: app, deviceKey: t.deviceKey, engine: .native) {
            p.executableURL = exe
            p.arguments = Self.viewerArguments(app: app, serial: t.serial, restart: restart) + (audio ? ["--audio"] : [])
                + (moveTask.map { ["--move-task", "\($0)"] } ?? []) + [tunnel != nil ? "--tunnel" : "--can-tunnel"]
        } else {
            p.executableURL = AppWrappers.executable(for: app, deviceKey: t.deviceKey, engine: .scrcpy)
                ?? URL(fileURLWithPath: scrcpy)
            p.arguments = Self.arguments(app: app, serial: t.serial, audio: audio, restart: restart)
        }
        var env = Tools.environment
        // scrcpy takes its window/Dock icon from this folder (scrcpy.png, disconnected.png).
        if let dir = IconStore.shared.scrcpyIconDir(for: app.package) { env["SCRCPY_ICON_DIR"] = dir.path }
        // The wrapper holds a copy of the binary; point it at Homebrew's server explicitly.
        for server in ["/opt/homebrew/share/scrcpy/scrcpy-server", "/usr/local/share/scrcpy/scrcpy-server"]
        where FileManager.default.fileExists(atPath: server) {
            env["SCRCPY_SERVER_PATH"] = server
            break
        }
        p.environment = env
        // The window asks for a way to the phone without adb by logging "[tunnel] wanted"; the
        // answer goes to its stdin (it holds a key, so not on the command line or in the log).
        let input = Pipe()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        p.standardInput = input
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe

        let s = Session(app: app, serial: t.serial, process: p, audio: audio)
        s.input = input.fileHandleForWriting
        if let tunnel { try? s.input?.write(contentsOf: Data((tunnel + "\n").utf8)) }
        // Also kept on disk: ~/Library/Logs/Portoid/<package>.log (latest run).
        let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Portoid")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent(app.package.replacingOccurrences(of: "/", with: "_") + ".log")
        let header = "=== \(Date()) \(p.executableURL?.lastPathComponent ?? "") \((p.arguments ?? []).joined(separator: " "))\n"
        try? header.write(to: logURL, atomically: true, encoding: .utf8)
        let logFile = try? FileHandle(forWritingTo: logURL)
        logFile?.seekToEndOfFile()
        pipe.fileHandleForReading.readabilityHandler = { [weak s] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; try? logFile?.close(); return }
            logFile?.write(data)
            let text = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async { [weak self] in
                guard let s else { return }
                s.log = String((s.log + text).suffix(8000))
                for line in text.split(separator: "\n") {
                    if s.displayId == nil, let r = line.range(of: #"New display: \S+ \(id=(\d+)\)"#, options: .regularExpression) {
                        s.displayId = Int(line[r].split(separator: "=").last?.filter(\.isNumber) ?? "")
                    }
                    if line.hasSuffix("[tunnel] wanted") {
                        Task { @MainActor in
                            let answer = await WindowTunnel.shared.request() ?? "none"
                            try? s.input?.write(contentsOf: Data((answer + "\n").utf8))
                        }
                    }
                    if let r = line.range(of: "[handoff] ") {
                        let parts = line[r.upperBound...].split(separator: " ")
                        if parts.count == 2, let task = Int(parts[0]) {
                            self?.handoff(task: task, package: String(parts[1]), from: s)
                        }
                    }
                }
            }
        }
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            DispatchQueue.main.async {
                guard let self else { return }
                self.sessions.removeAll { $0.id == s.id }
                // Ended on its own soon after starting: show why.
                if status != 0 && proc.terminationReason == .exit && Date().timeIntervalSince(s.started) < 15 {
                    self.error = "\(s.app.name): " + AppCatalog.lastError(s.log)
                }
            }
        }
        do {
            try p.run()
            error = nil
            sessions.append(s)
            bringForwardWhenShown(s)
        } catch {
            self.error = "Couldn’t start scrcpy: \(error.localizedDescription)"
        }
    }

    /// Arguments for PortoidViewer (the Swift client).
    static func viewerArguments(app: AndroidApp, serial: String, restart: Bool) -> [String] {
        if let special = SpecialWindow(package: app.package) { return viewerArguments(special, serial: serial) }
        let d = Prefs.d
        let preset = (Quality(rawValue: d.string(forKey: Prefs.Key.quality) ?? "") ?? .balanced).preset
        let size = preset?.size ?? (d.string(forKey: Prefs.Key.displaySize) ?? "").trimmingCharacters(in: .whitespaces)
        // Always the phone's own density: see PhoneDensity. The preset's only matters if adb can't say.
        let dpi = PhoneDensity.value(serial).map(String.init) ?? preset?.dpi ?? "160"
        let bitrateText = preset?.bitrate ?? (d.string(forKey: Prefs.Key.bitrate) ?? "8M")
        let server = Bundle.main.url(forResource: "scrcpy-server", withExtension: nil)!
        let version = (try? String(contentsOf: server.appendingPathExtension("version"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "5.1"

        var args = [
            "--serial", serial, "--package", app.package, "--name", app.name,
            "--display", (size.isEmpty ? "720x1280" : size) + "/" + dpi,
            "--bitrate", String(Self.bitRate(bitrateText)),
            "--codec", d.string(forKey: Prefs.Key.codec) == "h265" ? "h265" : "h264",
            "--server", server.path, "--server-version", version,
        ]
        if let adb = Tools.adb { args += ["--adb", adb] }
        if d.bool(forKey: Prefs.Key.flexDisplay) { args.append("--flex") }
        if d.bool(forKey: Prefs.Key.underTitlebar),
           !(d.stringArray(forKey: Prefs.Key.barAboveApps) ?? []).contains(app.package) {
            args.append("--under-titlebar")
        }
        args += ["--max-hold", d.bool(forKey: Prefs.Key.smoothMotion) ? "50" : "0"]
        if d.bool(forKey: Prefs.Key.imeLocal) { args.append("--ime-local") }
        if d.bool(forKey: Prefs.Key.keepOnClose) { args.append("--keep") }
        if !d.bool(forKey: Prefs.Key.hideDecorations) { args.append("--decorations") }
        if restart { args.append("--restart") }
        return args
    }

    /// The whole phone screen (display 0, with input) or a camera (view only). Video only;
    /// the picture's longest side follows the quality preset (the camera's is capped at 1920).
    static func viewerArguments(_ special: SpecialWindow, serial: String) -> [String] {
        let d = Prefs.d
        let quality = Quality(rawValue: d.string(forKey: Prefs.Key.quality) ?? "") ?? .balanced
        let bitrateText = quality.preset?.bitrate ?? (d.string(forKey: Prefs.Key.bitrate) ?? "8M")
        let server = Bundle.main.url(forResource: "scrcpy-server", withExtension: nil)!
        let version = (try? String(contentsOf: server.appendingPathExtension("version"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "5.1"
        var args = ["--serial", serial, "--package", special.rawValue, "--name", special.name]
        switch special {
        case .phoneScreen:
            args += ["--mirror-main", "--max-size", String(maxSize(quality))]
        case .camera:
            args += ["--camera", "back", "--max-size", "1920"]
        }
        args += [
            "--bitrate", String(Self.bitRate(bitrateText)),
            "--codec", d.string(forKey: Prefs.Key.codec) == "h265" ? "h265" : "h264",
            "--server", server.path, "--server-version", version,
        ]
        if let adb = Tools.adb { args += ["--adb", adb] }
        args += ["--max-hold", d.bool(forKey: Prefs.Key.smoothMotion) ? "50" : "0"]
        return args
    }

    /// Longest side of the mirrored screen for a quality preset (Custom: the phone's own size).
    static func maxSize(_ q: Quality) -> Int {
        guard let size = q.preset?.size else { return 0 }
        return size.split(separator: "x").compactMap { Int($0) }.max() ?? 0
    }

    /// "4M" → 4000000.
    static func bitRate(_ s: String) -> Int {
        let t = s.trimmingCharacters(in: .whitespaces).uppercased()
        let mult = t.hasSuffix("M") ? 1_000_000 : t.hasSuffix("K") ? 1_000 : 1
        let num = Double(t.trimmingCharacters(in: CharacterSet(charactersIn: "MK"))) ?? 8
        return Int(num * Double(mult))
    }

    static func arguments(app: AndroidApp, serial: String, audio: Bool, restart: Bool) -> [String] {
        let d = Prefs.d
        if let special = SpecialWindow(package: app.package) {
            // Plain scrcpy: the main screen as is (no --turn-screen-off), or the back camera.
            var args = ["-s", serial, "--window-title=" + special.name, "--no-audio"]
            switch special {
            case .phoneScreen:
                args.append("--no-power-on")
                let m = maxSize(Quality(rawValue: d.string(forKey: Prefs.Key.quality) ?? "") ?? .balanced)
                if m > 0 { args.append("--max-size=\(m)") }
            case .camera:
                args += ["--no-control", "--video-source=camera", "--camera-facing=back",
                         "--camera-ar=sensor", "--camera-fps=30", "--max-size=1920"]
            }
            return args
        }
        let preset = (Quality(rawValue: d.string(forKey: Prefs.Key.quality) ?? "") ?? .balanced).preset
        let size = preset?.size ?? (d.string(forKey: Prefs.Key.displaySize) ?? "").trimmingCharacters(in: .whitespaces)
        // The phone's own density (see PhoneDensity); blank leaves scrcpy's default, which is the same.
        let dpi = PhoneDensity.value(serial).map(String.init) ?? ""
        var display = "--new-display"
        if !size.isEmpty { display += "=" + size + (dpi.isEmpty ? "" : "/" + dpi) }
        else if !dpi.isEmpty { display += "=/" + dpi }

        var args = [
            "-s", serial,
            display,
            "--start-app=" + (restart ? "+" : "") + app.package,
            "--window-title=" + app.name,
        ]
        if d.bool(forKey: Prefs.Key.flexDisplay) { args.append("--flex-display") }
        if d.bool(forKey: Prefs.Key.hideDecorations) { args.append("--no-vd-system-decorations") }
        if d.bool(forKey: Prefs.Key.imeLocal) { args.append("--display-ime-policy=local") }
        if d.bool(forKey: Prefs.Key.keepOnClose) { args.append("--no-vd-destroy-content") }
        if d.bool(forKey: Prefs.Key.turnScreenOff) { args.append("--turn-screen-off") }
        if !audio { args.append("--no-audio") }
        let bitrate = preset?.bitrate ?? (d.string(forKey: Prefs.Key.bitrate) ?? "").trimmingCharacters(in: .whitespaces)
        if !bitrate.isEmpty { args.append("--video-bit-rate=" + bitrate) }
        let codec = d.string(forKey: Prefs.Key.codec) ?? "h264"
        if codec != "h264" { args.append("--video-codec=" + codec) }
        let extra = (d.string(forKey: Prefs.Key.extraArgs) ?? "").split(separator: " ").map(String.init)
        args += extra
        return args
    }

    func focus(_ s: Session) {
        guard let app = NSRunningApplication(processIdentifier: s.process.processIdentifier) else { return }
        // macOS 14+ only lets an app take focus that the active app hands over.
        NSApp.activate(ignoringOtherApps: true)
        NSApp.yieldActivation(to: app)
        app.activate(options: [.activateAllWindows])
    }

    /// scrcpy is started by a background menu bar app, so its window opens behind
    /// everything. Wait for the window to appear, then give it focus.
    private func bringForwardWhenShown(_ s: Session) {
        let pid = s.process.processIdentifier
        Task { @MainActor in
            for _ in 0..<60 {  // up to ~9 s
                try? await Task.sleep(for: .milliseconds(150))
                guard s.process.isRunning else { return }
                if Self.hasWindow(pid: pid) {
                    focus(s)
                    return
                }
            }
        }
    }

    private static func hasWindow(pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return false }
        return list.contains {
            ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
        }
    }

    func close(_ s: Session) {
        if s.process.isRunning { s.process.interrupt() }  // SIGINT lets scrcpy clean up the display
        let p = s.process
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if p.isRunning { p.terminate() } }
    }

    func closeAll() {
        for s in sessions { close(s) }
    }

    /// Called at quit: make sure no scrcpy windows outlive the launcher.
    func terminateAllNow() {
        for s in sessions where s.process.isRunning { s.process.interrupt() }
        let deadline = Date().addingTimeInterval(1.5)
        while sessions.contains(where: { $0.process.isRunning }) && Date() < deadline {
            usleep(50_000)
        }
        for s in sessions where s.process.isRunning { s.process.terminate() }
    }
}
