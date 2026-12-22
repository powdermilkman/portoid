import CryptoKit
import Darwin
import Foundation
import PortoidTunnel

struct ViewerOptions {
    var tunnel: Tunnel?     // reach the phone this way instead of adb
    var canTunnel = false   // the launcher can hand out a tunnel (over stdin)
    var adb = ""
    var serial = ""
    var package = ""
    var name = ""
    var serverJar = ""
    var serverVersion = "5.1"
    var displayWidth = 720
    var displayHeight = 1280
    var dpi = 160
    var bitRate = 4_000_000
    var codec = "h264"
    // The window redraws at 60 fps (Window.startLink), so frames beyond 60 would be encoded,
    // sent and decoded only to be dropped; at 120 Hz that roughly doubled the phone's work.
    var maxFps = 60
    var flex = false
    var maxHoldMs = 50
    var imeLocal = false
    var imeHide = false     // no on-screen keyboard for this display (typing comes from the Mac)
    var keepOnClose = false
    var moveTask: Int?      // open by moving this existing task here, instead of starting the app
    var topInset = 0          // px of the display kept clear for the Mac title bar (0: none)
    var decorations = false
    var restart = false
    var turnScreenOff = false
    var audio = false
    var video = true   // false: control-only session (the clipboard bridge)
    var audioSource: String?   // e.g. voice-call-downlink (calls); nil: automatic
    var mode: Mode = .app
    var maxSize = 0            // mirror/camera: longest side of the video (0: the source's own size)
    var cameraFacing = "back"  // camera mode: back or front
    var cameraRotation = 0     // camera mode: degrees clockwise (0, 90, 180, 270)
    var cameraFollow = "turn"  // camera mode: off, turn (upright as the phone turns) or level (horizon lock)

    enum Mode {
        case app       // one app on its own virtual display (new_display + start_app)
        case mirror    // the phone's main screen (display 0), with input
        case camera    // a phone camera, view only (no control channel)
    }
    /// The control socket is opened for everything but the camera.
    var control: Bool { mode != .camera }
}

/// Runs scrcpy's server on the phone and opens its sockets (scrcpy 5.1 protocol):
/// adb push → adb forward → app_process … Server 5.1 → video socket (dummy byte, device
/// name) → control socket. Audio is not requested. App windows get a new virtual display;
/// `.mirror` shows display 0 and `.camera` a phone camera (no control socket).
final class ServerSession {
    let opts: ViewerOptions
    var video: TCPSocket?
    /// The app left the display (Back from its first screen, finished, crashed).
    var onDisplayEmpty: (() -> Void)?
    var onOtherAppTask: ((Int, String) -> Void)?
    private(set) var displayId: Int?
    var control: TCPSocket?
    var audio: TCPSocket?
    private var server: Process?
    private var tunnelServer: Tunnel.Stream?
    private var tunnelAwake: Tunnel.Stream?
    private var port: UInt16 = 0
    private let scid = String(format: "%08x", UInt32.random(in: 1..<0x7fff_ffff))

    init(_ opts: ViewerOptions) { self.opts = opts }

    /// Named by content, so an unchanged server is never pushed again (saves ~0.3 s a window).
    private var remoteJar: String {
        Self.jarNames[opts.serverJar] ?? {
            var name = "/data/local/tmp/portoid-server.jar"
            if let d = FileManager.default.contents(atPath: opts.serverJar) {
                let hex = SHA256.hash(data: d).prefix(6).map { String(format: "%02x", $0) }.joined()
                name = "/data/local/tmp/portoid-server-\(hex).jar"
            }
            Self.jarNames[opts.serverJar] = name
            return name
        }()
    }
    private static var jarNames: [String: String] = [:]

    private func pushServer() throws {
        let adb = opts.adb, s = opts.serial, jar = remoteJar
        // Older copies (earlier builds, and the Portoid-era name) go first.
        _ = shell(adb, ["-s", s, "shell",
                        "for f in /data/local/tmp/portoid-server-*.jar /data/local/tmp/mullion-server*.jar /data/local/tmp/portoid-server.jar; do [ \"$f\" != \"\(jar)\" ] && rm -f \"$f\"; done; true"])
        let push = shell(adb, ["-s", s, "push", opts.serverJar, jar])
        guard push.status == 0 else { throw Failure(description: "Couldn’t push server: \(push.out)") }
        log("pushed server to \(jar)")
    }

