import AppKit
import Combine
import Carbon.HIToolbox
import CoreSpotlight
import ServiceManagement
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let device = DeviceManager()
    let catalog = AppCatalog()
    let sessions = SessionManager()

    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var settingsWindow: NSWindow?
    private var hotKey: HotKey?
    private var sessionWatch: AnyCancellable?
    private var connectWatch: AnyCancellable?
    private var preloadedSerial: String?
    private var timer: Timer?
    private var notifyTimer: Timer?
    private lazy var forwarder = NotificationForwarder(device: device, catalog: catalog, sessions: sessions)

    /// "Open at login" is registered for the app at the path it had when it was turned on. After
    /// a move or rename of the app, register once more so it opens
    /// this copy. Done once per path, since macOS announces each registration.
    static func refreshLoginItem() {
        let d = UserDefaults.standard
        let path = Bundle.main.bundlePath
        let status = SMAppService.mainApp.status
        var note = "login item: \(status.rawValue)"
        if status == .enabled, d.string(forKey: "loginItemPath") != path {
            do { try SMAppService.mainApp.register(); note += ", re-registered for \(path)" }
            catch { note += ", re-register failed: \(error.localizedDescription)" }
        }
        if status == .enabled { d.set(path, forKey: "loginItemPath") }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Portoid/launcher.log")
        let line = "\(Date()) \(note)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }

    private var termSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ note: Notification) {
        Migration.runOnMac()
        // Spotlight's "Open Android App" intent (PhoneAppIntents.swift).
        PortoidIntentHooks.open = { pkg in await MainActor.run { (NSApp.delegate as? AppDelegate)?.openFromOutside(pkg) } }
        if let mode = Prefs.d.string(forKey: "hotspotTest") {
            Prefs.d.removeObject(forKey: "hotspotTest")
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                await PhoneHotspot.shared.runTest(mode)
            }
        }
        // Test hook: `defaults write me.tinius.portoid vpProbe -bool true`, then launch.
        // Runs the call-audio echo canceller for a few seconds (silent) and logs the result.
        if Prefs.d.bool(forKey: "vpProbe"), let viewer = Bundle.main.url(forAuxiliaryExecutable: "PortoidViewer") {
            Prefs.d.removeObject(forKey: "vpProbe")
            let p = Process()
            p.executableURL = viewer
            p.arguments = ["--vp-probe"]
            let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Portoid/vp-probe.log")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let fh = try? FileHandle(forWritingTo: url)
            p.standardOutput = fh
            p.standardError = fh
            try? p.run()
        }
        // `kill` (SIGTERM) quits properly too, so the phone leaves Finder and windows close.
        signal(SIGTERM, SIG_IGN)
        termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource?.setEventHandler { NSApp.terminate(nil) }
        termSource?.resume()
        Prefs.registerDefaults()
        sessions.resolveApp = { [weak self] pkg in
            guard let self, let t = self.device.current ?? WindowTunnel.shared.transport else { return nil }
            let app = self.catalog.apps.first { $0.package == pkg } ?? AndroidApp(name: pkg, package: pkg, system: false)
            return (app, t)
        }
#if PORTOID_TESTS
        if CommandLine.arguments.contains("--self-test") { selfTest(); return }
