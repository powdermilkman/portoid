import AppKit
import Combine
import SwiftUI

/// Phone calls from the Mac. The companion app on the phone is registered with Telecom as a call
/// companion, so it sees every call and can answer, decline, end, mute, hold and change the audio
/// route. It reports each change on the live notification stream ({"type":"call",...}); this shows
/// them in a floating panel. Calls are placed with an ordinary CALL intent through adb. Audio stays
/// on the phone (or its earbuds): Android doesn't let other apps send a microphone into a call.
struct PhoneCall: Equatable {
    var id: String
    var state: String          // ringing, dialing, active, holding, ended
    var number: String?
    var name: String?
    var incoming: Bool
    var since: Date?
    var muted: Bool
    var route: String          // earpiece, speaker, bluetooth, wired
    var label: String? = nil   // mobile, work… (from the contact)
    var company: String? = nil
    var photo: NSImage? = nil

    static func == (a: PhoneCall, b: PhoneCall) -> Bool {
        a.id == b.id && a.state == b.state && a.name == b.name && a.muted == b.muted && a.route == b.route
            && a.since == b.since && a.photo === b.photo
    }

    var title: String { name ?? number.map(Contacts.format) ?? "Unknown caller" }
    var subtitle: String? {
        guard name != nil, let n = number else { return nil }
        return [label, Contacts.format(n)].compactMap { $0 }.joined(separator: " ")
    }
    var initials: String {
        guard let name else { return "" }
        let parts = name.split(separator: " ").filter { $0.first?.isLetter == true }
        return String(parts.prefix(2).compactMap(\.first)).uppercased()
    }
}

@MainActor
final class CallCenter: ObservableObject {
    static let shared = CallCenter()
    @Published private(set) var call: PhoneCall?
    weak var device: DeviceManager?
    private var panel: NSPanel?
    private var endTimer: Timer?

    /// Call audio on the Mac: its speakers play the other person, its mic replaces the phone's.
    @Published private(set) var audioOnMac = false
    @Published private(set) var macMuted = false
    private var audioProcess: Process?
    private var audioInput: Pipe?
    private var actedOnMac = false      // placed or answered from the Mac: audio follows
    private var audioDecidedFor: String?