    struct Failure: Error, CustomStringConvertible { let description: String }

    private func log(_ m: String) { FileHandle.standardError.write("[viewer] \(m)\n".data(using: .utf8)!) }

    /// What the server prints: a few lines tell us about its display and the apps on it.
    private func serverOutput(_ d: Data) {
        FileHandle.standardError.write(d)
        if let text = String(data: d, encoding: .utf8), text.contains("INFO: Display empty") {
            DispatchQueue.main.async { [weak self] in self?.onDisplayEmpty?() }
        }
        // "Other app task: 7431 com.android.chrome": another app opened here in its own task.
        if let text = String(data: d, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                guard let r = line.range(of: "Other app task: ") else { continue }
                let parts = line[r.upperBound...].split(separator: " ")
                if parts.count == 2, let id = Int(parts[0]) {
                    let pkg = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                    DispatchQueue.main.async { [weak self] in self?.onOtherAppTask?(id, pkg) }
                }
            }
        }
        // "New display: 1080x1920/160 (id=272)": keep that display awake.
        if let text = String(data: d, encoding: .utf8), let r = text.range(of: "New display: "),
           let idr = text[r.upperBound...].range(of: #"\(id=(\d+)\)"#, options: .regularExpression) {
            let id = text[idr].filter(\.isNumber)
            if let n = Int(id) { DispatchQueue.main.async { [weak self] in self?.keepAwake(display: n) } }
        }
    }

    /// Blocking; call off the main thread. Returns the device name.
    func start() throws -> String {
        let adb = opts.adb, s = opts.serial
        let t0 = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }

        let p: UInt16
        if let tunnel = opts.tunnel {
            try tunnel.findPhone()
            p = try tunnel.forward(to: "scrcpy_\(scid)")
        } else {
            let fwd = shell(adb, ["-s", s, "forward", "tcp:0", "localabstract:scrcpy_\(scid)"])
            guard fwd.status == 0, let n = UInt16(fwd.out.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw Failure(description: "Couldn’t set up adb forward: \(fwd.out)")
            }
            p = n
        }
        port = p
        log("forward tcp:\(p) -> scrcpy_\(scid) [timing] \(ms()) ms")

        var args = [
            "scid=\(scid)", "log_level=\(TestEnv["PW_SERVER_LOG"] ?? "info")", "tunnel_forward=true",
            opts.audio ? "audio=true" : "audio=false",
        ]
        args.append(opts.control ? "clipboard_autosync=true" : "control=false")
        if opts.video, opts.mode == .mirror {
            // The phone's own screen. power_on=false: leave the screen as it is (on, off or locked).
            args += ["video_codec=\(opts.codec)", "video_bit_rate=\(opts.bitRate)",
                     "display_id=0", "power_on=false"]
            if opts.maxSize > 0 { args.append("max_size=\(opts.maxSize)") }
        } else if opts.video, opts.mode == .camera {
            args += ["video_codec=\(opts.codec)", "video_bit_rate=\(opts.bitRate)",
                     "video_source=camera", "camera_facing=\(opts.cameraFacing)",
                     "camera_ar=sensor", "camera_fps=30"]
            if opts.maxSize > 0 { args.append("max_size=\(opts.maxSize)") }
            if opts.cameraRotation != 0 { args.append("capture_orientation=\(opts.cameraRotation)") }
            if opts.cameraFollow != "off" { args.append("camera_follow=\(opts.cameraFollow)") }
        } else if opts.video {
            args += ["video_codec=\(opts.codec)", "video_bit_rate=\(opts.bitRate)",
                     "new_display=\(opts.displayWidth)x\(opts.displayHeight)/\(opts.dpi)"]
        } else {
            args += ["video=false", "cleanup=false"]
        }
        if opts.video, opts.maxFps > 0, opts.mode != .camera { args.append("max_fps=\(opts.maxFps)") }
        if opts.audio { args.append("audio_codec=raw") }
        // Playback capture: full level, independent of the phone's volume (the remote submix
        // arrives ~34 dB quieter). Falls back to the submix on the phone if unavailable.
        if opts.audio {
            if let src = TestEnv["PW_AUDIO_SOURCE"] ?? opts.audioSource { args.append("audio_source=" + src) }
            else { args.append("audio_source_auto=true") }
        }
        if opts.video, opts.mode == .app {
            if !opts.decorations { args.append("vd_system_decorations=false") }
            if opts.flex { args.append("flex_display=true") }
            if opts.imeHide { args.append("display_ime_policy=hide") }
            else if opts.imeLocal { args.append("display_ime_policy=local") }
            if opts.keepOnClose { args.append("vd_destroy_content=false") }
            if opts.topInset > 0 { args.append("top_inset=\(opts.topInset)") }
        }
        let cmd = "CLASSPATH=\(remoteJar) app_process / com.genymobile.scrcpy.Server \(opts.serverVersion) "
            + args.joined(separator: " ")

        // Start the server without checking it's on the phone (an adb round trip costs as much
        // as the push); if it dies at once because the file is missing, push it and start again.
        var pushed = false
        var first: TCPSocket?
        if let tunnel = opts.tunnel {
            let jar = (remoteJar as NSString).lastPathComponent
            log("server (over the tunnel): \(args.joined(separator: " "))")
            let out = try tunnel.open("server \(jar) \(opts.serverVersion) " + args.joined(separator: " "))
            tunnelServer = out
            var running = true   // read below without a lock: a stale value only costs one more try
            Thread.detachNewThread { [weak self] in
                while let d = out.read() { self?.serverOutput(d) }
                running = false
            }
            for _ in 0..<100 where running {
                if let sock = TCPSocket.connect(port: port) {
                    if sock.read(1) != nil { first = sock; break }
                    sock.close()
                }
                usleep(50_000)
            }
        }
        while opts.tunnel == nil {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: adb)
            proc.arguments = ["-s", s, "shell", cmd]
            proc.standardInput = FileHandle.nullDevice
            let logPipe = Pipe()
            proc.standardOutput = logPipe
            proc.standardError = logPipe
            logPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; return }
                self?.serverOutput(d)
            }
            log("server: \(cmd)")
            try proc.run()
            server = proc

            // Sockets open in order video, audio, control. The forward accepts connections
            // before the server listens; the dummy byte on the first socket says it's really there.
            // The server accepts every socket before sending the device name on the first one.
            for _ in 0..<100 {
                if !proc.isRunning { break }
                if let sock = TCPSocket.connect(port: port) {
                    if sock.read(1) != nil { first = sock; break }
                    sock.close()
                }
                usleep(100_000)
            }
            if first != nil || pushed { break }
            log("server didn’t start; pushing it")
            proc.terminate()
            try pushServer()
            pushed = true
        }
        guard let f = first else { stop(); throw Failure(description: "The phone didn’t answer (server didn’t start).") }
        var order: [ReferenceWritableKeyPath<ServerSession, TCPSocket?>] = []
        if opts.video { order.append(\.video) }
        if opts.audio { order.append(\.audio) }
        if opts.control { order.append(\.control) }
        self[keyPath: order[0]] = f
        for kp in order.dropFirst() {
            guard let sock = TCPSocket.connect(port: port) else { stop(); throw Failure(description: "Couldn’t open a socket to the phone.") }
            self[keyPath: kp] = sock
        }
        guard let meta = f.read(64) else { stop(); throw Failure(description: "Lost connection during setup.") }
        let name = String(decoding: meta.prefix { $0 != 0 }, as: UTF8.self)
        log("connected, device \(name) [timing] \(ms()) ms")
        return name
    }

    // MARK: Display wake lock

    /// Android gives each virtual display its own power state; while the phone is locked it
    /// turns off after ~10 s without input there, and the window goes black. A helper on the
    /// phone holds a screen wake lock attributed to this display (waking it if needed) for as
    /// long as the window is open; closing its stdin releases it.
    private var awake: Process?
    private var awakeInput: Pipe?

    private func keepAwake(display: Int) {
        displayId = display
        guard awake == nil else { return }
        if let tunnel = opts.tunnel {
            DispatchQueue.global().async { [weak self] in
                do {
                    let s = try tunnel.open("awake \(display)")
                    DispatchQueue.main.async { self?.tunnelAwake = s }
                    while let d = s.read() { FileHandle.standardError.write("[awake] ".data(using: .utf8)! + d) }
                } catch { self?.log("awake helper failed: \(error)") }
            }
            return
        }
        let jar = URL(fileURLWithPath: opts.serverJar).deletingLastPathComponent()
            .appendingPathComponent("icon-helper.jar").path
        let remote = "/data/local/tmp/portoid-helper.jar"
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            _ = shell(self.opts.adb, ["-s", self.opts.serial, "push", jar, remote])
            let p = Process()
            p.executableURL = URL(fileURLWithPath: self.opts.adb)
            p.arguments = ["-s", self.opts.serial, "shell",
                           "CLASSPATH=\(remote) app_process / me.tinius.portoid.Awake \(display)"]
            let input = Pipe()
            p.standardInput = input
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            out.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; return }
                FileHandle.standardError.write("[awake] ".data(using: .utf8)! + d)
            }
            do { try p.run() } catch { log("awake helper failed: \(error)"); return }
            DispatchQueue.main.async {
                self.awake = p
                self.awakeInput = input
            }
        }
    }

    /// Re-acquire the lock, which wakes the display again if it slept anyway.
    func wakeDisplay() {
        if let s = tunnelAwake { DispatchQueue.global().async { s.write(Data([0x0A])) }; return }
        try? awakeInput?.fileHandleForWriting.write(contentsOf: Data([0x0A]))
    }

    func stop() {
        try? awakeInput?.fileHandleForWriting.close()
        if let awake, awake.isRunning { awake.terminate() }
        awake = nil
        awakeInput = nil
        video?.close()
        audio?.close()
        control?.close()
        if let server, server.isRunning { server.terminate() }
        server = nil
        tunnelAwake?.close(); tunnelAwake = nil
        tunnelServer?.close(); tunnelServer = nil
        if let tunnel = opts.tunnel { tunnel.stopForward(); port = 0 }
        if port != 0 {
            _ = shell(opts.adb, ["-s", opts.serial, "forward", "--remove", "tcp:\(port)"])
            port = 0
        }
    }

    /// Drop target: APKs are installed, anything else goes to Downloads.
    func send(file: URL) -> (ok: Bool, message: String) {
        let name = file.lastPathComponent
        if file.pathExtension.lowercased() == "apk" {
            let r = shell(opts.adb, ["-s", opts.serial, "install", "-r", file.path])
            return r.out.contains("Success") ? (true, "Installed \(name)") : (false, "Couldn’t install \(name)")
        }
        let remote = "/sdcard/Download/" + name
        let r = shell(opts.adb, ["-s", opts.serial, "push", file.path, remote])
        return r.status == 0 ? (true, "Sent \(name) to Downloads") : (false, "Couldn’t send \(name)")
    }

    /// Files dropped on an app's window go to Portoid's phone app first (only the shell may
    /// write there); it then drops or shares them into the app. Returns the stored names.
    func store(files: [URL]) -> [String]? {
        var names: [String] = []
        for f in files {
            let clean = f.lastPathComponent.map { "/\\'\"$`\n ".contains($0) ? "_" : $0 }
            // 32 random hex digits: the name is what lets an app read it (see Drops.java).
            let stored = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + "-" + String(clean)
            guard let input = FileHandle(forReadingAtPath: f.path) else { return nil }
            let r = shell(opts.adb, ["-s", opts.serial, "shell",
                                     "content write --uri 'content://me.tinius.portoid.companion.drops/\(stored)'"], input: input)
            guard r.status == 0, !r.out.contains("Exception") else { return nil }
            names.append(stored)
        }
        return names
    }

    /// Put the phone app's invisible drag screen over the window's app; returns when it's up.
    func openDragScreen(_ names: [String], display: Int) -> Bool {
        let r = shell(opts.adb, ["-s", opts.serial, "shell",
            "am start -W -n me.tinius.portoid.companion/.DropDrag --display \(display) --es names '\(names.joined(separator: "\n"))'"])
        log("drop drag screen: \(r.out.contains("Status: ok") ? "up" : r.out.suffix(160))")
        return r.out.contains("Status: ok")
    }

    /// How the last drag ended: "dropped", "refused", …
    func dropResult() -> String {
        let r = shell(opts.adb, ["-s", opts.serial, "shell",
            "am broadcast -n me.tinius.portoid.companion/.Command --es cmd drop-result"])
        return Self.broadcastResult(r.out)
    }

    /// One shell word, whatever it contains.
    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// The app's share screen, as from the phone's share sheet.
    func shareStored(_ names: [String], with package: String, display: Int) -> Bool {
        let r = shell(opts.adb, ["-s", opts.serial, "shell",
            "am start -n me.tinius.portoid.companion/.DropShare --display \(display) --es pkg \(Self.quote(package)) --es names \(Self.quote(names.joined(separator: "\n")))"])
        log("drop share: \(r.out.trimmingCharacters(in: .whitespacesAndNewlines).suffix(120))")
        return r.status == 0 && !r.out.contains("Error")
    }

    private static func broadcastResult(_ out: String) -> String {
        out.range(of: #"data="([^"]*)""#, options: .regularExpression).flatMap {
            Data(base64Encoded: String(out[$0].dropFirst(6).dropLast()))
        }.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    func shell(_ path: String, _ args: [String], input: FileHandle? = nil) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = input ?? FileHandle.nullDevice
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: d, as: UTF8.self))
    }
}

