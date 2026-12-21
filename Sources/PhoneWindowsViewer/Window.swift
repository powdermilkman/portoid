import AppKit
import CoreVideo

/// The phone's virtual display, drawn with Metal, taking mouse, trackpad and keyboard input.
final class PhoneView: NSView {
    let renderer: MetalRenderer
    var send: ((Data) -> Void)?
    var onCopyRequest: ((UInt8) -> Void)?
    var onPaste: (() -> Void)?
    /// Dropped files, and where on the phone's screen (pixels, and the screen's size).
    var onDrop: (([URL], (x: Int32, y: Int32, w: UInt16, h: UInt16)?) -> Void)?
    /// Text that key injection can't type (emoji and the like); nil: send it as keys anyway.
    var onUnicodeText: ((String) -> Bool)?
    /// Composing text from an input method (dead keys, Japanese…), shown on the Mac only.
    private var marked = NSMutableAttributedString()

    /// Size of the frames the phone is sending (device pixels).
    private(set) var frameSize = CGSize(width: 720, height: 1280)
    private let sizeLock = NSLock()
    private var viewportPx = CGRect.zero   // where the frame is drawn, in drawable pixels
    private var latest: CVPixelBuffer?

    // Pinch / rotate as two virtual fingers around the pointer.
    private var gestureCenter: CGPoint?
    private var pinchScale: CGFloat = 1
    private var rotation: CGFloat = 0
    private var gestureFingers = false
    private static let pinchBase: CGFloat = 0.1   // start distance, fraction of frame width
    private var scrollAccum = CGSize.zero

    init?(frame: NSRect, _ dummy: Void = ()) {
        guard let r = MetalRenderer() else { return nil }
        renderer = r
        super.init(frame: frame)
        wantsLayer = true
        layer = renderer.layer
        renderer.layer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        allowedTouchTypes = []
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { onDrop == nil ? [] : .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                          options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        let p = convert(sender.draggingLocation, from: nil)
        let (w, h) = screen
        onDrop?(urls, devicePoint(p).map { (x: $0.0, y: $0.1, w: w, h: h) })
        return true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        renderer.layer.contentsScale = window?.backingScaleFactor ?? 2
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? 2
        renderer.layer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        sizeLock.lock()
        viewportPx = Self.fit(frameSize, in: CGRect(origin: .zero, size: renderer.layer.drawableSize))
        sizeLock.unlock()
        if let pb = latest { renderer.draw(pb, fitIn: viewport()) }
    }

    private static func fit(_ content: CGSize, in r: CGRect) -> CGRect {
        guard content.width > 0, content.height > 0 else { return r }
        let s = min(r.width / content.width, r.height / content.height)
        let w = content.width * s, h = content.height * s
        return CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h)
    }

    private func viewport() -> CGRect { sizeLock.lock(); defer { sizeLock.unlock() }; return viewportPx }

    func setPhoneFrameSize(_ s: CGSize) {
        sizeLock.lock(); frameSize = s; sizeLock.unlock()
        DispatchQueue.main.async { self.updateDrawableSize() }
    }

    // MARK: Paced presentation

    private let pacer = FramePacer()
    static let stats = TestEnv["PW_FRAME_STATS"] != nil
    private var link: CADisplayLink?
    private let pacing = TestEnv["PW_NO_PACING"] == nil

    /// Any thread: a decoded frame. Shown on the next display refresh it's due at.
    func enqueue(_ pb: CVPixelBuffer, pts: Int64, maxHoldMs: Int = 50) {
        pacer.maxHold = Int64(TestEnv["PW_MAX_HOLD_MS"].flatMap { Int($0) } ?? maxHoldMs) * 1000
        guard pacing else {
            show(pb)
            if Self.stats { FileHandle.standardError.write("[present] \(FramePacer.now()) 0\n".data(using: .utf8)!) }
            return
        }
        pacer.push(pb, pts: pts)
        if link == nil { DispatchQueue.main.async { self.startLink() } }
    }