    /// From the companion's stream.
    func update(_ e: [String: Any]) {
        guard Prefs.d.bool(forKey: Prefs.Key.callsOnMac), let id = e["id"] as? String,
              let state = e["state"] as? String else { return }
        if state == "other" { return }
        var c = PhoneCall(id: id, state: state, number: e["number"] as? String, name: e["name"] as? String,
                          incoming: e["incoming"] as? Bool ?? false,
                          since: (e["since"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) },
                          muted: e["muted"] as? Bool ?? false, route: e["route"] as? String ?? "earpiece")
        c.label = e["label"] as? String
        c.company = e["company"] as? String
        if let b64 = e["photo"] as? String, let d = Data(base64Encoded: b64) {
            // Reuse the decoded image while the call lasts (each update carries it again).
            if let old = call, old.id == id, let p = old.photo { c.photo = p } else { c.photo = NSImage(data: d) }
        }
        // Keep what a later update lacks.
        if let old = call, old.id == id {
            if c.name == nil { c.name = old.name }
            if c.photo == nil { c.photo = old.photo }
            if c.label == nil { c.label = old.label }
            if c.company == nil { c.company = old.company }
        }
        if c.name == nil, let n = c.number { c.name = Contacts.shared.name(for: n) }
        // A second call (waiting) only replaces the panel while ringing.
        if let old = call, old.id != id, old.state != "ended", state == "ended" { return }
        call = c
        CallsLog.log("call \(state)\(c.incoming ? " (incoming)" : "")")
        endTimer?.invalidate()
        if state == "ended" {
            stopAudio()
            actedOnMac = false
            audioDecidedFor = nil
        } else if (state == "active" || state == "dialing"), audioDecidedFor != id {
            audioDecidedFor = id
            if actedOnMac && Prefs.d.bool(forKey: Prefs.Key.callAudioOnMac) { setAudioOnMac(true) }
        }
        if state == "ended" {
            endTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.call = nil; self?.hidePanel() }
            }
        }
        showPanel()
    }

    func control(_ op: String, digit: String? = nil) {
        guard device?.reachable == true else { return }
        let t = device?.current
        if op == "answer" { actedOnMac = true }
        // With the audio on the Mac, mute means the Mac's mic (the phone's stays muted).
        if audioOnMac && (op == "mute" || op == "unmute") {
            macMuted = op == "mute"
            audioInput?.fileHandleForWriting.write((op + "\n").data(using: .utf8)!)
            CallsLog.log("mac mic \(op)d")
            return
        }
        Task {
            let r = await Companion.callControl(t, op: op, digit: digit)
            if !r.ok { CallsLog.log("call \(op) failed: \(r.text)") }
        }
    }

    /// Place a call through the phone's own dialler (CALL intent; the shell may place calls).
    func dial(_ number: String) {
        let digits = Contacts.dialable(number)
        guard !digits.isEmpty, let t = device?.current, let adb = Tools.adb else { return }
        let uri = "tel:" + digits.replacingOccurrences(of: "#", with: "%23")
        CallsLog.log("dialling")
        actedOnMac = true
        Task {
            let r = await run(adb, ["-s", t.serial, "shell", "am start -a android.intent.action.CALL -d '\(uri)'"], timeout: 15)
            if r.combined.contains("Error") { CallsLog.log("dial failed: \(r.combined)") }
        }
    }

    // MARK: Call audio on the Mac

    func setAudioOnMac(_ on: Bool) {
        if on == audioOnMac { return }
        if on { startAudio() } else { stopAudio() }
    }

    private func startAudio() {
        guard let t = device?.current, let adb = Tools.adb,
              let viewer = Bundle.main.url(forAuxiliaryExecutable: "PortoidViewer"),
              let server = Bundle.main.url(forResource: "scrcpy-server", withExtension: nil) else { return }
        let version = (try? String(contentsOf: server.appendingPathExtension("version"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "5.1"
        let p = Process()
        p.executableURL = viewer
        p.arguments = ["--call-audio", "--serial", t.serial, "--server", server.path,
                       "--server-version", version, "--adb", adb]
        let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Portoid")
        let logURL = logDir.appendingPathComponent("call-audio.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let fh = try? FileHandle(forWritingTo: logURL)
        p.standardOutput = fh
        p.standardError = fh
        let input = Pipe()
        p.standardInput = input
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.audioProcess === proc else { return }
                    // Died on its own (the call ended, or it failed): give the call back to the phone.
                    self.audioProcess = nil
                    self.audioInput = nil
                    self.audioOnMac = false
                    if let c = self.call, c.state != "ended" { self.phoneMic(on: true) }
                }
            }
        }
        do { try p.run() } catch { CallsLog.log("call audio failed: \(error)"); return }
        audioProcess = p
        audioInput = input
        audioOnMac = true
        macMuted = false
        CallsLog.log("audio on Mac")
        // The other person should hear only the Mac's mic.
        phoneMic(on: false)
    }

    /// The phone's own mic, bypassing the Mac-mic handling in control().
    private func phoneMic(on: Bool) {
        guard device?.reachable == true else { return }
        let t = device?.current
        Task { _ = await Companion.callControl(t, op: on ? "unmute" : "mute", digit: nil) }
    }

    private func stopAudio() {
        guard let p = audioProcess else { return }
        audioProcess = nil
        audioInput = nil
        audioOnMac = false
        if p.isRunning { p.interrupt() }
        CallsLog.log("audio on phone")
        if let c = call, c.state != "ended" { phoneMic(on: true) }
    }

    // MARK: Panel

    private func showPanel() {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
                            styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isMovableByWindowBackground = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.hidesOnDeactivate = false
            let host = NSHostingController(rootView: CallPanelView(center: self))
            host.sizingOptions = [.preferredContentSize]
            host.view.wantsLayer = true
            host.view.layer?.backgroundColor = .clear
            p.contentViewController = host
            if let screen = NSScreen.main?.visibleFrame {
                p.setFrameTopLeftPoint(NSPoint(x: screen.maxX - 340, y: screen.maxY - 12))
            }
            panel = p
        }
        panel?.orderFrontRegardless()
    }

    private func hidePanel() { panel?.orderOut(nil) }
}