#endif
        Self.refreshLoginItem()

        makeStatusItem()

        popover.behavior = .transient
        NotificationCenter.default.addObserver(forName: NSPopover.didCloseNotification, object: popover, queue: .main) { _ in
            MainActor.assumeIsolated {
                PhoneStatsMonitor.shared.stop()
                self.anchorWindow?.orderOut(nil)
                // Closed by Portoid or a click elsewhere: end the system's session too.
                if #available(macOS 27.0, *) { self.statusItem.expandedInterfaceSession?.cancel() }
                Self.log("menu closed")
            }
        }
        popover.delegate = self
        let launcher = NSHostingController(rootView: LauncherView(
            device: device, catalog: catalog, sessions: sessions,
            dismiss: { [weak self] in self?.popover.performClose(nil) },
            openSettings: { [weak self] in self?.showSettings() },
            openDialer: { [weak self] in self?.showDialer() }))
        launcher.sizingOptions = [.preferredContentSize]   // shorter over Bluetooth (no app list)
        popover.contentViewController = launcher
        CallCenter.shared.device = device
        NowPlaying.shared.device = device
        SendToPhone.shared.device = device
        SendToPhone.shared.install()
        NowPlaying.shared.catalog = catalog

        updateHotKey()
        WalkAwayLock.shared.update()
        BluetoothLink.shared.onChange = { [weak self] _ in
            guard let self else { return }
            self.device.objectWillChange.send()
            self.updateStatusItem()
            WindowTunnel.shared.checkSoon()
        }
        WindowTunnel.shared.onChange = { [weak self] in
            guard let self else { return }
            if self.device.current == nil, let t = WindowTunnel.shared.transport { self.catalog.showCached(for: t) }
            self.device.objectWillChange.send()
        }
        WindowTunnel.shared.start()
        BluetoothLink.shared.update()
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                PhoneHotspot.shared.settingsChanged(device: self?.device.current)
                WalkAwayLock.shared.update()
                BluetoothLink.shared.update()
                guard let self else { return }
                self.updateHotKey(); self.updateStatusItem()
                // The Spotlight setting, or the launcher's system-app / pinned choices.
                SpotlightApps.update(catalog: self.catalog, phone: self.device.current)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        // Every 20 s normally; every 5 s while the phone is missing, so it's found again quickly.
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.device.current == nil || Date().timeIntervalSince(self.lastPoll) >= 19.5 { self.poll() }
                LogFiles.trimIfDue()
            }
        }
        notifyTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.forwarder.poll() }
                FingerprintPrompts.keepWatching(device: self.device, sessions: self.sessions, catalog: self.catalog)
            }
        }
        // Start the fingerprint-request watcher the moment a window opens: apps like Chime ask
        // within a second or two of starting, before the 5-second timer would get to it.
        sessionWatch = sessions.$sessions.receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            FingerprintPrompts.keepWatching(device: self.device, sessions: self.sessions, catalog: self.catalog)
        }
        // Fill the menu as soon as the phone connects, not when it's first opened.
        connectWatch = device.$status.receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            let serial = self.device.current?.serial
            guard serial != self.preloadedSerial else { return }
            self.preloadedSerial = serial
            if let t = self.device.current { Task { await MenuData.refresh(t, catalog: self.catalog) } }
        }
        poll()
    }

    func applicationWillTerminate(_ note: Notification) {
        FingerprintPrompts.stop()
        sessions.terminateAllNow()
        Tools.stopAdbServer()
        ClipboardSync.shared.stop()
        FinderSidebar.removeAllAndWait()   // the phone leaves Finder's sidebar with the app
    }

    /// Keep the connection current; reconnect if the phone dropped.
    private var lastPoll = Date.distantPast

    private func poll() {
        lastPoll = Date()
        Task {
            await device.refresh()
            if let t = device.current {
                Prefs.lastPhoneName = t.displayName
                if Prefs.d.string(forKey: "lastDeviceKey") != t.deviceKey { Prefs.d.set(t.deviceKey, forKey: "lastDeviceKey") }
                device.battery = await BatteryMonitor.read(t)
                if let b = device.battery { BatteryMonitor.check(b, phone: t.displayName) }
            } else if let b = BluetoothLink.shared.battery {
                device.battery = BatteryState(level: b.level, charging: b.charging)
                if let s = device.battery { BatteryMonitor.check(s, phone: "Your phone") }
                await WindowTunnel.shared.check()
            } else {
                device.battery = nil
            }
            updateStatusItem()
            ClipboardSync.shared.update(device.current)
            FinderSidebar.update(device.current)
            if let t = device.current { await Companion.ensure(t) }
            if let t = device.current { await PhoneHotspot.shared.startHelper(t) }
            if let t = device.current {
                await catalog.ensureLoaded(for: t)
                await IconStore.shared.sync(t, packages: catalog.apps.map(\.package))
                SpotlightApps.update(catalog: catalog, phone: t)
            }
        }
    }

    /// Opens a phone app asked for from outside the launcher (Spotlight, a portoid:// link):
    /// `target` is a package or an app name. Portoid may have just been launched for it, so
    /// wait for the phone to connect first. Problems show in the launcher.
    func openFromOutside(_ target: String) {
        Task {
            let start = Date()
            while device.current == nil, WindowTunnel.shared.transport == nil, Date().timeIntervalSince(start) < 20 {
                await device.refresh()   // returns at once while the launch poll is connecting
                if device.current == nil { try? await Task.sleep(for: .milliseconds(500)) }
            }
            guard let t = device.current ?? WindowTunnel.shared.transport else { showLauncher(); return }
            if t.isTunnel { catalog.showCached(for: t) } else { await catalog.ensureLoaded(for: t) }
            let app = catalog.apps.first { $0.package == target }
                ?? catalog.apps.first { $0.name.caseInsensitiveCompare(target) == .orderedSame }
                // Not listed (yet): only something shaped like an Android package name, since
                // it ends up in file names and on the phone's command line.
                ?? (AndroidApp.isPackageName(target) ? AndroidApp(name: target, package: target, system: false) : nil)
            guard let app else {
                sessions.error = "No app called “\(target)” on \(t.displayName)."
                showLauncher()
                return
            }
            catalog.recordLaunch(app)
            sessions.error = nil
            await sessions.openUnlocking(app, on: t, device: device)
            if sessions.error != nil { showLauncher() }
        }
    }

    private func showLauncher() {
        if statusItem != nil, !popover.isShown { togglePopover() }
    }

    /// A phone app picked in Spotlight.
    func application(_ application: NSApplication, willContinueUserActivityWithType type: String) -> Bool {
        type == CSSearchableItemActionType
    }

    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard let pkg = SpotlightApps.package(from: userActivity) else { return false }
        Self.log("spotlight: open \(pkg)")
        openFromOutside(pkg)
        return true
    }

    static func log(_ line: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Portoid/launcher.log")
        let text = "\(Date()) \(line)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close() }
        else { try? text.write(to: url, atomically: true, encoding: .utf8) }
    }

    /// macOS 27: the system starts and ends the menu's session (a click on the icon, Escape,
    /// keyboard navigation of the menu bar); Portoid only shows and hides its menu.
    @available(macOS 27.0, *)
    func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        if !popover.isShown { showPopover() }
    }

    @available(macOS 27.0, *)
    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        if popover.isShown { popover.performClose(nil) }
    }

    @objc func togglePopover() {
        let ev = NSApp.currentEvent
        Self.log("menu click: shown=\(popover.isShown) event=\(ev.map { "\($0.type.rawValue)" } ?? "none") front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?") iconWindow=\(statusItem.button?.window.map { NSStringFromRect($0.frame) } ?? "none")")
        if popover.isShown { popover.performClose(nil); return }
        showPopover()
    }

    private func showPopover() {
        guard statusItem.button != nil else { return }
        NSApp.activate(ignoringOtherApps: true)
        let anchor = popoverAnchor()
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        // After showing: the first time, SwiftUI only starts listening once the view is on
        // screen, so an earlier post went unheard (no contacts or recent files until reopened).
        DispatchQueue.main.async { NotificationCenter.default.post(name: .popoverWillShow, object: nil) }
        if let t = device.current { PhoneStatsMonitor.shared.start(t) }
        poll()
    }

    private var dialerWindow: GlassPanel?

    /// The dialler: a small floating window with contact search. `tel:` links open it filled in.
    func showDialer(_ number: String = "") {
        popover.performClose(nil)
        dialerWindow?.close()
        let p = GlassPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 80),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        p.title = "Call"
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.isReleasedWhenClosed = false
        p.level = .floating
        let host = NSHostingController(rootView: DialerView(device: device, query: number) { [weak p] in p?.close() })
        host.sizingOptions = [.preferredContentSize]
        p.contentViewController = host
        p.center()
        // Like Spotlight: clicking elsewhere closes it.
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: p, queue: .main) { [weak p] _ in
            MainActor.assumeIsolated { p?.close() }
        }
        dialerWindow = p
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    /// tel: and callto: links, once Portoid is chosen for them (Settings → Sync), and
    /// portoid://menu (opens the menu bar menu), portoid://open/<package or app name>, and portoid://send/<id> from the Share menu (see PortoidURL).
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == PortoidURL.scheme {
            Self.log("link: portoid://\(url.host ?? "")")   // not the rest: it can name apps or contacts
            if url.host?.lowercased() == "menu" { if !popover.isShown { togglePopover() }; continue }
            if url.host?.lowercased() == "unlock" { unlockFromOutside(); continue }

            if let target = PortoidURL.target(url) { openFromOutside(target) }
            else if let id = PortoidURL.sendID(url) { SendToPhone.shared.sendOutbox(id) }
        }
        let calls = urls.filter { $0.scheme?.lowercased() != PortoidURL.scheme }
        guard !calls.isEmpty else { return }
        CallsLog.log("link opened (\(calls.map { $0.scheme ?? "?" }.joined(separator: ",")))")
        for url in urls where ["tel", "callto"].contains(url.scheme?.lowercased() ?? "") {
            let raw = url.absoluteString.dropFirst((url.scheme?.count ?? 0) + 1)
            let number = (String(raw).removingPercentEncoding ?? String(raw)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            showDialer(number)
        }
    }

    /// portoid://unlock (the Unlock Phone button on a window's protected-screen notice):
    /// Touch ID, then the saved PIN on the phone's own screen, leaving it on.
    private func unlockFromOutside() {
        guard let t = device.current else { return }
        Task { @MainActor in
            guard await PhoneUnlocker.isLocked(t) else { await PhoneUnlocker.wake(t); return }
            switch await PhoneUnlocker.unlock(t) {
            case .unlocked: device.locked = false
            case .noPIN: SharedFromPhone.notify("No PIN saved", "Save the phone’s PIN in Portoid’s Settings to unlock it from the Mac.")
            case .cancelled: break
            case .stillLocked: SharedFromPhone.notify("Couldn’t unlock the phone", "Check the PIN saved in Portoid’s Settings.")
            }
        }
    }

    private func showSettings() {
        popover.performClose(nil)
        if settingsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(device: device)))
            w.title = "Portoid Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func updateHotKey() {
        let want = Prefs.d.bool(forKey: Prefs.Key.hotkey)
        if want && hotKey == nil {
            hotKey = HotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey)) { [weak self] in
                self?.togglePopover()
            }
        } else if !want && hotKey != nil {
            hotKey = nil
        }
    }