    private func startLink() {
        guard link == nil else { return }
        let l = displayLink(target: self, selector: #selector(tick(_:)))
        // The phone renders at 60 fps; refreshing at 60 lets each frame hold for exactly one tick.
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
        l.add(to: .main, forMode: .common)
        link = l
    }

    @objc private func tick(_ l: CADisplayLink) {
        // Aim at the moment this refresh reaches the screen.
        let t = Int64(l.targetTimestamp * 1_000_000)
        if let pb = pacer.due(at: t) {
            show(pb)
            if Self.stats { FileHandle.standardError.write("[present] \(t) \(pacer.currentHoldMs)\n".data(using: .utf8)!) }
        }
    }

    var pacerHoldMs: Double { pacer.currentHoldMs }

    /// The stream restarted (new size): frames that follow may run on a new clock.
    func resetPacing() { pacer.reset() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { link?.invalidate(); link = nil }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Any thread.
    func show(_ pb: CVPixelBuffer) {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        sizeLock.lock()
        let changed = Int(frameSize.width) != w || Int(frameSize.height) != h
        sizeLock.unlock()
        if changed { setPhoneFrameSize(CGSize(width: w, height: h)) }
        latest = pb
        renderer.draw(pb, fitIn: viewport())
    }

    // MARK: Coordinates

    /// View point → device pixel, or nil outside the picture.
    private func devicePoint(_ p: NSPoint) -> (Int32, Int32)? {
        let scale = window?.backingScaleFactor ?? 2
        let vp = viewport()
        sizeLock.lock(); let fs = frameSize; sizeLock.unlock()
        let px = CGPoint(x: p.x * scale, y: p.y * scale)
        let x = (px.x - vp.minX) / vp.width * fs.width
        let y = (px.y - vp.minY) / vp.height * fs.height
        guard x >= 0, y >= 0, x <= fs.width, y <= fs.height else { return nil }
        return (Int32(x), Int32(y))
    }

    private var screen: (UInt16, UInt16) {
        sizeLock.lock(); defer { sizeLock.unlock() }
        return (UInt16(frameSize.width), UInt16(frameSize.height))
    }

    private func touch(_ action: UInt8, _ e: NSEvent, pointer: UInt64 = Control.pointerFinger) {
        let p = convert(e.locationInWindow, from: nil)
        guard let (x, y) = devicePoint(p) ?? clampedPoint(p) else { return }
        let (w, h) = screen
        sendInput(Control.touch(action: action, pointer: pointer, x: x, y: y, w: w, h: h, pressure: action == 1 ? 0 : 1),
                  at: e.timestamp)
    }

    /// With smooth motion on, touches and scrolls carry the time macOS saw them, so the phone can
    /// replay them evenly spaced however Wi-Fi bunches them up (see the server's InputPacer).
    var timedInput = true
    private func sendInput(_ d: Data, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        send?(timedInput ? Control.timed(time, d) : d)
    }

    private func clampedPoint(_ p: NSPoint) -> (Int32, Int32)? {
        let scale = window?.backingScaleFactor ?? 2
        let vp = viewport()
        sizeLock.lock(); let fs = frameSize; sizeLock.unlock()
        guard vp.width > 0 else { return nil }
        let x = min(max((p.x * scale - vp.minX) / vp.width * fs.width, 0), fs.width - 1)
        let y = min(max((p.y * scale - vp.minY) / vp.height * fs.height, 0), fs.height - 1)
        return (Int32(x), Int32(y))
    }

    // MARK: Mouse

    /// With the app under the title bar, that band still behaves like a title bar: drag to
    /// move the window, double-click to zoom. Touches start below it.
    private var draggingWindow = false
    private func inTitleBand(_ e: NSEvent) -> Bool {
        guard !PhoneWindow.reservesStrip else { return false }
        return convert(e.locationInWindow, from: nil).y > bounds.height - PhoneWindow.stripHeight
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        if inTitleBand(e) {
            draggingWindow = true
            if e.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: e) }
            return
        }
        draggingWindow = false
        touch(0, e)
    }
    override func mouseDragged(with e: NSEvent) { if !draggingWindow { touch(2, e) } }
    override func mouseUp(with e: NSEvent) {
        if draggingWindow { draggingWindow = false; return }
        touch(1, e)
    }