struct CallPanelView: View {
    @ObservedObject var center: CallCenter
    @State private var now = Date()
    @State private var keypad = false
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let c = center.call {
                HStack(spacing: 12) {
                    CallerAvatar(call: c)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(c.title).font(.headline).lineLimit(1)
                        if let company = c.company {
                            Text(company).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Text(status(c)).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                    }
                    Spacer()
                }
                if c.state == "ringing" {
                    HStack {
                        button("Decline", "phone.down.fill", .callRed) { center.control("decline") }
                        button("Answer", "phone.fill", .callGreen) { center.control("answer") }
                    }
                } else if c.state != "ended" {
                    HStack(spacing: 6) {
                        let muted = center.audioOnMac ? center.macMuted : c.muted
                        toggle(muted ? "Unmute" : "Mute", muted ? "mic.slash.fill" : "mic.fill", muted) {
                            center.control(muted ? "unmute" : "mute")
                        }
                        // Where the call's audio is: the Mac, or the phone (right-click for its speaker).
                        toggle(center.audioOnMac ? "Audio on Mac (click for phone)" : "Audio on phone (click for Mac)",
                               center.audioOnMac ? "laptopcomputer" : (c.route == "speaker" ? "speaker.wave.2.fill" : "iphone"),
                               center.audioOnMac) {
                            center.setAudioOnMac(!center.audioOnMac)
                        }
                        .contextMenu {
                            Button("Use Mac") { center.setAudioOnMac(true) }
                            Button("Use Phone") { center.setAudioOnMac(false); center.control("earpiece") }
                            Button("Use Phone Speaker") { center.setAudioOnMac(false); center.control("speaker") }
                        }
                        toggle(c.state == "holding" ? "Resume" : "Hold", "pause.fill", c.state == "holding") {
                            center.control(c.state == "holding" ? "unhold" : "hold")
                        }
                        toggle("Keypad", "circle.grid.3x3.fill", keypad) { keypad.toggle() }
                        button("End", "phone.down.fill", .callRed) { center.control("end") }
                    }
                    if keypad { KeypadView { center.control("dtmf", digit: $0) } }
                }
            }
        }
        .padding(16)
        .frame(width: 320)
        .glassBackground(cornerRadius: 26)
        .padding(10)   // room for the glass's edge highlight and shadow
        .onReceive(tick) { now = $0 }
    }

    private func status(_ c: PhoneCall) -> String {
        var parts: [String] = []
        if let s = c.subtitle { parts.append(s) }
        switch c.state {
        case "ringing": parts.append("Incoming call")
        case "dialing": parts.append("Calling…")
        case "holding": parts.append("On hold")
        case "ended": parts.append("Call ended")
        default:
            if let since = c.since {
                let s = max(0, Int(now.timeIntervalSince(since)))
                parts.append(String(format: "%d:%02d", s / 60, s % 60))
            }
        }
        if c.state != "ended", c.state != "ringing", c.route == "bluetooth" { parts.append("Bluetooth") }
        return parts.joined(separator: " · ")
    }

    // Own colours: the panel never takes focus, and macOS greys tinted buttons in unfocused windows.
    private func button(_ title: String, _ icon: String, _ tint: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: icon).lineLimit(1).fixedSize().frame(maxWidth: .infinity) }
            .buttonStyle(CallButtonStyle(fill: tint, text: .white, shape: .capsule))
    }

    private func toggle(_ title: String, _ icon: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 15, weight: .semibold)) }
            .buttonStyle(CallButtonStyle(fill: on ? .white : .clear, text: on ? Color(white: 0.12) : .primary, shape: .circle))
            .help(title)
    }
}

struct CallButtonStyle: ButtonStyle {
    enum Shape { case capsule, circle }
    let fill: Color
    let text: Color
    var shape: Shape = .capsule
    func makeBody(configuration: Configuration) -> some View {
        let label = configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(text)
            .shadow(color: .black.opacity(fill == .white ? 0 : 0.25), radius: 1, y: 0.5)
        Group {
            switch shape {
            case .capsule:
                label.padding(.vertical, 11).padding(.horizontal, 12)
                    .liquidGlass(fill, pressed: configuration.isPressed, in: Capsule())
            case .circle:
                label.frame(width: 42, height: 42)
                    .liquidGlass(fill, pressed: configuration.isPressed, in: Circle())
            }
        }
        .scaleEffect(configuration.isPressed ? 0.95 : 1)
        .animation(.spring(duration: 0.2), value: configuration.isPressed)
    }
}