#if PORTOID_TESTS
    /// Exercises connection, app list, one window and the popover view, then exits.
    private func selfTest() {
        Task {
            func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
            if CommandLine.arguments.contains("--settings-test") {
                for tab in 0..<5 {
                    let host = NSHostingView(rootView: SettingsView(device: device, initialTab: tab))
                    host.appearance = NSAppearance(named: .aqua)
                    host.frame = NSRect(x: 0, y: 0, width: 500, height: 560)
                    let win = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
                    win.contentView = host
                    win.setFrameOrigin(NSPoint(x: -3000, y: -3000))
                    win.orderFrontRegardless()
                    try? await Task.sleep(for: .seconds(1))
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        let path = NSTemporaryDirectory() + "portoid-settings-\(tab).png"
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                        log("rendered " + path)
                    }
                    win.orderOut(nil)
                }
                exit(0)
            }
            if CommandLine.arguments.contains("--call-test") {
                // Renders the call panel for made-up calls (no phone involved), then exits.
                Prefs.d.set(true, forKey: Prefs.Key.callsOnMac)
                let base: [String: Any] = ["type": "call", "id": "t1", "number": "+15555550123", "name": "Test Caller", "label": "mobile", "company": "Product Lead, Example Co"]
                let shots: [(String, [String: Any])] = [
                    ("ringing", ["state": "ringing", "incoming": true]),
                    ("active", ["state": "active", "incoming": true, "since": Date().timeIntervalSince1970 * 1000 - 83_000,
                                "muted": true, "route": "speaker"]),
                    ("dialer", ["state": "active"]),
                ]
                for (name, extra) in shots {
                    CallCenter.shared.update(base.merging(extra) { $1 })
                    let host = NSHostingView(rootView: AnyView(name == "dialer"
                        ? AnyView(DialerView(device: device, query: "", close: {}))
                        : AnyView(CallPanelView(center: .shared))))
                    host.frame.size = host.fittingSize
                    let win = NSPanel(contentRect: host.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                    win.contentView = host
                    win.orderFrontRegardless()
                    win.isOpaque = false
                    win.backgroundColor = .clear
                    win.hasShadow = true
                    win.setFrameOrigin(NSPoint(x: 200, y: 400))
                    if ProcessInfo.processInfo.environment["CALLTEST_ACTIVE"] != nil {
                        NSApp.setActivationPolicy(.regular); NSApp.activate(ignoringOtherApps: true); win.makeKeyAndOrderFront(nil)
                        try? await Task.sleep(for: .milliseconds(400))
                    }
                    try? await Task.sleep(for: .milliseconds(500))
                    let path = NSTemporaryDirectory() + "portoid-call-\(name).png"
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    // The screen area (not just the window), so the glass shows what's behind it.
                    let f = win.frame, h = NSScreen.screens[0].frame.height
                    p.arguments = ["-x", "-R", "\(Int(f.minX)),\(Int(h - f.maxY)),\(Int(f.width)),\(Int(f.height))", path]
                    try? p.run(); p.waitUntilExit()
                    log("rendered " + path)
                    win.orderOut(nil)
                }
                exit(0)
            }
            if CommandLine.arguments.contains("--launcher-test") {
                await device.refresh()
                guard let t = device.current else { log("no phone"); exit(1) }
                await catalog.ensureLoaded(for: t)
                await catalog.refreshUsage(t)
                device.battery = await BatteryMonitor.read(t)
                log("battery: \(String(describing: device.battery)) charge \(device.battery?.chargeText ?? "-") (\(device.battery?.chargeDetail ?? "-"))")
                for a in catalog.frequent(among: catalog.apps.filter { !$0.system }) {
                    log("frequent: \(a.name) score=\(Int(catalog.score(a.package)))")
                }
                PhoneStatsMonitor.shared.start(t)
                await AppShortcuts.shared.refresh(t, packages: catalog.apps.filter { !$0.system }.map(\.package))
                let expand = CommandLine.arguments.firstIndex(of: "--expand").map { CommandLine.arguments[$0 + 1] }
                let host = NSHostingView(rootView: LauncherView(device: device, catalog: catalog, sessions: sessions,
                                                                dismiss: {}, openSettings: {}, initialExpanded: expand,
                                                                initialQuery: CommandLine.arguments.firstIndex(of: "--query").map { CommandLine.arguments[$0 + 1] }))
                host.appearance = NSAppearance(named: .aqua)
                host.frame = NSRect(x: 0, y: 0, width: 380, height: 640)
                let win = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
                win.contentView = host
                win.setFrameOrigin(NSPoint(x: -3000, y: -3000))
                win.orderFrontRegardless()
                // No "menu opening" signal: the first open relies on the view appearing.
                try? await Task.sleep(for: .seconds(9))
                log("contacts: \(Contacts.shared.entries.count), recent: \(RecentContacts.shared.people.count) (photos \(RecentContacts.shared.people.filter { $0.photo != nil }.count), named \(RecentContacts.shared.people.filter { $0.name != nil }.count))")
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    let path = NSTemporaryDirectory() + "portoid-launcher.png"
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    log("rendered " + path)
                }
                exit(0)
            }
            if CommandLine.arguments.contains("--pair-test") {
                for svc in await Bonjour.find("_adb-tls-connect._tcp.") { log("bonjour connect: \(svc.name) \(svc.address)") }
                let host = NSHostingView(rootView: PairingView(onPaired: {}).frame(width: 360)
                    .background(Color(nsColor: .windowBackgroundColor)))
                host.appearance = NSAppearance(named: .aqua)
                host.frame = NSRect(x: 0, y: 0, width: 360, height: 280)
                let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                win.contentView = host
                win.setFrameOrigin(NSPoint(x: -2000, y: -2000))
                win.orderFrontRegardless()
                try? await Task.sleep(for: .seconds(1))
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    let path = NSTemporaryDirectory() + "portoid-pairing.png"
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    log("rendered " + path)
                }
                exit(0)
            }
            await device.refresh()
            guard let t = device.current else { log("FAIL no device: \(device.status)"); exit(1) }
            log("device: \(t.displayName) via \(t.kind.label) \(t.serial)")
            await catalog.refresh(t)
            log("apps: \(catalog.apps.count) (user: \(catalog.apps.filter { !$0.system }.count))")
            let t0 = Date()
            await IconStore.shared.sync(t, packages: catalog.apps.map(\.package), force: CommandLine.arguments.contains("--force-icons"))
            log("icons: \(catalog.apps.filter { IconStore.shared.url(for: $0.package) != nil }.count)/\(catalog.apps.count) in \(String(format: "%.1f", Date().timeIntervalSince(t0)))s")
            if CommandLine.arguments.contains("--keychain-test") {
                let r = PINVault.save("0000", account: "selftest")
                log("keychain save: \(r), has: \(PINVault.has("selftest"))")
                PINVault.delete("selftest")
                log("after delete has: \(PINVault.has("selftest")), locked: \(await PhoneUnlocker.isLocked(t))")
                exit(0)
            }
            let notes = await forwarder.testParse()
            for n in notes.prefix(12) {
                log("notif \(n.package) imp=\(n.importance) ongoing=\(n.isOngoing) summary=\(n.isGroupSummary)")
            }
            if CommandLine.arguments.contains("--notify-test"),
               var n = notes.first(where: { !$0.isOngoing && !$0.isGroupSummary && $0.title != nil }) {
                // PW_TEST_PICTURE=<jpeg>: show it as the notification's picture.
                if let p = ProcessInfo.processInfo.environment["PW_TEST_PICTURE"] { n.picture = try? Data(contentsOf: URL(fileURLWithPath: p)) }
                log("posted test notification: \(await forwarder.testShow(n))")
                try? await Task.sleep(for: .seconds(2))
                exit(0)
            }
            let pkg = CommandLine.arguments.last ?? ""
            guard let app = catalog.apps.first(where: { $0.package == pkg }) ?? catalog.apps.first(where: { $0.package == "com.android.calculator2" }) else { log("FAIL no app"); exit(1) }
            log("args: \(SessionManager.arguments(app: app, serial: t.serial, audio: false, restart: false).joined(separator: " "))")
            sessions.open(app, on: t)
            try? await Task.sleep(for: .seconds(8))
            let front = NSWorkspace.shared.frontmostApplication
            log("process: \(sessions.sessions.first?.process.executableURL?.path ?? "-")")
            if let pid = sessions.sessions.first?.process.processIdentifier, let ra = NSRunningApplication(processIdentifier: pid) {
                log("scrcpy as app: \(ra.localizedName ?? "-") bundle \(ra.bundleIdentifier ?? "-") policy \(ra.activationPolicy.rawValue) icon \(ra.icon != nil)")
            }
            log("frontmost: \(front?.localizedName ?? "?") bundle \(front?.bundleIdentifier ?? "-") pid \(front?.processIdentifier ?? 0), scrcpy pid \(sessions.sessions.first?.process.processIdentifier ?? 0)")
            log("sessions open: \(sessions.sessions.map(\.app.name)) error: \(sessions.error ?? "none")")
            if CommandLine.arguments.contains("--message-test"), let adb = Tools.adb {
                // A fictional number (555-0123): opens a blank conversation, sends nothing.
                await sessions.message("+15555550123", on: t, device: device)
                try? await Task.sleep(for: .seconds(4))
                for s in sessions.sessions { log("window: \(s.app.package) display \(s.displayId.map(String.init) ?? "-")") }
                let tasks = await run(adb, ["-s", t.serial, "shell", "am", "stack", "list"], timeout: 15)
                for line in tasks.combined.split(separator: "\n") where line.contains("messaging") {
                    log("phone: \(line.trimmingCharacters(in: .whitespaces).suffix(200))")
                }
                if let m = sessions.sessions.first(where: { $0.app.package.contains("messaging") }),
                   let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]],
                   let w = list.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == m.process.processIdentifier }),
                   let id = w[kCGWindowNumber as String] as? Int {
                    let out = NSTemporaryDirectory() + "portoid-message.png"
                    _ = await run("/usr/sbin/screencapture", ["-x", "-o", "-l", "\(id)", out], timeout: 10)
                    log("captured \(out)")
                }
                log("message error: \(sessions.error ?? "none")")
            }
            if CommandLine.arguments.contains("--handoff-test"), let first = sessions.sessions.first, let d = first.displayId,
               let adb = Tools.adb {
                // As if the app opened a link: a browser task appears on this window's display.
                let r = await run(adb, ["-s", t.serial, "shell", "am", "start", "--display", "\(d)",
                                        "-a", "android.intent.action.VIEW", "-d", "https://example.com/"], timeout: 15)
                log("link opened on display \(d): \(r.combined.split(separator: "\n").first ?? "")")
                try? await Task.sleep(for: .seconds(12))
                for s in sessions.sessions { log("window: \(s.app.package) display \(s.displayId.map(String.init) ?? "-")") }
                let tasks = await run(adb, ["-s", t.serial, "shell", "am", "stack", "list"], timeout: 15)
                for line in tasks.combined.split(separator: "\n") where line.contains("displayId=") && !line.contains("displayId=0") {
                    log("phone: \(line.trimmingCharacters(in: .whitespaces).prefix(140))")
                }
            }
            let t1 = Date()
            await RecentFiles.shared.refresh(t, force: true)
            let rf = RecentFiles.shared
            log("recent: \(rf.items.count) files, thumbs \(rf.items.filter { rf.thumbnail($0) != nil }.count), fetched \(rf.local.count) in \(String(format: "%.1f", Date().timeIntervalSince(t1)))s; types \(Set(rf.items.map(\.ext)).sorted())")
            let view = LauncherView(device: device, catalog: catalog, sessions: sessions, dismiss: {}, openSettings: {})
            let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
            host.appearance = NSAppearance(named: .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 360, height: 520)
            let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            win.contentView = host
            win.setFrameOrigin(NSPoint(x: -2000, y: -2000))
            win.orderFrontRegardless()
            try? await Task.sleep(for: .seconds(1))
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                let path = NSTemporaryDirectory() + "portoid-popover.png"
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                log("rendered " + path)
            }
            win.orderOut(nil)
            if let s = sessions.sessions.first { sessions.close(s) }
            try? await Task.sleep(for: .seconds(3))
            log("after close: \(sessions.sessions.count) open")
            exit(sessions.error == nil ? 0 : 1)
        }
    }