    // Right click = Back, middle click = Home (as in scrcpy).
    override func rightMouseDown(with e: NSEvent) { send?(Control.backOrScreenOn(action: 0)) }
    override func rightMouseUp(with e: NSEvent) { send?(Control.backOrScreenOn(action: 1)) }
    override func otherMouseDown(with e: NSEvent) { send?(Control.keycode(action: 0, code: 3)) }
    override func otherMouseUp(with e: NSEvent) { send?(Control.keycode(action: 1, code: 3)) }

    override func scrollWheel(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        guard let (x, y) = devicePoint(p) else { return }
        // Trackpads give points; Android wants wheel notches (±16 max per event).
        let k: CGFloat = e.hasPreciseScrollingDeltas ? 1.0 / 20 : 1
        scrollAccum.width += -e.scrollingDeltaX * k
        scrollAccum.height += e.scrollingDeltaY * k
        guard abs(scrollAccum.width) >= 0.05 || abs(scrollAccum.height) >= 0.05 else { return }
        let (w, h) = screen
        sendInput(Control.scroll(x: x, y: y, w: w, h: h,
                             hScroll: Float(scrollAccum.width), vScroll: Float(scrollAccum.height)), at: e.timestamp)
        scrollAccum = .zero
    }

    // MARK: Trackpad gestures → two fingers

    private func fingers(_ action: UInt8) {
        guard let c = gestureCenter else { return }
        let (w, h) = screen
        let r = CGFloat(w) * Self.pinchBase * pinchScale
        let dx = cos(rotation) * r, dy = -sin(rotation) * r
        let pts = [(c.x - dx, c.y - dy), (c.x + dx, c.y + dy)]
        // Pointer ids for the two fingers.
        for (i, p) in pts.enumerated() {
            let id = UInt64(bitPattern: Int64(-10 - i))
            let x = Int32(min(max(p.0, 0), CGFloat(w) - 1)), y = Int32(min(max(p.1, 0), CGFloat(h) - 1))
            // Android needs POINTER_DOWN/UP for the second finger; the server derives
            // that from the pointer state, so plain DOWN/MOVE/UP per id is enough.
            sendInput(Control.touch(action: action, pointer: id, x: x, y: y, w: w, h: h, pressure: action == 1 ? 0 : 1))
        }
    }

    private func beginGesture(_ e: NSEvent) {
        guard !gestureFingers, let (x, y) = devicePoint(convert(e.locationInWindow, from: nil)) else { return }
        gestureCenter = CGPoint(x: CGFloat(x), y: CGFloat(y))
        pinchScale = 1
        rotation = 0
        gestureFingers = true
        fingers(0)
    }

    private func endGesture() {
        guard gestureFingers else { return }
        fingers(1)
        gestureFingers = false
        gestureCenter = nil
    }

    override func magnify(with e: NSEvent) {
        switch e.phase {
        case .began: beginGesture(e)
        case .changed:
            if !gestureFingers { beginGesture(e) }
            pinchScale = max(0.2, min(8, pinchScale * (1 + e.magnification)))
            fingers(2)
        case .ended, .cancelled: endGesture()
        default: break
        }
    }

    override func rotate(with e: NSEvent) {
        switch e.phase {
        case .began: beginGesture(e)
        case .changed:
            if !gestureFingers { beginGesture(e) }
            rotation += CGFloat(e.rotation) * .pi / 180
            fingers(2)
        case .ended, .cancelled: endGesture()
        default: break
        }
    }

    // MARK: Keyboard