/// The caller's contact photo, or their initials (or a person symbol) on glass, with a small
/// badge for the call's direction.
struct CallerAvatar: View {
    let call: PhoneCall
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let p = call.photo {
                    Image(nsImage: p).resizable().scaledToFill()
                } else if !call.initials.isEmpty {
                    Text(call.initials).font(.system(size: 17, weight: .semibold)).foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0.08)],
                                                   startPoint: .top, endPoint: .bottom))
                } else {
                    Image(systemName: "person.fill").font(.system(size: 20)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.white.opacity(0.1))
                }
            }
            .frame(width: 46, height: 46)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
            Image(systemName: call.incoming ? "phone.arrow.down.left.fill" : "phone.arrow.up.right.fill")
                .font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(call.state == "ended" ? Color.gray : Color.callGreen, in: Circle())
                .overlay(Circle().strokeBorder(.black.opacity(0.25), lineWidth: 0.5))
                .offset(x: 3, y: 3)
        }
    }
}

struct KeypadView: View {
    let press: (String) -> Void
    private let keys = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"], ["*", "0", "#"]]
    var body: some View {
        Grid(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(keys, id: \.self) { row in
                GridRow { ForEach(row, id: \.self) { k in
                    Button(k) { press(k) }.buttonStyle(.bordered).controlSize(.large).frame(maxWidth: .infinity)
                } }
            }
        }
    }
}

// MARK: Contacts and the dialler

/// The phone's contacts with numbers, read through adb (the shell may read contacts). Kept in
/// memory only, refreshed when the dialler opens if older than 10 minutes.
@MainActor
final class Contacts: ObservableObject {
    static let shared = Contacts()
    struct Entry: Identifiable, Hashable { let id = UUID(); let name: String; let number: String; let label: String }
    @Published private(set) var entries: [Entry] = []
    private var loaded: Date?

    func refresh(_ t: Transport) async {
        if let l = loaded, Date().timeIntervalSince(l) < 600 { return }
        guard let adb = Tools.adb else { return }
        let r = await run(adb, ["-s", t.serial, "shell",
            "content query --uri content://com.android.contacts/data/phones --projection data2:data1:display_name"], timeout: 30)
        var out: [Entry] = []
        var seen = Set<String>()
        for line in r.out.split(separator: "\n") {
            // Row: 0 data2=2, data1=+1 555…, display_name=Name, possibly, with commas
            guard let a = line.range(of: "data2="), let b = line.range(of: ", data1="),
                  let c = line.range(of: ", display_name=") else { continue }
            let type = String(line[a.upperBound..<b.lowerBound])
            let number = String(line[b.upperBound..<c.lowerBound])
            let name = String(line[c.upperBound...])
            let key = name + "|" + Self.dialable(number)
            guard !name.isEmpty, name != "NULL", seen.insert(key).inserted else { continue }
            out.append(Entry(name: name, number: number, label: Self.label(type)))
        }
        entries = out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        loaded = Date()
    }

    func search(_ q: String) -> [Entry] {
        let q = q.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        let digits = Self.dialable(q)
        return entries.filter {
            $0.name.localizedCaseInsensitiveContains(q)
                || (digits.count >= 3 && Self.dialable($0.number).contains(digits))
        }.prefix(8).map { $0 }
    }

    /// Name for a number, matching on the last 9 digits (ignores country codes and formatting).
    func name(for number: String) -> String? {
        let d = Self.dialable(number).filter(\.isNumber)
        guard d.count >= 6 else { return nil }
        let tail = String(d.suffix(9))
        return entries.first { Self.dialable($0.number).filter(\.isNumber).hasSuffix(tail) }?.name
    }

    nonisolated static func dialable(_ s: String) -> String {
        String(s.filter { $0.isNumber || "+*#,".contains($0) }.prefix(40))
    }

    nonisolated static func format(_ n: String) -> String {
        let d = n.filter(\.isNumber)
        if d.count == 11, d.hasPrefix("1") {
            let x = Array(d.dropFirst())
            return "+1 (\(String(x[0..<3]))) \(String(x[3..<6]))-\(String(x[6...]))"
        }
        if d.count == 10, !n.hasPrefix("+") {
            let x = Array(d)
            return "(\(String(x[0..<3]))) \(String(x[3..<6]))-\(String(x[6...]))"
        }
        return n
    }

    private static func label(_ type: String) -> String {
        switch type { case "1": "home"; case "2": "mobile"; case "3": "work"; default: "" }
    }
}