/// Control messages, client → device (scrcpy 5.1 `control_msg.c`).
enum Control {
    static let pointerFinger: UInt64 = UInt64(bitPattern: -2)

    static func keycode(action: UInt8, code: Int32, repeatCount: Int32 = 0, meta: Int32 = 0) -> Data {
        var d = Data(); d.put8(0); d.put8(action)
        d.put32(UInt32(bitPattern: code)); d.put32(UInt32(bitPattern: repeatCount)); d.put32(UInt32(bitPattern: meta))
        return d
    }

    static func text(_ s: String) -> Data {
        let bytes = Array(s.utf8.prefix(300))
        var d = Data(); d.put8(1); d.put32(UInt32(bytes.count)); d.append(contentsOf: bytes)
        return d
    }

    static func touch(action: UInt8, pointer: UInt64 = pointerFinger, x: Int32, y: Int32,
                      w: UInt16, h: UInt16, pressure: Float) -> Data {
        var d = Data(); d.put8(2); d.put8(action); d.put64(pointer)
        d.put32(UInt32(bitPattern: x)); d.put32(UInt32(bitPattern: y)); d.put16(w); d.put16(h)
        d.put16(pressure >= 1 ? 0xffff : UInt16(pressure * 65536))
        d.put32(0); d.put32(0)  // action button, buttons: none for a finger
        return d
    }