    private static let specialKeys: [UInt16: Int32] = [
        36: 66, 76: 66,          // return, enter → ENTER
        51: 67,                  // delete → DEL
        117: 112,                // forward delete → FORWARD_DEL
        48: 61,                  // tab
        53: 111,                 // escape
        123: 21, 124: 22, 125: 20, 126: 19,  // arrows
        115: 122, 119: 123,      // home, end → MOVE_HOME / MOVE_END
        116: 92, 121: 93,        // page up / down
    ]

    private func meta(_ f: NSEvent.ModifierFlags) -> Int32 {
        var m: Int32 = 0
        if f.contains(.shift) { m |= 0x1 | 0x40 }
        if f.contains(.option) { m |= 0x2 | 0x10 }
        if f.contains(.control) { m |= 0x1000 | 0x2000 }
        return m
    }

    override func keyDown(with e: NSEvent) {
        let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // While an input method is composing, its keys (Return, arrows, delete) are its own.
        if marked.length > 0 { interpretKeyEvents([e]); return }
        if let code = Self.specialKeys[e.keyCode] {
            send?(Control.keycode(action: 0, code: code, repeatCount: e.isARepeat ? 1 : 0, meta: meta(f)))
            return
        }
        // ⌘-letter → Ctrl-letter on Android (select all, undo, …); ⌘C/⌘V/⌘X come via the Edit menu.
        if f.contains(.command) || f.contains(.control), let ch = e.charactersIgnoringModifiers?.lowercased().first,
           let ascii = ch.asciiValue, ch.isLetter {
            let code = Int32(29 + Int(ascii) - 97)  // KEYCODE_A = 29
            let m: Int32 = 0x1000 | 0x2000 | (f.contains(.shift) ? 0x41 : 0)
            send?(Control.keycode(action: 0, code: code, meta: m))
            send?(Control.keycode(action: 1, code: code, meta: m))
            return
        }
        // Everything else through the Mac's text input system: dead keys (⌥E E → é),
        // the emoji picker, and input methods for other scripts all end in insertText.
        interpretKeyEvents([e])
    }

    /// Text from the keyboard, the emoji picker or an input method (or a test).
    func typeText(_ s: String) {
        let clean = s.filter { c in c.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7f } }
        guard !clean.isEmpty else { return }
        if let u = onUnicodeText, u(clean) { return }
        send?(Control.text(clean))
    }

    @objc func showEmojiPicker(_ sender: Any?) {
        NSApp.orderFrontCharacterPalette(sender)
    }

    override func keyUp(with e: NSEvent) {
        if let code = Self.specialKeys[e.keyCode] {
            send?(Control.keycode(action: 1, code: code, meta: meta(e.modifierFlags.intersection(.deviceIndependentFlagsMask))))
        }
    }

    @objc func copy(_ sender: Any?) { onCopyRequest?(1) }
    @objc func cut(_ sender: Any?) { onCopyRequest?(2) }
    @objc func paste(_ sender: Any?) { onPaste?() }
    @objc override func selectAll(_ sender: Any?) {
        send?(Control.keycode(action: 0, code: 29, meta: 0x3000))
        send?(Control.keycode(action: 1, code: 29, meta: 0x3000))
    }
    @objc func goBack(_ sender: Any?) {
        send?(Control.backOrScreenOn(action: 0)); send?(Control.backOrScreenOn(action: 1))
    }
    @objc func goHome(_ sender: Any?) {
        send?(Control.keycode(action: 0, code: 3)); send?(Control.keycode(action: 1, code: 3))
    }
    @objc func showRecents(_ sender: Any?) {
        send?(Control.keycode(action: 0, code: 187)); send?(Control.keycode(action: 1, code: 187))
    }
}