struct DialerView: View {
    @ObservedObject var contacts = Contacts.shared
    @ObservedObject var device: DeviceManager
    @State var query: String
    let close: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        let matches = contacts.search(query)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "phone").foregroundStyle(.secondary)
                TextField("Name or number", text: $query)
                    .textFieldStyle(.plain).font(.title3).focused($focused)
                    .onSubmit { call(matches.first?.number ?? query) }
            }
            .padding(10)
            .glassFill(.clear, pressed: false)
            ForEach(matches) { e in
                Button { call(e.number) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(e.name)
                            Text([e.label, Contacts.format(e.number)].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "phone.fill").foregroundStyle(.green)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if matches.isEmpty, Contacts.dialable(query).filter(\.isNumber).count >= 3 {
                Button { call(query) } label: {
                    Label("Call \(Contacts.format(Contacts.dialable(query)))", systemImage: "phone.fill")
                }
            }
            if device.current == nil {
                Text("Phone not connected.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 360)
        .glassBackground(cornerRadius: 24)
        .padding(10)
        .onExitCommand(perform: close)
        .task {
            focused = true
            if let t = device.current { await contacts.refresh(t) }
        }
    }

    private func call(_ number: String) {
        guard !Contacts.dialable(number).isEmpty else { return }
        CallCenter.shared.dial(number)
        close()
    }
}

enum CallsLog {
    static func log(_ s: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Portoid/calls.log")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }
}


// MARK: Glass

extension View {
    /// Coloured liquid glass for buttons. Apple's own glass tint greys out in windows without
    /// focus (the call panel never takes focus), so the parts that make glass read as glass are
    /// drawn over clear glass: colour glowing up from the bottom as light passes through, a
    /// specular reflection across the top, and a rim that catches the light at the top-left.
    func liquidGlass<S: InsettableShape>(_ tint: Color, pressed: Bool, in shape: S) -> some View {
        let coloured = tint != .clear
        return self
            .background {
                ZStack {
                    if coloured {
                        // Body colour, deeper at the bottom.
                        shape.fill(LinearGradient(colors: [tint.opacity(pressed ? 0.4 : 0.28), tint.opacity(pressed ? 0.6 : 0.45)],
                                                  startPoint: .top, endPoint: .bottom))
                        // Light passing through: a soft bright glow low in the glass.
                        shape.fill(RadialGradient(colors: [tint.opacity(0.6), .clear],
                                                  center: UnitPoint(x: 0.5, y: 1.2), startRadius: 0, endRadius: 50))
                            .blendMode(.plusLighter).opacity(0.18)
                    } else {
                        shape.fill(Color.white.opacity(pressed ? 0.14 : 0.06))
                    }
                    // Specular reflection across the top half.
                    shape.fill(LinearGradient(colors: [.white.opacity(coloured ? 0.14 : 0.08), .white.opacity(0)],
                                              startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.5)))
                        .padding(1.5)
                        .blur(radius: 0.5)
                }
            }
            .modifier(ClearGlass(shape: shape))
            .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
            .contentShape(shape)
    }

    /// Liquid Glass behind a whole panel (macOS 26+), frosted material before that.
    @ViewBuilder func glassBackground(cornerRadius: CGFloat) -> some View {
        if #available(macOS 26.0, *) {
            // Clear glass: the least-blurred kind (macOS has no blur setting). A light shade keeps
            // text readable over busy backgrounds.
            self.background(Color.black.opacity(0.2), in: RoundedRectangle(cornerRadius: cornerRadius))
                .glassEffect(.clear, in: .rect(cornerRadius: cornerRadius))
        } else {
            self.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }

    /// A glass capsule tinted with `tint` (clear = untinted), for buttons and fields.
    @ViewBuilder func glassFill(_ tint: Color, pressed: Bool) -> some View {
        if #available(macOS 26.0, *) {
            // Colour laid on the glass rather than glass tint: tint fades in windows that never take
            // focus, and the call panel never does.
            // Glass tint fades in windows that never take focus (the call panel never does), so the
            // colour is a see-through wash with a lit rim, laid on real glass.
            self.glassEffect(tint == .clear ? .regular.interactive() : .regular.tint(tint).interactive(), in: .capsule)
                .opacity(pressed ? 0.8 : 1)
        } else {
            self.background(tint == .clear ? AnyShapeStyle(.quaternary) : AnyShapeStyle(tint.opacity(pressed ? 0.7 : 1)),
                            in: Capsule())
        }
    }
}

/// Borderless panel that can still take keyboard focus (the dialler's search field).
final class GlassPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}



/// Clear (more see-through) Liquid Glass under the button on macOS 26+; frosted material before.
private struct ClearGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.clear.interactive(), in: shape)
        } else {
            content.background(.ultraThinMaterial, in: shape)
        }
    }
}

