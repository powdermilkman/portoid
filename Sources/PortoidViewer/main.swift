import AppKit
import CoreVideo
import PortoidTunnel

/// PortoidViewer: one Android app in one native Mac window.
/// Started by Portoid from inside the app's wrapper bundle, so the Dock shows the app.
///   PortoidViewer --serial S --package P --name N --display 720x1280/160 [--bitrate 4000000]
///     [--codec h264|h265] [--flex] [--ime-local] [--keep] [--decorations] [--restart]
///     [--server JAR --server-version 5.1] [--adb PATH] [--snapshot FILE]
///   Whole phone:  PortoidViewer --serial S --mirror-main [--max-size 1280] …  (display 0, with input)
///   Phone camera: PortoidViewer --serial S --camera back|front [--max-size 1920] …  (view only)
var clipboardMode = false
var callAudioMode = false
var testTaps: [String] = []
var testType: String?       // testing: text typed (as the keyboard would) after the test taps
var testSend: [URL] = []  // files to send once connected, for testing  // "x,y" as fractions of the screen, for testing

func parseOptions() -> (ViewerOptions, snapshot: String?) {
    var o = ViewerOptions()
    var snapshot: String?
    var args = Array(CommandLine.arguments.dropFirst())
    func next() -> String { args.isEmpty ? "" : args.removeFirst() }
    o.adb = ProcessInfo.processInfo.environment["ADB"] ?? "/opt/homebrew/bin/adb"
    while !args.isEmpty {
        switch next() {
        case "--serial": o.serial = next()
        case "--package": o.package = next()
        case "--name": o.name = next()
        case "--display":
            let v = next()
            let parts = v.split(separator: "/")
            if let wh = parts.first?.split(separator: "x"), wh.count == 2 {
                o.displayWidth = Int(wh[0]) ?? o.displayWidth
                o.displayHeight = Int(wh[1]) ?? o.displayHeight
            }
            if parts.count > 1 { o.dpi = Int(parts[1]) ?? o.dpi }
        case "--mirror-main": o.mode = .mirror
        case "--camera":
            o.mode = .camera
            o.cameraFacing = next() == "front" ? "front" : "back"
        case "--max-size": o.maxSize = Int(next()) ?? 0
        case "--bitrate": o.bitRate = Int(next()) ?? o.bitRate
        case "--codec": o.codec = next() == "h265" ? "h265" : "h264"
        case "--max-fps": o.maxFps = Int(next()) ?? 0
        case "--flex": o.flex = true
        case "--under-titlebar": PhoneWindow.reservesStrip = false
        case "--max-hold": o.maxHoldMs = Int(next()) ?? 50
        case "--ime-local": o.imeLocal = true
        case "--ime-hide": o.imeHide = true
        case "--keep": o.keepOnClose = true
        case "--move-task": o.moveTask = Int(next())
        case "--decorations": o.decorations = true
        case "--restart": o.restart = true
        case "--audio": o.audio = true
        case "--clipboard": clipboardMode = true
        case "--call-audio": callAudioMode = true
        case "--vp-probe":
            // Start the voice-processing unit with silent playback for 4 s and report.
            var sum = 0.0, n = 0
            let lock = NSLock()
            let io = VoiceIO(render: { p, frames in p.update(repeating: 0, count: frames) },
                             mic: { p, frames in
                                 lock.lock(); for i in 0..<frames { sum += Double(p[i] * p[i]) }; n += frames; lock.unlock()
                             })
            if let e = io.start() { print("voice processing: \(e)"); exit(1) }
            print("voice processing: started")
            Thread.sleep(forTimeInterval: 4)
            lock.lock()
            print("mic callbacks \(io.micCallbacks), speaker callbacks \(io.renderCallbacks), mic frames \(n), rms \(String(format: "%.4f", n > 0 ? (sum / Double(n)).squareRoot() : 0))")
            lock.unlock()
            io.stop()
            exit(0)
        case "--tunnel": o.tunnel = readLine().flatMap(Tunnel.init); o.canTunnel = true   // address and key: not on the command line
        case "--can-tunnel": o.canTunnel = true
        case "--server": o.serverJar = next()
        case "--server-version": o.serverVersion = next()
        case "--adb": o.adb = next()
        case "--snapshot": snapshot = next()
        case "--tap": testTaps.append(next())
        case "--type": testType = next()
        case "--send": testSend.append(URL(fileURLWithPath: next()))
        default: break
        }
    }
    if o.mode != .app {
        // The phone's own screen or a camera: no virtual display to size, no title-bar cutout.
        o.flex = false
        o.topInset = 0
        PhoneWindow.reservesStrip = true
        if o.package.isEmpty { o.package = o.mode == .mirror ? "portoid.phone-screen" : "portoid.camera" }
        if o.name.isEmpty { o.name = o.mode == .mirror ? "Phone screen" : "Phone camera" }
        // Until the first frame says otherwise: a tall phone, or a landscape camera picture.
        if o.mode == .mirror { (o.displayWidth, o.displayHeight, o.dpi) = (720, 1560, 160) }
        else { (o.displayWidth, o.displayHeight, o.dpi) = (1280, 960, 160) }
    }
    if o.name.isEmpty { o.name = o.package }
    return (o, snapshot)
}