/// Window: transparent title bar over a strip tinted with the app's own top colour,
/// so the app's toolbar seems to run up into the title bar, like a native Mac app.
final class PhoneWindow: NSWindow {
    let phoneView: PhoneView
    let titleStrip = NSView()
    static let stripHeight: CGFloat = 28
    /// Off: the app's picture runs up under the title bar (behind the blur) instead of below it.
    static var reservesStrip = true
    static var stripReserve: CGFloat { reservesStrip ? stripHeight : 0 }
    /// Blurred, app-tinted band over the title bar that fades out over the top of the picture,
    /// instead of a hard edge where the strip meets the app.
    private let fadeBlur = PassthroughEffectView()
    private let fadeTint = NSView()
    private let fadeMask = CAGradientLayer()
    static let fadeHeight: CGFloat = 20
    /// With the app under the title bar: just a soft scrim behind the window buttons and title
    /// (dark over dark apps, light over light ones), like QuickTime's player window.
    private let scrim = CAGradientLayer()
    /// Covers the cutout strip when the app leaves it black (see setCutoutCover).
    private let cutoutCover = PassthroughView()
    static let scrimHeight: CGFloat = 44

    init?(title: String, contentSize: NSSize) {
        guard let pv = PhoneView(frame: NSRect(origin: .zero, size: contentSize)) else { return nil }
        phoneView = pv
        super.init(contentRect: NSRect(origin: .zero, size: NSSize(width: contentSize.width,
                                                                   height: contentSize.height + Self.stripReserve)),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        self.title = title
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = false
        tabbingMode = .disallowed
        backgroundColor = .windowBackgroundColor

        let root = NSView()
        root.wantsLayer = true
        contentView = root
        titleStrip.wantsLayer = true
        root.addSubview(titleStrip)
        root.addSubview(phoneView)

        fadeBlur.material = .headerView
        fadeBlur.blendingMode = .withinWindow
        fadeBlur.state = .active
        fadeBlur.wantsLayer = true
        fadeTint.wantsLayer = true
        fadeBlur.addSubview(fadeTint)
        // Opaque across the title bar, then fading to nothing over the picture's top edge.
        fadeMask.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        fadeMask.startPoint = CGPoint(x: 0.5, y: 1)
        fadeMask.endPoint = CGPoint(x: 0.5, y: 0)
        fadeBlur.layer?.mask = fadeMask
        root.addSubview(fadeBlur)
        cutoutCover.wantsLayer = true
        cutoutCover.isHidden = true
        root.addSubview(cutoutCover)

        scrim.startPoint = CGPoint(x: 0.5, y: 1)
        scrim.endPoint = CGPoint(x: 0.5, y: 0)
        scrim.colors = [NSColor.black.withAlphaComponent(0.35).cgColor, NSColor.black.withAlphaComponent(0).cgColor]
        root.layer?.addSublayer(scrim)
        if !Self.reservesStrip {
            fadeBlur.isHidden = true
            titleVisibility = .visible
        }
        scrim.isHidden = Self.reservesStrip
        layoutViews()
    }

    func layoutViews() {
        guard let root = contentView else { return }
        let b = root.bounds
        titleStrip.frame = NSRect(x: 0, y: b.height - Self.stripHeight, width: b.width, height: Self.stripHeight)
        titleStrip.isHidden = !Self.reservesStrip
        phoneView.frame = NSRect(x: 0, y: 0, width: b.width, height: max(0, b.height - Self.stripReserve))
        let h = Self.stripHeight + Self.fadeHeight
        fadeBlur.frame = NSRect(x: 0, y: b.height - h, width: b.width, height: h)
        fadeTint.frame = fadeBlur.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrim.frame = NSRect(x: 0, y: b.height - Self.scrimHeight, width: b.width, height: Self.scrimHeight)
        cutoutCover.frame = NSRect(x: 0, y: b.height - Self.stripHeight - 2, width: b.width, height: Self.stripHeight + 2)
        scrim.zPosition = 10
        fadeMask.frame = fadeBlur.bounds
        // Under the title bar the blur is lighter and fades sooner, so the app shows through.
        fadeMask.locations = [0, NSNumber(value: Double(Self.stripHeight / h) * (Self.reservesStrip ? 0.75 : 0.5)), 1]
        CATransaction.commit()
    }

    private var toast: NSVisualEffectView?

    /// A full-window glass panel with an icon, a title and an explanation (e.g. a protected
    /// screen the phone won't send). nil removes it.
    private var notice: NSView?
    func showNotice(symbol: String, title: String, body: String, hint: String?,
                    action: (title: String, symbol: String, run: () -> Void)? = nil, spinner: Bool = false) {
        hideNotice()
        guard let root = contentView else { return }
        let glass = NoticeGlassView(frame: root.bounds)  // clicks pass to the phone (right-click = Back), except on the button
        // Blur what's behind the window (the desktop): blurring the app's own picture
        // would only blur black, since that's all a protected screen sends.
        glass.material = .popover
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.autoresizingMask = [.width, .height]

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 44, weight: .light))
        icon.contentTintColor = .secondaryLabelColor