#endif

    /// The menu bar icon, made the way macOS 27 and menu bar organisers (Thaw, Ice, Bartender)
    /// expect: created once and kept for the whole run (never removed and made again), with a
    /// fixed name and accessibility identity set before it first shows, an image only (live text
    /// is drawn into the image, not set as the title), and on macOS 27 the menu opened as an
    /// "expanded interface session" so the system knows the icon has its window open.
    private func makeStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.isVisible = false
        statusItem.autosaveName = "me.tinius.portoid.menu"
        statusItem.behavior = []
        if let button = statusItem.button {
            button.setAccessibilityIdentifier("me.tinius.portoid.menu")
            button.setAccessibilityLabel("Portoid")
            button.title = ""
            button.imagePosition = .imageOnly
            button.image = Self.icon(connected: false)
            if #available(macOS 27.0, *) {
                statusItem.expandedInterfaceDelegate = self
            } else {
                button.action = #selector(togglePopover)
                button.target = self
            }
        }
        statusItem.isVisible = true
    }

    /// Where the menu hangs from: a small invisible window placed where the icon is now (or,
    /// when a menu bar organiser has it hidden or off screen, under the pointer). The menu isn't
    /// tied to the icon itself, so it stays put when the organiser moves the icon back again.
    private var anchorWindow: NSWindow?
    private func popoverAnchor() -> NSView {
        let w = anchorWindow ?? {
            let w = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
            w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = false
            w.ignoresMouseEvents = true; w.level = .statusBar
            w.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
            anchorWindow = w; return w
        }()
        var frame: NSRect
        if let b = statusItem.button, let bw = b.window,
           NSScreen.screens.contains(where: { $0.frame.insetBy(dx: 1, dy: 0).contains(bw.frame) }),
           bw.isVisible, bw.occlusionState.contains(.visible) {
            frame = bw.convertToScreen(b.convert(b.bounds, to: nil))
        } else {
            let m = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(m, $0.frame, false) } ?? NSScreen.main
            let top = screen.map { $0.visibleFrame.maxY } ?? m.y
            frame = NSRect(x: m.x - 12, y: top, width: 24, height: max(1, (screen?.frame.maxY ?? top) - top))
        }
        if frame.height < 1 { frame.size.height = 1 }
        w.setFrame(frame, display: false)
        w.orderFront(nil)
        return w.contentView!
    }

    /// Phone icon, plus the battery level (with a bolt while charging) when that's turned on.
    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let connected = device.reachable
        if let b = device.battery, Prefs.d.bool(forKey: Prefs.Key.batteryInMenuBar) {
            button.image = Self.icon(connected: connected, text: b.charging ? "\(b.level)%⚡︎" : "\(b.level)%")
            button.setAccessibilityValue("Phone battery \(b.level)%\(b.charging ? ", charging" : "")")
        } else {
            button.image = Self.icon(connected: connected)
            button.setAccessibilityValue(connected ? "Phone connected" : "Phone not connected")
        }
        button.toolTip = device.battery.map { "Phone battery \($0.level)%\($0.charging ? ", charging" : "")" }
    }

    /// The phone symbol with the battery text drawn beside it, as one template image.
    static func icon(connected: Bool, text: String) -> NSImage? {
        guard let symbol = icon(connected: connected) else { return nil }
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize - 1, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        let str = NSAttributedString(string: text, attributes: attrs)
        let ts = str.size()
        let h = max(symbol.size.height, ceil(ts.height))
        let size = NSSize(width: ceil(symbol.size.width + 3 + ts.width), height: h)
        let img = NSImage(size: size, flipped: false) { _ in
            symbol.draw(in: NSRect(x: 0, y: (h - symbol.size.height) / 2, width: symbol.size.width, height: symbol.size.height))
            str.draw(at: NSPoint(x: symbol.size.width + 3, y: (h - ts.height) / 2))
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Portoid"
        return img
    }

    static func icon(connected: Bool) -> NSImage? {
        let name = connected ? "iphone" : "iphone.slash"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Portoid")
            ?? NSImage(systemSymbolName: "iphone", accessibilityDescription: "Portoid")
        img?.isTemplate = true
        return img
    }
}

/// A global hotkey through Carbon, which needs no Accessibility permission.
final class HotKey {
    private var ref: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: @MainActor () -> Void

    init(keyCode: UInt32, modifiers: UInt32, action: @escaping @MainActor () -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, user in
            guard let user else { return noErr }
            let hk = Unmanaged<HotKey>.fromOpaque(user).takeUnretainedValue()
            DispatchQueue.main.async { MainActor.assumeIsolated { hk.action() } }
            return noErr
        }, 1, &spec, me, &handlerRef)
        let id = EventHotKeyID(signature: OSType(0x5057_4E44), id: 1)  // 'PWND'
        RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref)
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}

@available(macOS 27.0, *)
extension AppDelegate: @preconcurrency NSStatusItemExpandedInterfaceDelegate {}

// One Portoid at a time (test modes, run with --options, are the exception).
if !CommandLine.arguments.dropFirst().contains(where: { $0.hasPrefix("--") }),
   let id = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != getpid() }) {
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    // Info.plist's LSUIElement makes Portoid a menu bar app; setting the policy here, before
    // the run loop, leaves its menu bar icon with no height on macOS 27.
    app.run()
}