    static func scroll(x: Int32, y: Int32, w: UInt16, h: UInt16, hScroll: Float, vScroll: Float) -> Data {
        func i16fp(_ v: Float) -> UInt16 {
            let n = max(-1, min(1, v / 16))
            let i = n >= 1 ? Int16.max : Int16(n * 32768)
            return UInt16(bitPattern: i)
        }
        var d = Data(); d.put8(3)
        d.put32(UInt32(bitPattern: x)); d.put32(UInt32(bitPattern: y)); d.put16(w); d.put16(h)
        d.put16(i16fp(hScroll)); d.put16(i16fp(vScroll)); d.put32(0)
        return d
    }

    /// Portoid server only: the next message, stamped with a Mac event time (seconds of uptime).
    static func timed(_ time: TimeInterval, _ msg: Data) -> Data {
        var d = Data(); d.put8(100)
        let us = UInt64(max(0, time * 1_000_000))
        d.put32(UInt32(us >> 32)); d.put32(UInt32(us & 0xFFFF_FFFF))
        d.append(msg)
        return d
    }

    static func backOrScreenOn(action: UInt8) -> Data { Data([4, action]) }
    static func getClipboard(copyKey: UInt8) -> Data { Data([8, copyKey]) }

    static func setClipboard(sequence: UInt64, text: String, paste: Bool) -> Data {
        let bytes = Array(text.utf8.prefix((1 << 18) - 14))
        var d = Data(); d.put8(9); d.put64(sequence); d.put8(paste ? 1 : 0)
        d.put32(UInt32(bytes.count)); d.append(contentsOf: bytes)
        return d
    }

    static func setDisplayPower(_ on: Bool) -> Data { Data([10, on ? 1 : 0]) }

    static func startApp(_ name: String) -> Data {
        let bytes = Array(name.utf8.prefix(255))
        var d = Data(); d.put8(16); d.put8(UInt8(bytes.count)); d.append(contentsOf: bytes)
        return d
    }

    static func scanFile(_ path: String) -> Data {
        let bytes = Array(path.utf8.prefix(256))
        var d = Data(); d.put8(22); d.put32(UInt32(bytes.count)); d.append(contentsOf: bytes)
        return d
    }

    static func resizeDisplay(w: UInt16, h: UInt16) -> Data {
        var d = Data(); d.put8(21); d.put16(w); d.put16(h)
        return d
    }
}