        func label(_ s: String, _ font: NSFont, _ color: NSColor) -> NSTextField {
            let l = NSTextField(wrappingLabelWithString: s)
            l.font = font
            l.textColor = color
            l.alignment = .center
            l.preferredMaxLayoutWidth = 300
            return l
        }
        var views: [NSView] = [icon,
                               label(title, .systemFont(ofSize: 19, weight: .semibold), .labelColor),
                               label(body, .systemFont(ofSize: 13), .secondaryLabelColor)]
        if let action {
            let b = ClosureButton(title: action.title, run: action.run)
            b.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil)
            b.imagePosition = .imageLeading
            b.bezelStyle = .push
            b.controlSize = .large
            b.keyEquivalent = "\r"
            views.append(b)
            glass.button = b
        }
        if spinner {
            let s = NSProgressIndicator()
            s.style = .spinning
            s.controlSize = .small
            s.startAnimation(nil)
            views.append(s)
        }
        if let hint {
            let h = label(hint, .systemFont(ofSize: 12, weight: .medium), .tertiaryLabelColor)
            views.append(h)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.setCustomSpacing(16, after: icon)
        if views.count > 3 { stack.setCustomSpacing(18, after: views[2]) }
        stack.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: glass.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: glass.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: glass.widthAnchor, constant: -48),
        ])
        glass.alphaValue = 0
        root.addSubview(glass)
        notice = glass
        NSAnimationContext.runAnimationGroup { $0.duration = 0.25; glass.animator().alphaValue = 1 }
    }

    func hideNotice() {
        guard let n = notice else { return }
        notice = nil
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; n.animator().alphaValue = 0 },
                                             completionHandler: { n.removeFromSuperview() })
    }

    /// A short message over the bottom of the window.
    /// A message that stays until replaced or cleared (nil), with the picture dimmed meanwhile.
    private var status: NSVisualEffectView?
    func showStatus(_ text: String?, spinner showSpinner: Bool = true) {
        status?.removeFromSuperview()
        status = nil
        phoneView.alphaValue = text == nil ? 1 : 0.45
        guard let text, let root = contentView else { return }
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.sizeToFit()
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.sizeToFit()
        spinner.startAnimation(nil)
        if !showSpinner { spinner.frame.size.width = 0; spinner.isHidden = true }
        let box = NSVisualEffectView()
        box.material = .hudWindow
        box.state = .active
        box.wantsLayer = true
        box.layer?.cornerRadius = 12
        let w = label.frame.width + spinner.frame.width + 40, h = max(label.frame.height, spinner.frame.height) + 18
        box.frame = NSRect(x: (root.bounds.width - w) / 2, y: (root.bounds.height - h) / 2, width: w, height: h)
        box.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        spinner.frame.origin = NSPoint(x: 14, y: (h - spinner.frame.height) / 2)
        label.frame.origin = NSPoint(x: 14 + spinner.frame.width + 10, y: (h - label.frame.height) / 2)
        box.addSubview(spinner)
        box.addSubview(label)
        root.addSubview(box)
        status = box
    }

    func showToast(_ text: String) {
        toast?.removeFromSuperview()
        guard let root = contentView else { return }
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.sizeToFit()
        let box = NSVisualEffectView()
        box.material = .hudWindow
        box.state = .active
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        let w = label.frame.width + 28, h = label.frame.height + 14
        box.frame = NSRect(x: (root.bounds.width - w) / 2, y: 24, width: w, height: h)
        label.frame.origin = NSPoint(x: 14, y: 7)
        box.addSubview(label)
        root.addSubview(box)
        toast = box
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak box] in
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.4; box?.animator().alphaValue = 0 },
                                                 completionHandler: { box?.removeFromSuperview() })
        }
    }

    func setTitleShown(_ shown: Bool) {
        guard !Self.reservesStrip else { return }
        let v: NSWindow.TitleVisibility = shown ? .visible : .hidden
        if titleVisibility != v { titleVisibility = v }
    }

    func setCutoutCover(_ c: (Double, Double, Double)?) {
        guard !Self.reservesStrip else { return }
        if let c {
            cutoutCover.layer?.backgroundColor = NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1).cgColor
        }
        cutoutCover.isHidden = c == nil
    }

    func setBarColor(_ r: Double, _ g: Double, _ b: Double) {
        let c = NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            titleStrip.animator().layer?.backgroundColor = c.cgColor
            fadeTint.animator().layer?.backgroundColor = c.withAlphaComponent(Self.reservesStrip ? 0.72 : 0.45).cgColor
        }
        backgroundColor = c
        phoneView.renderer.setClearColor(r, g, b)
        // Dark bar → dark appearance (light window title and controls), and vice versa.
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let scrimColor = luminance < 0.5 ? NSColor.black.withAlphaComponent(0.35) : NSColor.white.withAlphaComponent(0.45)
        // Fade to the same colour at zero alpha: fading white to `clear` (transparent black) greys it.
        scrim.colors = [scrimColor.cgColor, scrimColor.withAlphaComponent(0).cgColor]
        appearance = NSAppearance(named: luminance < 0.5 ? .darkAqua : .aqua)
    }
}