extension Color {
    /// Softer than the system red and green, so the glass doesn't shout.
    static let callRed = Color(red: 0.82, green: 0.27, blue: 0.25)
    static let callGreen = Color(red: 0.24, green: 0.66, blue: 0.38)
}


// MARK: Recent contacts (menu)

/// People you last called or who called you, from the phone's call history (the shell may read
/// it), newest first, one per number. Photos come from the companion. Memory only.
@MainActor
final class RecentContacts: ObservableObject {
    static let shared = RecentContacts()
    struct Person: Identifiable, Equatable {
        var id: String { number }
        let number: String
        var name: String?
        var photo: NSImage?
        var display: String { name ?? Contacts.format(number) }
        var firstName: String { name.map { String($0.split(separator: " ").first ?? Substring($0)) } ?? Contacts.format(number) }
        var initials: String {
            guard let name else { return "" }
            return String(name.split(separator: " ").filter { $0.first?.isLetter == true }.prefix(2).compactMap(\.first)).uppercased()
        }
        static func == (a: Person, b: Person) -> Bool { a.number == b.number && a.name == b.name && a.photo === b.photo }
    }
    @Published private(set) var people: [Person] = []
    private var loaded: Date?
    private var photos: [String: NSImage?] = [:]

    func refresh(_ t: Transport, limit: Int = 6) async {
        if let l = loaded, Date().timeIntervalSince(l) < 60 { return }
        guard let adb = Tools.adb else { return }
        loaded = Date()
        let r = await run(adb, ["-s", t.serial, "shell",
            "content query --uri content://call_log/calls --projection number:name --sort 'date DESC'"], timeout: 20)
        var out: [Person] = []
        var seen = Set<String>()
        for line in r.out.split(separator: "\n") {
            guard let a = line.range(of: "number="), let b = line.range(of: ", name=") else { continue }
            let number = String(line[a.upperBound..<b.lowerBound])
            var name: String? = String(line[b.upperBound...])
            if name == "NULL" || name?.isEmpty == true { name = nil }
            let key = String(Contacts.dialable(number).filter(\.isNumber).suffix(9))
            guard !key.isEmpty, number != "NULL", seen.insert(key).inserted else { continue }
            if name == nil { name = Contacts.shared.name(for: number) }
            out.append(Person(number: number, name: name, photo: photos[key] ?? nil))
            if out.count >= limit { break }
        }
        people = out
        // Photos, one at a time, for contacts (not for unknown numbers).
        for (i, p) in out.enumerated() where p.name != nil {
            let key = String(Contacts.dialable(p.number).filter(\.isNumber).suffix(9))
            if photos[key] == nil {
                photos[key] = .some(await Companion.contactPhoto(t, number: p.number))
            }
            if let img = photos[key] ?? nil, people.indices.contains(i), people[i].number == p.number {
                people[i].photo = img
            }
        }
    }
}

/// Round avatar: photo, initials, or a person symbol.
struct PersonAvatar: View {
    let photo: NSImage?
    let initials: String
    var size: CGFloat = 40
    var body: some View {
        Group {
            if let photo {
                Image(nsImage: photo).resizable().scaledToFill()
            } else if !initials.isEmpty {
                Text(initials).font(.system(size: size * 0.36, weight: .semibold))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(LinearGradient(colors: [.gray.opacity(0.45), .gray.opacity(0.3)], startPoint: .top, endPoint: .bottom))
            } else {
                Image(systemName: "person.fill").font(.system(size: size * 0.42)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.gray.opacity(0.25))
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

/// The menu's row of recent contacts.
struct RecentContactsStrip: View {
    @ObservedObject var recent = RecentContacts.shared
    let call: (String) -> Void
    var message: (String) -> Void = { _ in }
    var body: some View {
        if !recent.people.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("RECENT CONTACTS").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.top, 8)
                HStack(spacing: 0) {
                    ForEach(recent.people) { p in
                        Button { call(p.number) } label: {
                            VStack(spacing: 3) {
                                PersonAvatar(photo: p.photo, initials: p.initials, size: 38)
                                Text(p.firstName).font(.caption2).lineLimit(1).frame(maxWidth: 56)
                            }
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Call \(p.display)")
                        .contextMenu {
                            Button("Call \(p.display)") { call(p.number) }
                            Button("Message \(p.display)") { message(p.number) }
                            Button("Copy Number") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(p.number, forType: .string)
                            }
                        }
                    }
                }
                .padding(.horizontal, 8).padding(.bottom, 6)
                Divider()
            }
        }
    }
}