final class ViewerApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var opts: ViewerOptions
    let snapshotPath: String?
    var session: ServerSession!
    var window: PhoneWindow!
    var decoder: VideoDecoder?
    let controlQueue = DispatchQueue(label: "control")
    var clipboardSequence: UInt64 = 1
    var lastPasteboardChange = NSPasteboard.general.changeCount
    var lastColorSample = Date.distantPast
    // Protected (FLAG_SECURE) screens come through as pure black: say why instead.
    var lastBlackCheck = Date.distantPast
    var blackFrame = false
    var protectedShown = false
    var protectedCheckPending = false
    var lastProtectedCheck = Date.distantPast
    var lastFrameAt = Date()          // the watchdog probes the phone when the picture goes quiet
    var watchdog: DispatchSourceTimer?
    var probeFailures = 0
    var resizeWork: DispatchWorkItem?
    var stopping = false
    var frames = 0
    var audioPlayer: AudioPlayer?
    var audioBytes = 0
    var lastFrame: CVPixelBuffer?
    var newestFrame: CVPixelBuffer?
    var snapshotWork: DispatchWorkItem?

    init(_ o: ViewerOptions, snapshot: String?) { opts = o; snapshotPath = snapshot }

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenu()
        watchUnlocks()
        // Window size in points: 1 dp ≈ 1 pt, scaled down to fit the screen.
        let dp = CGFloat(160) / CGFloat(max(opts.dpi, 1))
        var size = NSSize(width: CGFloat(opts.displayWidth) * dp, height: CGFloat(opts.displayHeight) * dp)
        if let vis = NSScreen.main?.visibleFrame {
            let k = min(1, (vis.height * 0.9 - PhoneWindow.stripReserve) / size.height, vis.width * 0.9 / size.width)
            size = NSSize(width: (size.width * k).rounded(), height: (size.height * k).rounded())
        }
        guard let w = PhoneWindow(title: opts.name, contentSize: size) else {
            fail("Metal isn’t available on this Mac.")
            return
        }
        window = w
        w.delegate = self
        w.center()
        // Remember each app's window size and place (restored when it was saved before).
        w.setFrameAutosaveName("Portoid." + opts.package)
        // Restoring the saved frame skips the resize handlers, so match the phone display to it now.
        w.layoutViews()
        let restored = w.phoneView.bounds.size
        if opts.mode != .app {
            // The saved frame stays; the first frame reshapes it if the picture's shape changed.
        } else if restored.width > 0, restored.height > 0 {
            if opts.flex {
                let k = CGFloat(opts.dpi) / 160
                opts.displayWidth = max(200, Int((restored.width * k / 8).rounded() * 8))
                opts.displayHeight = max(200, Int((restored.height * k / 8).rounded() * 8))
                opts.displayHeight = Self.notSquare(opts.displayWidth, opts.displayHeight)
            } else {
                // Fixed display: keep the saved width, fit the height to the phone's shape.
                let h = restored.width * CGFloat(opts.displayHeight) / CGFloat(opts.displayWidth)
                let extra = w.frame.height - restored.height
                var f = w.frame
                f.origin.y += f.height - (h + extra)
                f.size.height = h + extra
                w.setFrame(f, display: false)
                w.layoutViews()
            }
        }
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(w.phoneView)
        NSApp.activate(ignoringOtherApps: true)

        let pv = w.phoneView
        pv.timedInput = opts.maxHoldMs > 0
        if opts.mode == .camera {
            // View only: no input reaches the phone.
            setUpCameraControls()
        } else {
            pv.send = { [weak self] d in self?.sendControl(d) }
            pv.onCopyRequest = { [weak self] key in self?.sendControl(Control.getClipboard(copyKey: key)) }
            pv.onPaste = { [weak self] in self?.pushClipboard(paste: true) }
            pv.onDrop = { [weak self] urls, at in self?.sendFiles(urls, at: at) }
            let typer = UnicodeTyper(adb: opts.adb, serial: opts.serial)
            typer.log = { [weak self] m in self?.log(m) }
            // Couldn't place it (service off, no text field found): try as keys, which
            // handles accented Latin letters at least.
            typer.fallback = { [weak self] t in self?.sendControl(Control.text(t)) }
            self.typer = typer
            pv.onUnicodeText = { [weak self] text in
                guard let self, let typer = self.typer else { return false }
                if self.opts.tunnel != nil { return false }   // needs adb; key input covers accented letters
                guard UnicodeTyper.needsService(text) || typer.pending > 0 else { return false }
                typer.type(text, display: self.opts.mode == .app ? (self.session.displayId ?? 0) : 0)
                return true
            }
        }

        // With the app under the title bar, tell Android the title bar's strip is a cutout, so apps
        // keep their buttons and text out of it (as they do with a camera notch).
        if !PhoneWindow.reservesStrip, pv.bounds.width > 0 {
            let pxPerPt = CGFloat(opts.displayWidth) / pv.bounds.width
            opts.topInset = Int((PhoneWindow.stripHeight * pxPerPt).rounded(.up))
        }
        session = ServerSession(opts)
        DispatchQueue.global(qos: .userInitiated).async { self.connect() }

        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in self?.quit() }
            src.resume()
            signalSources.append(src)
        }
    }
    var signalSources: [DispatchSourceSignal] = []

    private func connect() {
        do {
            _ = try session.start()
        } catch {
            DispatchQueue.main.async { self.fail("\(error)") }
            return
        }
        if opts.tunnel == nil { hardwareSerial = adbOutput(["-s", opts.serial, "get-serialno"]) }
        startWatchdog()
        runSession(restart: opts.restart)
    }

    /// Bring an app's existing task (opened from another window) onto this window's display,
    /// keeping its page; start the app afresh if that doesn't work.
    private func moveTaskHere(_ task: Int) {
        var display: Int?
        for _ in 0..<50 {
            if let d = session.displayId { display = d; break }
            usleep(100_000)
        }
        if let d = display, let tunnel = opts.tunnel {
            let s = try? tunnel.open("move-task \(task) \(d)")
            let out = s?.read().map { String(decoding: $0, as: UTF8.self) }
            s?.close()
            log("moved task \(task) to display \(d): \(out ?? "no answer")")
            if out == "done" { return }
        } else if let d = display {
            let out = adbOutput(["-s", opts.serial, "shell", "am", "display", "move-stack", "\(task)", "\(d)"]) ?? ""
            log("moved task \(task) to display \(d)\(out.isEmpty ? "" : ": " + out)")
            if out.isEmpty || !out.lowercased().contains("exception") { return }
        }
        log("couldn't move task \(task); starting the app")
        sendControl(Control.startApp(opts.package))
    }

    /// Everything after the server is up; used again after reconnecting.
    private func runSession(restart: Bool) {
        if opts.mode != .app {
            // Nothing to start: the stream is the phone's screen or a camera. The main screen keeps
            // its own power state (no keep-awake key presses, which would count as activity there).
            if session.control != nil { Thread.detachNewThread { self.readControl() } }
            readVideo()
            return
        }
        session.onDisplayEmpty = { [weak self] in
            self?.log("the app left its display; closing the window")
            self?.quit()
        }
        session.onOtherAppTask = { [weak self] task, pkg in
            // The launcher reads this line and gives the app a window of its own.
            self?.log("[handoff] \(task) \(pkg)")
        }
        if let task = opts.moveTask {
            opts.moveTask = nil  // after a reconnect, just start the app
            DispatchQueue.global().async { self.moveTaskHere(task) }
        } else {
            sendControl(Control.startApp((restart ? "+" : "") + opts.package))
        }
        Thread.detachNewThread { self.readControl() }
        if rttTest { runRttTest() }
        if TestEnv["PW_DRAG_TEST"] != nil { runDragTest() }
        DispatchQueue.main.async { self.startKeepAwake() }
        if session.audio != nil { Thread.detachNewThread { self.readAudio() } }
        if !testSend.isEmpty { DispatchQueue.main.async { self.sendFiles(testSend) } }
        readVideo()
    }

    let frameStats = TestEnv["PW_FRAME_STATS"] != nil
    let rttTest = TestEnv["PW_RTT_TEST"] != nil

    /// Testing: slow finger drags up and down, one move every 16 ms, for timing on the phone.
    private func runDragTest() {
        DispatchQueue.global().async {
            Thread.sleep(forTimeInterval: 3)
            let w: UInt16 = 1080, h: UInt16 = 1920
            for round in 0..<6 {
                let (y0, y1): (Double, Double) = round % 2 == 0 ? (1500, 500) : (500, 1500)
                let down = Control.touch(action: 0, x: 540, y: Int32(y0), w: w, h: h, pressure: 1)
                self.sendControl(self.opts.maxHoldMs > 0 ? Control.timed(ProcessInfo.processInfo.systemUptime, down) : down)
                for i in 1...90 {
                    Thread.sleep(forTimeInterval: 0.016)
                    let y = y0 + (y1 - y0) * Double(i) / 90
                    let m = Control.touch(action: 2, x: 540, y: Int32(y), w: w, h: h, pressure: 1)
                    self.sendControl(self.opts.maxHoldMs > 0 ? Control.timed(ProcessInfo.processInfo.systemUptime, m) : m)
                }
                let up = Control.touch(action: 1, x: 540, y: Int32(y1), w: w, h: h, pressure: 0)
                self.sendControl(self.opts.maxHoldMs > 0 ? Control.timed(ProcessInfo.processInfo.systemUptime, up) : up)
                Thread.sleep(forTimeInterval: 0.3)
            }
            FileHandle.standardError.write("[drag-done]\n".data(using: .utf8)!)
        }
    }

    /// Testing: 200 clipboard reads 20 ms apart, to time the control channel's round trip.
    private func runRttTest() {
        DispatchQueue.global().async {
            Thread.sleep(forTimeInterval: 3)
            for _ in 0..<200 {
                FileHandle.standardError.write("[rtt-send] \(FramePacer.now())\n".data(using: .utf8)!)
                self.session?.control?.write(Control.getClipboard(copyKey: 0)).self
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
    }

    private func readVideo() {
        let current = session
        guard let v = current?.video, let codec = v.read(4) else { return lost(current) }
        let dec = VideoDecoder(codecID: codec.u32(0))
        decoder = dec
        dec.onFrame = { [weak self] pb, pts in self?.gotFrame(pb, pts: pts) }
        while let hdr = v.read(12) {
            if hdr[hdr.startIndex] & 0x80 != 0 {
                // Session packet: new size (rotation, fold, or flex resize).
                let w = Int(hdr.u32(4)), h = Int(hdr.u32(8))
                window.phoneView.setPhoneFrameSize(CGSize(width: w, height: h))
                window.phoneView.resetPacing()
                DispatchQueue.main.async { self.matchWindowToFrame(w, h, resizedByUs: hdr[hdr.startIndex + 3] & 1 != 0) }
                continue
            }
            let ptsFlags = hdr.u64(0)
            let size = Int(hdr.u32(8))
            guard let payload = v.read(size) else { break }
            let isConfig = ptsFlags & (1 << 62) != 0
            if frameStats, !isConfig {
                let line = "\(Int(Date().timeIntervalSince1970 * 1_000_000)) \(ptsFlags & ((1 << 61) - 1)) \(size)\n"
                FileHandle.standardError.write(("[frame] " + line).data(using: .utf8)!)
            }
            dec.handle(payload, isConfig: isConfig, pts: ptsFlags & ((1 << 61) - 1))
        }
        lost(current)
    }

    /// Each virtual display has its own power state and timeout; while the phone is locked
    /// that timeout is ~10 s, after which the display turns off and the window goes black.
    /// A KEYCODE_UNKNOWN press delivered to the app on that display counts as activity on the
    /// display's own power group, so it stays on. (KEYCODE_WAKEUP doesn't: the system eats it,
    /// and it wakes the whole phone.) Only while the window is visible.
    var keepAwakeTimer: Timer?
    let keepAwakeKey = Int32(TestEnv["PW_KEEPALIVE_KEY"] ?? "") ?? 0

    private func startKeepAwake() {
        guard opts.mode == .app else { return }
        if TestEnv["PW_KEEPALIVE_OFF"] != nil { return }   // testing
        pokeDisplay()
        // The wake lock holds the display on; this key press is a second line of defence.
        keepAwakeTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            guard let self, self.window.occlusionState.contains(.visible) else { return }
            self.sendControl(Control.keycode(action: 0, code: self.keepAwakeKey))
            self.sendControl(Control.keycode(action: 1, code: self.keepAwakeKey))
        }
    }

    func pokeDisplay() {
        guard opts.mode == .app else { return }
        session?.wakeDisplay()
        sendControl(Control.keycode(action: 0, code: keepAwakeKey))
        sendControl(Control.keycode(action: 1, code: keepAwakeKey))
    }

    private let levelTest = TestEnv["PW_AUDIO_LEVEL"] != nil
    private var levelSum = 0.0, levelCount = 0, levelStart = Date()
    /// Test hook: log the captured audio's RMS level (16-bit PCM) about once a second.
    private func measureLevel(_ d: Data) {
        d.withUnsafeBytes { raw in
            for v in raw.bindMemory(to: Int16.self) { let x = Double(v) / 32768; levelSum += x * x; levelCount += 1 }
        }
        if Date().timeIntervalSince(levelStart) >= 1, levelCount > 0 {
            log(String(format: "[level] rms %.4f", (levelSum / Double(levelCount)).squareRoot()))
            levelSum = 0; levelCount = 0; levelStart = Date()
        }
    }

    private func readAudio() {
        guard let a = session.audio, let codec = a.read(4)?.u32(0) else { return }
        // 0: the phone can't capture audio (keep going without), 1: error.
        guard codec == 0x0072_6177 else {
            FileHandle.standardError.write("[viewer] audio unavailable (code \(codec))\n".data(using: .utf8)!)
            return
        }
        guard let player = AudioPlayer() else { return }
        audioPlayer = player
        while let hdr = a.read(12) {
            let size = Int(hdr.u32(8))
            guard let payload = a.read(size) else { break }
            if hdr.u64(0) & (1 << 62) == 0 {
                player.enqueue(payload); audioBytes += payload.count
                if levelTest { measureLevel(payload) }
            }
        }
    }

    private func gotFrame(_ pb: CVPixelBuffer, pts: Int64) {
        if frameStats {
            FileHandle.standardError.write("[decoded] \(Int(Date().timeIntervalSince1970 * 1000)) \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))\n".data(using: .utf8)!)
        }
        window.phoneView.enqueue(pb, pts: pts, maxHoldMs: opts.maxHoldMs)
        if opts.mode == .app, Date().timeIntervalSince(lastBlackCheck) > 0.5 || protectedShown {
            lastBlackCheck = Date()
            let h = pb.height
            let rows = (1...9).map { h * $0 / 10 }
            let black = (rowColor(pb, rows: rows)?.maxLuma ?? 1) < 0.02
            blackFrame = black
            // A black screen that isn't protected (a dark video, say): check again only every 10 s.
            if black, !protectedShown, !protectedCheckPending, Date().timeIntervalSince(lastProtectedCheck) > 10 {
                lastProtectedCheck = Date()
                // Confirm after a moment (and with the phone) before saying anything.
                protectedCheckPending = true
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in
                    self?.checkProtected()
                    DispatchQueue.main.async { self?.protectedCheckPending = false }
                }
            } else if !black, protectedShown || lastProtectedCheck != .distantPast {
                lastProtectedCheck = .distantPast   // the next black screen is checked at once
                if protectedShown {
                    protectedShown = false
                    DispatchQueue.main.async { self.window.hideNotice() }
                }
            }
        }
        frames += 1
        lastFrameAt = Date()
        if testType != nil { newestFrame = pb }
        if frames == 1 { log("[timing] first frame \(Int(Date().timeIntervalSince(launchTime) * 1000)) ms after launch") }
        // Testing: PW_DROP_TEST="/path/file|x|y" replays a drop there (phone pixels) once.
        if frames == 1, let t = TestEnv["PW_DROP_TEST"] {
            let p = t.split(separator: "|").map(String.init)
            if p.count == 3, let x = Int32(p[1]), let y = Int32(p[2]) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    let (w, h) = (UInt16(self.window.phoneView.frameSize.width), UInt16(self.window.phoneView.frameSize.height))
                    self.log("drop test at \(x),\(y) of \(w)x\(h)")
                    self.sendFiles([URL(fileURLWithPath: p[0])], at: (x, y, w, h))
                }
            }
        }
        let now = Date()
        if opts.mode == .camera {
            // A camera picture changes all the time: keep the bar black instead of following it.
            if frames == 1 { DispatchQueue.main.async { self.window.setBarColor(0, 0, 0) } }
        } else if now.timeIntervalSince(lastColorSample) > 0.4, let top = rowColor(pb, rows: [1, 3]) {
            lastColorSample = now
            var c = top.color
            var cover: (Double, Double, Double)?
            var titleClear = true
            // Apps that don't draw under the title-bar cutout leave it black: paint it in the
            // colour of the app's own top edge instead.
            let inset = opts.topInset * pb.height / max(opts.displayHeight, 1)
            // The centred title only where the strip behind it is plain (no app content under it).
            if inset > 8, let band = rowColor(pb, rows: [inset / 4, inset / 2, inset * 3 / 4]) {
                titleClear = band.maxLuma - band.minLuma < 0.12
            }
            if opts.topInset > 0, top.maxLuma < 0.04 {
                if let below = rowColor(pb, rows: [inset + 2, inset + 4]) {
                    c = below.color
                    cover = below.color
                }
            }
            DispatchQueue.main.async {
                self.window.setBarColor(c.0, c.1, c.2)
                self.window.setCutoutCover(cover)
                self.window.setTitleShown(titleClear)
            }
        }
        if frames == 20, !testTaps.isEmpty {
            let w = UInt16(pb.width), h = UInt16(pb.height)
            for (i, t) in testTaps.enumerated() {
                let f = t.split(separator: ",").compactMap { Double($0) }
                guard f.count == 2 else { continue }
                let x = Int32(f[0] * Double(w)), y = Int32(f[1] * Double(h))
                let tapDelay = Double(TestEnv["PW_TAP_DELAY"] ?? "") ?? 0
                DispatchQueue.global().asyncAfter(deadline: .now() + tapDelay + 0.3 * Double(i)) {
                    self.sendControl(Control.touch(action: 0, x: x, y: y, w: w, h: h, pressure: 1))
                    self.sendControl(Control.touch(action: 1, x: x, y: y, w: w, h: h, pressure: 0))
                }
            }
            if let text = testType {
                let typeDelay = Double(TestEnv["PW_TYPE_DELAY"] ?? "") ?? 4
                if TestEnv["PW_PRIME"] != nil {
                    DispatchQueue.main.asyncAfter(deadline: .now() + typeDelay - 2) {
                        self.sendControl(Control.keycode(action: 0, code: 59))  // shift down/up
                        self.sendControl(Control.keycode(action: 1, code: 59))
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + typeDelay) {
                    if let p = TestEnv["PW_PASTE_TEST"] {
                        // Testing ⌘V: type, paste through the clipboard as ⌘V does, type again.
                        self.window.phoneView.typeText(text)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                            if TestEnv["PW_CTRLV"] != nil {
                                self.sendControl(Control.setClipboard(sequence: 0, text: p, paste: false))
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    let ctrl: Int32 = 0x1000 | 0x2000
                                    self.sendControl(Control.keycode(action: 0, code: 113, meta: ctrl))
                                    self.sendControl(Control.keycode(action: 0, code: 50, meta: ctrl))
                                    self.sendControl(Control.keycode(action: 1, code: 50, meta: ctrl))
                                    self.sendControl(Control.keycode(action: 1, code: 113))
                                }
                            } else {
                                self.sendControl(Control.setClipboard(sequence: 0, text: p, paste: true))
                            }
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.window.phoneView.typeText(" cd") }
                    } else {
                        // One character per key press, ~90 ms apart, as a person types.
                        for (i, ch) in text.enumerated() {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.09 * Double(i)) {
                                self.window.phoneView.typeText(String(ch))
                            }
                        }
                    }
                }
                if let path = snapshotPath {
                    DispatchQueue.main.asyncAfter(deadline: .now() + typeDelay + (Double(TestEnv["PW_SNAP_AFTER"] ?? "") ?? 3)) {
                        self.log("frames so far: \(self.frames)")
                        if let f = self.newestFrame { self.writeSnapshot(f, to: path.replacingOccurrences(of: ".png", with: "-typed.png")) }
                    }
                }
            }
        }
        if let path = snapshotPath, frames == (testTaps.isEmpty ? 30 : 20) {
            writeSnapshot(pb, to: path)
        }
        if let path = snapshotPath, !testTaps.isEmpty, frames > 20 {
            lastFrame = pb
            snapshotWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, let f = self.lastFrame else { return }
                self.writeSnapshot(f, to: path.replacingOccurrences(of: ".png", with: "-after.png"))
            }
            snapshotWork = work
            DispatchQueue.global().asyncAfter(deadline: .now() + 1, execute: work)
        }
    }

    private func readControl() {
        guard let c = session.control else { return }
        while let type = c.read(1)?.first {
            switch type {
            case 0:  // clipboard text from the phone
                guard let len = c.read(4)?.u32(0), let d = c.read(Int(len)) else { return }
                if rttTest {   // testing: time the reply, leave the Mac clipboard alone
                    FileHandle.standardError.write("[rtt-reply] \(FramePacer.now())\n".data(using: .utf8)!)
                    continue
                }
                let text = String(decoding: d, as: UTF8.self)
                DispatchQueue.main.async {
                    let pb = NSPasteboard.general
                    if pb.string(forType: .string) != text {
                        pb.clearContents()
                        pb.setString(text, forType: .string)
                    }
                    self.lastPasteboardChange = pb.changeCount
                }
            case 1:  // clipboard ack
                _ = c.read(8)
            case 2:  // uhid output (unused)
                guard let hdr = c.read(4) else { return }
                _ = c.read(Int(hdr.u16(2)))
            default:
                return
            }
        }
    }

    func sendControl(_ d: Data) {
        controlQueue.async { [weak self] in _ = self?.session?.control?.write(d) }
    }

    /// Files dropped on the window: APKs are installed, others go to Downloads.
    /// Press at the drop point (the phone app starts its drag there), nudge, and lift. Sent with
    /// the phone's own `input` command: a press from the control link didn't reach the drag screen.
    private func dragDrop(_ at: (x: Int32, y: Int32, w: UInt16, h: UInt16), display: Int) {
        // Video pixels → display pixels (the video may be scaled down from the display).
        let x = Int(Double(at.x) * Double(opts.displayWidth) / Double(max(at.w, 1)))
        let y = Int(Double(at.y) * Double(opts.displayHeight) / Double(max(at.h, 1)))
        let m = "input touchscreen -d \(display) motionevent"
        let cmd = "\(m) DOWN \(x) \(y) && \(m) MOVE \(x + 6) \(y) && \(m) MOVE \(x) \(y) && \(m) UP \(x) \(y)"
        let r = session.shell(opts.adb, ["-s", opts.serial, "shell", cmd])
        log("drop gesture at \(x),\(y) on display \(display): \(r.status)")
    }

    func sendFiles(_ urls: [URL], at: (x: Int32, y: Int32, w: UInt16, h: UInt16)? = nil) {
        if opts.tunnel != nil {
            window.showToast("Dropping files needs Wireless debugging or USB")
            return
        }
        let option = NSEvent.modifierFlags.contains(.option)
        window.showToast(urls.count == 1 ? "Sending \(urls[0].lastPathComponent)…" : "Sending \(urls.count) files…")
        DispatchQueue.global(qos: .userInitiated).async {
            var messages: [String] = []
            // On an app's window: hand the files to that app. APKs still install.
            let apks = urls.filter { $0.pathExtension.lowercased() == "apk" }
            let others = urls.filter { $0.pathExtension.lowercased() != "apk" }
            var rest = urls
            // Dropped where it should land: an Android drag and drop at that spot (as on the
            // phone). With ⌥ held, or if the app won't take it there: its share screen.
            if self.opts.mode == .app, !others.isEmpty, !self.opts.package.hasPrefix("portoid."),
               let display = self.session.displayId {
                let label = others.count == 1 ? others[0].lastPathComponent : "\(others.count) files"
                var message = "Couldn’t send \(label)"
                if let names = self.session.store(files: others) {
                    var dropped = false
                    if !option, let at, self.session.openDragScreen(names, display: display) {
                        self.dragDrop(at, display: display)
                        Thread.sleep(forTimeInterval: 0.8)
                        let result = self.session.dropResult()
                        self.log("drop: \(result)")
                        // "dropped"/"refused" when the phone app heard how it ended; "started" if not.
                        dropped = result == "dropped" || result == "started"
                    }
                    if dropped { message = "Dropped \(label) into \(self.opts.name)" }
                    else if self.session.shareStored(names, with: self.opts.package, display: display) {
                        message = option ? "Sharing \(label)" : "\(self.opts.name) didn’t take it there; sharing instead"
                    }
                }
                DispatchQueue.main.async { self.window.showToast(message) }
                if apks.isEmpty { return }
                rest = apks
            }
            for u in rest {
                let r = self.session.send(file: u)
                if r.ok, u.pathExtension.lowercased() != "apk" {
                    self.sendControl(Control.scanFile("/sdcard/Download/" + u.lastPathComponent))
                }
                messages.append(r.message)
            }
            DispatchQueue.main.async {
                self.window.showToast(messages.count == 1 ? messages[0] : "\(messages.filter { $0.hasPrefix("Sent") || $0.hasPrefix("Installed") }.count) of \(messages.count) files sent")
            }
        }
    }

    /// Mac clipboard → phone (on focus, and with paste for ⌘V).
    func pushClipboard(paste: Bool) {
        let pb = NSPasteboard.general
        guard let text = pb.string(forType: .string) else {
            if paste { window.phoneView.selectAll(nil) }  // nothing to paste
            return
        }
        if !paste && pb.changeCount == lastPasteboardChange { return }
        lastPasteboardChange = pb.changeCount
        clipboardSequence += 1
        sendControl(Control.setClipboard(sequence: clipboardSequence, text: text, paste: paste))
    }

    // MARK: Window

    func windowDidBecomeKey(_ n: Notification) {
        guard session?.control != nil else { return }
        pushClipboard(paste: false)
        pokeDisplay()
    }
    func windowDidChangeOcclusionState(_ n: Notification) {
        if window.occlusionState.contains(.visible), session?.control != nil { pokeDisplay() }
    }
    func windowDidResize(_ n: Notification) {
        window.layoutViews()
        guard opts.flex else { return }
        // Flex: resize the phone's virtual display to the window (keeping 1 dp ≈ 1 pt).
        resizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let s = self.window.phoneView.bounds.size
            let k = CGFloat(self.opts.dpi) / 160
            let w = UInt16(max(200, (s.width * k / 8).rounded() * 8))
            let h = UInt16(Self.notSquare(Int(w), Int(max(200, (s.height * k / 8).rounded() * 8))))
            // The display's new size, for what's measured in display pixels (the title-bar
            // cutout when picking the bar's colour, drop points).
            self.opts.displayWidth = Int(w)
            self.opts.displayHeight = Int(h)
            self.sendControl(Control.resizeDisplay(w: w, h: h))
        }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// On an exactly square display Android lets older apps draw over the title-bar cutout
    /// (it only keeps them out of it when the display is clearly portrait or landscape), so
    /// a square window's display is made 8 px taller.
    static func notSquare(_ w: Int, _ h: Int) -> Int { w == h ? h + 8 : h }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard !opts.flex else { return frameSize }
        // Keep the phone's aspect ratio below the title strip.
        let fs = window.phoneView.frameSize
        guard fs.width > 0 else { return frameSize }
        let contentW = frameSize.width
        let h = contentW * fs.height / fs.width + PhoneWindow.stripReserve
        return NSSize(width: frameSize.width, height: h + (frameSize.height - sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).height))
    }

    /// The phone changed size (rotated / unfolded): reshape the window to match.
    private func matchWindowToFrame(_ w: Int, _ h: Int, resizedByUs: Bool) {
        guard !opts.flex, !resizedByUs, w > 0, h > 0 else { return }
        let cur = window.phoneView.bounds.size
        guard abs(cur.width / max(cur.height, 1) - CGFloat(w) / CGFloat(h)) > 0.02 else { return }
        let longSide = max(cur.width, cur.height)
        var newSize = w > h ? NSSize(width: longSide, height: longSide * CGFloat(h) / CGFloat(w))
                            : NSSize(width: longSide * CGFloat(w) / CGFloat(h), height: longSide)
        // The phone's screen or camera can change shape a lot (a Fold opening, a camera switch):
        // keep the window on the screen.
        if opts.mode != .app, let vis = (window.screen ?? NSScreen.main)?.visibleFrame {
            let k = min(1, (vis.height * 0.9 - PhoneWindow.stripReserve) / newSize.height, vis.width * 0.9 / newSize.width)
            newSize = NSSize(width: (newSize.width * k).rounded(), height: (newSize.height * k).rounded())
        }
        var frame = window.frame
        let total = NSSize(width: newSize.width, height: newSize.height + PhoneWindow.stripReserve)
        frame.origin.y += frame.height - total.height
        frame.size = window.frameRect(forContentRect: NSRect(origin: .zero, size: total)).size
        if opts.mode != .app, let vis = (window.screen ?? NSScreen.main)?.visibleFrame {
            frame.origin.x = min(max(frame.origin.x, vis.minX), vis.maxX - frame.width)
            frame.origin.y = min(max(frame.origin.y, vis.minY), vis.maxY - frame.height)
        }
        window.setFrame(frame, display: true, animate: true)
    }

    func windowWillClose(_ n: Notification) { quit() }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ n: Notification) { stop() }

    private var typer: UnicodeTyper?

    private func stop() {
        guard !stopping else { return }
        stopping = true
        typer?.stop()
        if audioPlayer != nil {
            FileHandle.standardError.write("[viewer] audio: \(audioBytes) bytes played\n".data(using: .utf8)!)
        }
        audioPlayer?.stop()
        session?.stop()
    }

    func quit() {
        stop()
        exit(0)
    }

    /// `ended`: the session whose stream stopped. One replaced since (a camera switch) is ignored.
    private func lost(_ ended: ServerSession?) {
        DispatchQueue.main.async {
            if self.stopping || self.reconnecting { return }
            if let ended, ended !== self.session { return }
            if self.frames == 0 {
                self.stop()
                self.fail("The phone closed the connection.")
                return
            }
            self.beginReconnect()
        }
    }

    // MARK: Camera

    /// Rotation that suits each camera (sensors are mounted at different angles), kept per facing.
    /// Fixed mode: the whole turn. Following modes: an extra turn on top of the camera's own
    /// upright (the phone works that out), which picks portrait or landscape framing when level.
    private func rotationKey(_ facing: String) -> String {
        (opts.cameraFollow == "off" ? "cameraRotation." : "cameraFollowRotation.") + facing
    }

    private func savedRotation(_ facing: String) -> Int {
        UserDefaults.standard.integer(forKey: rotationKey(facing))
    }

    /// Buttons at the right of the title bar: switch front/back, rotate.
    private func setUpCameraControls() {
        opts.cameraFollow = TestEnv["PW_CAMERA_FOLLOW"]   // testing
            ?? UserDefaults.standard.string(forKey: "cameraFollow") ?? "turn"
        opts.cameraRotation = savedRotation(opts.cameraFacing)
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 2
        func button(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
            let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(),
                             target: self, action: action)
            b.isBordered = false
            b.bezelStyle = .accessoryBarAction
            b.contentTintColor = .white
            b.toolTip = tip
            b.setContentHuggingPriority(.required, for: .horizontal)
            return b
        }
        stack.addArrangedSubview(button("arrow.triangle.2.circlepath.camera", "Switch between the front and back camera", #selector(switchCamera(_:))))
        let follow = button(Self.followSymbol(opts.cameraFollow), Self.followTip(opts.cameraFollow), #selector(cycleCameraFollow(_:)))
        followButton = follow
        stack.addArrangedSubview(follow)
        stack.addArrangedSubview(button("rotate.right", "Rotate the picture (sets which way is up when the phone is upright)", #selector(rotateCamera(_:))))
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 8)
        stack.frame.size = stack.fittingSize
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = stack
        accessory.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(accessory)
        updateCameraTitle()
    }

    private func updateCameraTitle() {
        window.title = opts.name + (opts.cameraFacing == "front" ? " (front)" : " (back)")
    }

    @objc func switchCamera(_ sender: Any?) {
        guard opts.mode == .camera else { return }
        opts.cameraFacing = opts.cameraFacing == "front" ? "back" : "front"
        opts.cameraRotation = savedRotation(opts.cameraFacing)
        updateCameraTitle()
        restartStream("Switching camera…")
    }

    private weak var followButton: NSButton?

    private static func followSymbol(_ mode: String) -> String {
        switch mode {
        case "level": "level"
        case "turn": "rectangle.portrait.rotate"
        default: "lock.rotation"
        }
    }

    private static func followTip(_ mode: String) -> String {
        switch mode {
        case "level": "Level: keeps the horizon level however the phone is held (crops in a little when tilted). Click for: fixed."
        case "turn": "Turns with the phone: upright in portrait and landscape. Click for: level."
        default: "Fixed: the picture doesn't turn with the phone. Click for: turns with the phone."
        }
    }

    /// Fixed → turns with the phone → level (horizon lock) → fixed.
    @objc func cycleCameraFollow(_ sender: Any?) {
        guard opts.mode == .camera else { return }
        opts.cameraFollow = ["off": "turn", "turn": "level"][opts.cameraFollow] ?? "off"
        UserDefaults.standard.set(opts.cameraFollow, forKey: "cameraFollow")
        opts.cameraRotation = savedRotation(opts.cameraFacing)
        followButton?.image = NSImage(systemSymbolName: Self.followSymbol(opts.cameraFollow), accessibilityDescription: Self.followTip(opts.cameraFollow))
        followButton?.toolTip = Self.followTip(opts.cameraFollow)
        restartStream(["turn": "Turning with the phone…", "level": "Keeping the horizon level…"][opts.cameraFollow] ?? "Fixing the picture…")
    }

    @objc func rotateCamera(_ sender: Any?) {
        guard opts.mode == .camera else { return }
        opts.cameraRotation = (opts.cameraRotation + 90) % 360
        UserDefaults.standard.set(opts.cameraRotation, forKey: rotationKey(opts.cameraFacing))
        restartStream("Rotating…")
    }

    /// A new server with the current options (scrcpy picks the camera only at start). The old
    /// stream's end is ignored; failures retry like a dropped connection.
    private func restartStream(_ message: String) {
        guard !stopping, !reconnecting, session != nil else { return }
        reconnecting = true
        reconnectAttempt = 0
        session?.stop()
        window.showStatus(message)
        DispatchQueue.global(qos: .userInitiated).async { self.tryReconnect() }
    }

    // MARK: Reconnecting

    /// The connection dropped after the app was showing (Wi-Fi blip, adb restart, phone port
    /// change): keep the window and its last picture, and reconnect in the background.
    var reconnecting = false
    let launchTime = Date()
    var hardwareSerial: String?     // the phone's ro.serialno, to find it again under a new address
    var reconnectAttempt = 0

    private func beginReconnect() {
        reconnecting = true
        reconnectAttempt = 0
        log("connection lost, reconnecting")
        keepAwakeTimer?.invalidate()
        keepAwakeTimer = nil
        audioPlayer?.stop()
        audioPlayer = nil
        session?.stop()
        window.showStatus("Reconnecting to the phone…")
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        let delay = min(1.0 * pow(1.6, Double(reconnectAttempt)), 6)
        reconnectAttempt += 1
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { self.tryReconnect() }
    }

    private func tryReconnect() {
        if stopping { return }
        if let t = opts.tunnel {
            // Its port closes after a minute unused, and the address changes with the network.
            if (try? t.findPhone()) == nil, let fresh = askForTunnel() { opts.tunnel = fresh }
            startAgain()
            return
        }
        // Wireless debugging: nudge adb, and follow the phone if its port changed.
        if opts.serial.contains(":") { _ = adbOutput(["connect", opts.serial], timeout: 5) }
        let here = adbOutput(["-s", opts.serial, "get-state"], timeout: 4) == "device"
        if (!here || !Self.isUSB(opts.serial)), let hw = hardwareSerial,
           let moved = findDevice(hardwareSerial: hw), moved != opts.serial,
           !here || Self.isUSB(moved) {
            log("phone moved from \(opts.serial) to \(moved)")
            opts.serial = moved
            typer?.retarget(moved)
        } else if !here, reconnectAttempt >= 3, opts.mode == .app, let t = askForTunnel(), (try? t.findPhone()) != nil {
            // Debugging is gone (e.g. the phone left Wi-Fi for its own hotspot): go on without it.
            log("continuing without adb")
            opts.tunnel = t
        }
        startAgain()
    }

    /// A way to the phone without adb, from the launcher (see SessionManager.open); nil if there's none.
    private func askForTunnel() -> Tunnel? {
        guard opts.canTunnel else { return nil }
        log("[tunnel] wanted")
        return readLine().flatMap(Tunnel.init)
    }

    private func startAgain() {
        let s = ServerSession(opts)
        do {
            _ = try s.start()
        } catch {
            log("reconnect attempt \(reconnectAttempt) failed: \(error)")
            s.stop()
            if reconnectAttempt == 8 {
                DispatchQueue.main.async {
                    self.window.showStatus("Waiting for the phone… Check it’s on the same Wi-Fi, or plug in a cable.")
                }
            }
            scheduleReconnect()
            return
        }
        log("reconnected")
        DispatchQueue.main.sync {
            self.session = s
            self.reconnecting = false
            self.window.showStatus(nil)
        }
        runSession(restart: false)
    }

    /// The phone's best connection right now: a USB cable first, then wireless.
    private func findDevice(hardwareSerial hw: String) -> String? {
        guard let list = adbOutput(["devices"]) else { return nil }
        var found: [String] = []
        for line in list.split(separator: "\n").dropFirst() {
            let parts = line.split(separator: "\t")
            guard parts.count == 2, parts[1] == "device" else { continue }
            let serial = String(parts[0])
            if adbOutput(["-s", serial, "get-serialno"], timeout: 4) == hw { found.append(serial) }
        }
        // A cable first, then the phone's Wireless-debugging name (it follows address changes),
        // then a plain IP:port.
        return found.first(where: Self.isUSB) ?? found.first { $0.contains("._adb-tls") } ?? found.first
    }

    static func isUSB(_ serial: String) -> Bool { !serial.contains(":") && !serial.contains("._adb-tls") }

    // MARK: Watchdog

    /// A dropped Wi-Fi link often leaves the stream open but silent, so the window would show a
    /// frozen picture until TCP gives up minutes later. When no frame has come for a while (a
    /// still screen sends none), ask the phone a trivial question; two misses in a row mean the
    /// link is gone, so reconnect at once.
    private func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 5, repeating: 4)
        t.setEventHandler { [weak self] in self?.watch() }
        t.resume()
        watchdog = t
    }

    private func watch() {
        if stopping || reconnecting || frames == 0 { probeFailures = 0; return }
        guard Date().timeIntervalSince(lastFrameAt) > 6 else { probeFailures = 0; return }
        let there = opts.tunnel.map { (try? $0.findPhone()) != nil }
            ?? (adbOutput(["-s", opts.serial, "shell", "echo", "ok"], timeout: 3) == "ok")
        if there {
            probeFailures = 0
            return
        }
        probeFailures += 1
        log("watchdog: phone didn't answer (\(probeFailures))")
        if probeFailures >= 2 {
            probeFailures = 0
            lost(nil)
        }
    }

    /// The picture stayed black: is a protected window (FLAG_SECURE) up on this window's display?
    /// Android draws those black anywhere but on the phone's own screen.
    private func checkProtected() {
        guard blackFrame, !protectedShown, let display = session?.displayId,
              let out = adbOutput(["-s", opts.serial, "shell", "dumpsys window windows"]) else { return }
        var owner: String?, onDisplay = false
        for line in out.split(separator: "\n") {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("Window #") { owner = nil; onDisplay = false }
            else if l.hasPrefix("mDisplayId=") { onDisplay = l.hasPrefix("mDisplayId=\(display) ") }
            else if l.hasPrefix("mOwnerUid="), let r = l.range(of: "package=") {
                owner = String(l[r.upperBound...].prefix { $0 != " " })
            } else if onDisplay, l.hasPrefix("fl="), l.contains(" SECURE"), let pkg = owner {
                let name = pkg == opts.package ? opts.name : Self.guessName(pkg)
                log("protected screen from \(pkg)")
                DispatchQueue.main.async {
                    guard self.blackFrame else { return }
                    self.protectedShown = true
                    self.window.showNotice(symbol: "lock.shield",
                                           title: "Protected screen",
                                           body: "\(name) is showing a screen that Android only allows on the phone itself.",
                                           hint: "Finish on your phone, or right-click to go back.",
                                           action: ("Unlock Phone", "touchid", {
                                               // The launcher holds the PIN (Touch ID): ask it.
                                               NSWorkspace.shared.open(URL(string: "portoid://unlock")!)
                                           }))
                }
                return
            }
        }
    }

    /// The launcher is answering a fingerprint prompt this app asked for (Touch ID, then the
    /// phone's PIN): say so over the window, so it's clear why the phone is being unlocked.
    var unlockHide: DispatchWorkItem?
    private func watchUnlocks() {
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("me.tinius.portoid.unlock"), object: opts.package, queue: .main
        ) { [weak self] n in
            guard let self, let state = n.userInfo?["state"] as? String else { return }
            self.unlockHide?.cancel()
            self.protectedShown = false   // the panel takes the window; recheck the screen afterwards
            self.log("unlock panel: \(state)")
            switch state {
            case "touchid":
                self.window.showNotice(symbol: "touchid", title: "Unlocking your phone",
                                       body: "\(self.opts.name) is asking for your fingerprint. Confirm with Touch ID to answer it with your phone’s PIN.",
                                       hint: nil)
            case "entering":
                self.window.showNotice(symbol: "lock.open", title: "Unlocking your phone",
                                       body: "Entering your PIN for \(self.opts.name)…", hint: nil, spinner: true)
            case "sensor":
                self.window.showNotice(symbol: "hand.point.up.left", title: "Touch your phone’s sensor",
                                       body: "\(self.opts.name) is asking for your fingerprint on the phone’s screen.",
                                       hint: nil)
                let w = DispatchWorkItem { [weak self] in self?.window.hideNotice() }
                self.unlockHide = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: w)
            default:
                self.window.hideNotice()
            }
        }
    }

    /// "com.x8bit.bitwarden" → "Bitwarden": good enough for a message.
    static func guessName(_ pkg: String) -> String {
        let skip: Set<String> = ["com", "org", "net", "android", "app", "apps", "mobile", "google"]
        let part = pkg.split(separator: ".").last { !skip.contains(String($0)) && $0.count > 2 } ?? Substring(pkg)
        return part.prefix(1).uppercased() + part.dropFirst()
    }

    /// Runs adb and returns its trimmed output, or nil if it failed (10 s limit).
    private func adbOutput(_ args: [String], timeout: Double = 10) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: opts.adb)
        p.arguments = args
        let pipe = Pipe()
        p.standardInput = FileHandle.nullDevice   // ours carries the launcher's answers
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        guard p.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func log(_ msg: String) {
        FileHandle.standardError.write("[viewer] \(msg)\n".data(using: .utf8)!)
    }

    private func fail(_ msg: String) {
        FileHandle.standardError.write("ERROR: \(msg)\n".data(using: .utf8)!)
        stop()
        exit(1)
    }

    private func writeSnapshot(_ pb: CVPixelBuffer, to path: String) {
        let ci = CIImage(cvPixelBuffer: pb)
        let ctx = CIContext()
        if let cg = ctx.createCGImage(ci, from: ci.extent) {
            let rep = NSBitmapImageRep(cgImage: cg)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            FileHandle.standardError.write("snapshot \(path) \(pb.width)x\(pb.height)\n".data(using: .utf8)!)
        }
    }

    private func buildMenu() {
        let main = NSMenu()
        func item(_ title: String, _ sel: Selector?, _ key: String, _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            return i
        }
        let appMenu = NSMenu()
        appMenu.addItem(item("Hide \(opts.name)", #selector(NSApplication.hide(_:)), "h"))
        appMenu.addItem(.separator())
        appMenu.addItem(item("Quit \(opts.name)", #selector(NSApplication.terminate(_:)), "q"))
        let edit = NSMenu(title: "Edit")
        edit.addItem(item("Cut", #selector(PhoneView.cut(_:)), "x"))
        edit.addItem(item("Copy", #selector(PhoneView.copy(_:)), "c"))
        edit.addItem(item("Paste", #selector(PhoneView.paste(_:)), "v"))
        edit.addItem(item("Select All", #selector(PhoneView.selectAll(_:)), "a"))
        edit.addItem(.separator())
        edit.addItem(item("Emoji & Symbols", #selector(PhoneView.showEmojiPicker(_:)), " ", [.control, .command]))
        let phone = NSMenu(title: "Phone")
        phone.addItem(item("Back", #selector(PhoneView.goBack(_:)), "["))
        phone.addItem(item("Home", #selector(PhoneView.goHome(_:)), "h", [.command, .shift]))
        phone.addItem(item("Recent Apps", #selector(PhoneView.showRecents(_:)), "r", [.command, .shift]))
        let camera = NSMenu(title: "Camera")
        let switchItem = item("Switch Camera", #selector(switchCamera(_:)), "f", [.command, .shift])
        switchItem.target = self
        camera.addItem(switchItem)
        let rotateItem = item("Rotate", #selector(rotateCamera(_:)), "r")
        rotateItem.target = self
        camera.addItem(rotateItem)
        let win = NSMenu(title: "Window")
        win.addItem(item("Close", #selector(NSWindow.performClose(_:)), "w"))
        win.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        let menus = opts.mode == .camera ? [(opts.name, appMenu), ("Camera", camera), ("Window", win)]
            : [(opts.name, appMenu), ("Edit", edit), ("Phone", phone), ("Window", win)]
        for (title, sub) in menus {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            top.submenu = sub
            sub.title = title
            main.addItem(top)
        }
        NSApp.mainMenu = main
        NSApp.windowsMenu = win
    }
}

extension CVPixelBuffer {
    var width: Int { CVPixelBufferGetWidth(self) }
    var height: Int { CVPixelBufferGetHeight(self) }
}

let (options, snapshot) = parseOptions()
if callAudioMode {
    // Same reason as the clipboard bridge: no NSApplication.
    let bridge = CallAudioBridge(options)
    var sources: [DispatchSourceSignal] = []
    for sig in [SIGINT, SIGTERM, SIGHUP] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler { bridge.stop(); exit(0) }
        src.resume()
        sources.append(src)
    }
    let parent = getppid()
    let parentWatch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .main)
    parentWatch.setEventHandler { bridge.stop(); exit(0) }
    parentWatch.resume()
    if getppid() != parent || parent == 1 { exit(0) }
    bridge.start()
    withExtendedLifetime((sources, parentWatch)) { RunLoop.main.run() }
}
if clipboardMode {
    // No NSApplication here: as an app it would register with Launch Services as
    // Portoid itself (it lives in the same bundle), and `open Portoid.app` would
    // then just activate this hidden process instead of starting the launcher.
    let bridge = ClipboardBridge(options)
    var sources: [DispatchSourceSignal] = []
    for sig in [SIGINT, SIGTERM, SIGHUP] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler { bridge.stop(); exit(0) }
        src.resume()
        sources.append(src)
    }
    // Exit with the launcher, however it ends (a crash or kill skips its cleanup).
    let parent = getppid()
    let parentWatch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .main)
    parentWatch.setEventHandler { bridge.stop(); exit(0) }
    parentWatch.resume()
    if getppid() != parent || parent == 1 { exit(0) }
    bridge.start()
    withExtendedLifetime((sources, parentWatch)) { RunLoop.main.run() }
}
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = ViewerApp(options, snapshot: snapshot)
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
}