/// A blur overlay that never takes clicks: touches in the faded band go to the app below.
final class PassthroughEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The notice's glass: clicks go through to the phone, except on its button.
final class NoticeGlassView: NSVisualEffectView {
    weak var button: NSButton?
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let b = button, !b.isHidden else { return nil }
        let p = b.superview?.convert(point, from: superview) ?? point
        return b.frame.contains(p) ? b : nil
    }
}

final class ClosureButton: NSButton {
    private var run: () -> Void = {}
    convenience init(title: String, run: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title
        self.run = run
        target = self
        action = #selector(fire)
    }
    @objc private func fire() { run() }
}

/// A plain view that never takes clicks.
final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}


// MARK: Text input (so the Mac's keyboard features work in phone windows)

extension PhoneView: NSTextInputClient {
    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        marked = NSMutableAttributedString()
        typeText(text)
    }

    override func doCommand(by selector: Selector) {
        // Keys the input system turned into commands: special keys are handled in keyDown,
        // so anything left (e.g. Return ending a composition) is ignored rather than beeping.
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let a = string as? NSAttributedString { marked = NSMutableAttributedString(attributedString: a) }
        else { marked = NSMutableAttributedString(string: string as? String ?? "") }
    }

    func unmarkText() {
        let s = marked.string
        marked = NSMutableAttributedString()
        if !s.isEmpty { typeText(s) }
    }

    func selectedRange() -> NSRange { NSRange(location: marked.length, length: 0) }
    func markedRange() -> NSRange {
        marked.length > 0 ? NSRange(location: 0, length: marked.length) : NSRange(location: NSNotFound, length: 0)
    }
    func hasMarkedText() -> Bool { marked.length > 0 }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    /// Where the input method puts its candidate window and the emoji picker: low in the
    /// window's middle, near where a phone app's text field and keyboard usually are.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let w = window else { return .zero }
        let r = NSRect(x: bounds.midX, y: bounds.minY + bounds.height * 0.35, width: 1, height: 20)
        return w.convertToScreen(convert(r, to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int { 0 }
}
