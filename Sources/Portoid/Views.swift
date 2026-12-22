import UniformTypeIdentifiers
import ServiceManagement
import SwiftUI
import CoreImage

extension Notification.Name {
    static let popoverWillShow = Notification.Name("Portoid.popoverWillShow")
}

struct LauncherView: View {
    @ObservedObject var device: DeviceManager
    @ObservedObject private var stats = PhoneStatsMonitor.shared
    @ObservedObject var catalog: AppCatalog
    @ObservedObject var sessions: SessionManager
    let dismiss: () -> Void
    let openSettings: () -> Void
    var openDialer: () -> Void = {}

    @AppStorage(Prefs.Key.showSystem) private var showSystem = false
    @State private var query = ""
    @State private var ringing = false
    @ObservedObject private var nowPlaying = NowPlaying.shared
    @ObservedObject private var hotspot = PhoneHotspot.shared
    @ObservedObject private var tunnel = WindowTunnel.shared
    @State private var showPairing = false
    @ObservedObject private var recent = RecentFiles.shared
    @AppStorage(Prefs.Key.showRecent) private var showRecent = true
    @State private var selection = 0
    @ObservedObject private var contacts = Contacts.shared
    @ObservedObject private var shortcuts = AppShortcuts.shared
    /// The app whose shortcuts are slid out under it in the list.
    @State private var expanded: String?
    /// Tests only: start with this app's shortcuts slid out.
    var initialExpanded: String? = nil
    var initialQuery: String? = nil
    private var callsOn: Bool { Prefs.d.bool(forKey: Prefs.Key.callsOnMac) }
    /// Contacts matching the search, listed after the apps.
    private var contactHits: [Contacts.Entry] {
        guard callsOn, device.current != nil, !query.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        return Array(contacts.search(query).prefix(4))
    }
    @FocusState private var searchFocused: Bool

    @AppStorage(Prefs.Key.showFrequent) private var showFrequent = true

    private var pinnedApps: [AndroidApp] {
        catalog.pinned.compactMap { p in catalog.apps.first { $0.package == p } }
    }

    private var visibleApps: [AndroidApp] {
        catalog.apps.filter { showSystem || !$0.system || catalog.isPinned($0) }
    }

    private var frequentApps: [AndroidApp] {
        showFrequent ? catalog.frequent(among: visibleApps.filter { !$0.system }) : []
    }

    /// The flat list the arrow keys move through.
    private var results: [AndroidApp] {
        let visible = visibleApps
        let q = query.trimmingCharacters(in: .whitespaces)
        if q.isEmpty {
            let frequent = frequentApps
            let top = Set(frequent.map(\.package))
            return pinnedApps + frequent + visible.filter { !catalog.isPinned($0) && !top.contains($0.package) }
        }
        let hits = visible.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.package.localizedCaseInsensitiveContains(q)
        }
        func rank(_ a: AndroidApp) -> Int {
            if a.name.lowercased().hasPrefix(q.lowercased()) { return 0 }
            if a.name.lowercased().split(separator: " ").contains(where: { $0.hasPrefix(q.lowercased()) }) { return 1 }
            return catalog.isPinned(a) ? 2 : 3
        }
        return hits.sorted { rank($0) < rank($1) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if device.current != nil {
                // Always there while connected (a placeholder until the first reading), so
                // nothing below moves when the numbers arrive.
                PhoneStatsRow(stats: stats.stats)
            }
            if showPairing && device.current == nil {
                PairingView { showPairing = false; reload(force: true) }
                Divider()
            }
            Divider()
            if bluetoothOnly {
                bluetoothPanel
            } else {
                searchField
                if let msg = sessions.error ?? catalog.error {
                    banner(msg)
                }
                appList
            }
            Divider()
            footer
        }
        .frame(width: 360, height: bluetoothOnly ? nil : 600)
        .onAppear { menuOpened(); if let initialExpanded { expanded = initialExpanded }; if let initialQuery { query = initialQuery } }   // the first open (later ones come by notification)
        .onReceive(NotificationCenter.default.publisher(for: .popoverWillShow)) { _ in menuOpened() }
        // Opened before the phone connected (just after launch): load once it does.
        .onChange(of: device.current?.serial) { _, serial in if serial != nil { loadPhoneData() } }
        .onChange(of: query) { selection = 0 }
    }

    private func menuOpened() {
        query = ""
        expanded = nil
        selection = 0
        searchFocused = true
        loadPhoneData()
    }

    private func loadPhoneData() {
        guard let t = device.current else {
            Task {
                await tunnel.check()
                if let t = tunnel.transport { catalog.showCached(for: t) }
            }
            return
        }
        Task { await MenuData.refresh(t, catalog: catalog) }
    }

    // MARK: Pieces

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "iphone")
                .font(.title2)
                .foregroundStyle(device.current == nil ? .secondary : .primary)
            VStack(alignment: .leading, spacing: 1) {
                switch device.status {
                case .connected(let t):
                    if device.phones.count > 1 {
                        Menu(t.displayName) {
                            ForEach(device.phones, id: \.serial) { p in
                                Button(p.displayName) { device.choose(p); reload() }
                            }
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                    } else {
                        Text(t.displayName).font(.headline)
                    }
                    HStack(spacing: 4) {
                        Circle().fill(.green).frame(width: 6, height: 6)
                        if device.locked {
                            Image(systemName: "lock.fill")
                            Text("Locked ·")
                        }
                        if let b = device.battery {
                            Image(systemName: b.symbol)
                            Text("\(b.level)%\(b.charging ? " charging" : "")\(b.chargeText.map { " \($0)" } ?? "") ·")
                                .help(b.chargeDetail ?? "")
                        }
                        Text(t.kind == .usb ? "USB" : "Wi-Fi")
                            .help(t.serial)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                case _ where device.current == nil && BluetoothLink.shared.connected:
                    Text(BluetoothLink.shared.phoneName ?? Prefs.lastPhoneName ?? "Phone").font(.headline)
                    HStack(spacing: 4) {
                        Circle().fill(overTunnel ? .green : .blue).frame(width: 6, height: 6)
                        if let b = device.battery {
                            Image(systemName: b.symbol)
                            Text("\(b.level)%\(b.charging ? " charging" : "") ·")
                        }
                        Text(!overTunnel ? "Bluetooth" : hotspot.macOnHotspot ? "Hotspot" : "Wi-Fi")
                            .help(overTunnel ? "Wireless debugging is off, so apps open over Portoid’s own encrypted connection. File drops, call audio and recent photos need Wireless debugging or USB." : "Over Bluetooth: notifications and replies, incoming-call alerts with answer and decline, and media controls. Apps and call audio on the Mac need Wi-Fi or USB.")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                case .searching, .idle:
                    Text("Looking for phone…").font(.headline)
                    ProgressView().controlSize(.small)
                case .problem(let msg):
                    Text(device.needsPairing ? "Pairing needed" : "Not connected").font(.headline)
                    Text(msg).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if device.current == nil {
                        Button(showPairing ? "Hide pairing code" : "Pair with QR code…") { showPairing.toggle() }
                            .controlSize(.small)
                    }
                }
            }
            Spacer()
            if device.locked, let t = device.current {
                Button {
                    Task {
                        switch await PhoneUnlocker.unlock(t) {
                        case .unlocked: device.locked = false
                        case .noPIN: sessions.error = "Save the phone’s PIN in Settings to unlock it from the Mac."
                        case .cancelled: break
                        case .stillLocked: sessions.error = "Couldn’t unlock the phone. Check the PIN saved in Settings."
                        }
                    }
                } label: { Image(systemName: "lock.open") }
                    .buttonStyle(.borderless)
                    .help("Unlock the phone with Touch ID")
            }
            if !bluetoothOnly {
                Button { reload(force: true) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Reconnect and refresh the app list")
            }
            if Prefs.d.bool(forKey: Prefs.Key.callsOnMac), !bluetoothOnly, !overTunnel {
                Button(action: openDialer) { Image(systemName: "phone") }
                    .buttonStyle(.borderless)
                    .help("Make a call")
            }
            Button(action: openSettings) { Image(systemName: "gearshape") }
                .buttonStyle(.borderless)
                .help("Settings")
        }
        .padding(12)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(callsOn ? "Search apps and contacts" : "Search apps", text: $query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit { launchSelected() }
                .onKeyPress(.downArrow) { move(1); return .handled }
                .onKeyPress(.upArrow) { move(-1); return .handled }
                // → slides out the selected app's shortcuts, ← tucks them back (only with no search
                // text being edited, so the arrows still move the cursor while typing).
                .onKeyPress(.rightArrow) {
                    guard query.isEmpty, results.indices.contains(selection),
                          !shortcuts.items(for: results[selection].package).isEmpty else { return .ignored }
                    if expanded != results[selection].package { toggleShortcuts(results[selection]) }
                    return .handled
                }
                .onKeyPress(.leftArrow) {
                    guard query.isEmpty, expanded != nil else { return .ignored }
                    withAnimation(.snappy(duration: 0.22)) { expanded = nil }
                    return .handled
                }
                .onExitCommand(perform: dismiss)
            if catalog.loading { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func banner(_ msg: String) -> some View {
        HStack(alignment: .top) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(msg).font(.caption).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button { sessions.error = nil } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
        }
        .padding(8)
        .background(.orange.opacity(0.12))
    }

    private var openWindows: some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionTitle("Open windows")
            ForEach(sessions.sessions) { s in
                HStack {
                    AppIcon(name: s.app.name, package: s.app.package, size: 22)
                    Text(s.app.name)
                    if s.audio { Image(systemName: "speaker.wave.2.fill").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Button { sessions.close(s) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                        .help("Close window")
                }
                .padding(.horizontal, 12).padding(.vertical, 3)
                .contentShape(Rectangle())
                .onTapGesture { sessions.focus(s); dismiss() }
            }
            Divider().padding(.top, 4)
        }
    }

    /// Open windows, now playing, recent contacts and photos: above the apps, in the scroll.
    /// Only the Bluetooth link reaches the phone: no app list (windows need Wi-Fi or USB).
    private var bluetoothOnly: Bool { device.current == nil && BluetoothLink.shared.connected && !overTunnel }

    /// No debugging, but the phone is on the same network (often its own hotspot): apps open
    /// through WindowTunnel, from the list saved last time.
    private var overTunnel: Bool { device.current == nil && tunnel.transport != nil && !catalog.apps.isEmpty }

    private var bluetoothPanel: some View {
        VStack(spacing: 0) {
            if nowPlaying.active {
                NowPlayingStrip()
                Divider()
            }
            Text("Over Bluetooth: notifications, call alerts (answer, decline, mute) and media controls. Apps and call audio on the Mac need Wi-Fi or USB.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 8)
        }
    }

    @ViewBuilder private var strips: some View {
        VStack(spacing: 0) {
            if !sessions.sessions.isEmpty { openWindows }
            if query.isEmpty, device.reachable, nowPlaying.active {
                NowPlayingStrip()
                Divider()
            }
            if callsOn, query.isEmpty, device.current != nil {
                RecentContactsStrip(call: { call($0) }, message: { message($0) })
            }
            if showRecent, query.isEmpty, let t = device.current, !recent.items.isEmpty {
                RecentStrip(recent: recent, transport: t)
            }
        }
    }

    private func toTop(_ proxy: ScrollViewProxy) {
        for delay in [0.0, 0.15, 0.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { proxy.scrollTo("top", anchor: .top) }
        }
    }

    private var appList: some View {
        let items = results
        let pinnedCount = query.isEmpty ? pinnedApps.count : 0
        let frequentCount = query.isEmpty ? frequentApps.count : 0
        return ScrollViewReader { proxy in
            ScrollView {
                // Scrolls away with the list, so the apps get the whole menu once you scroll.
                strips.id("top")
                LazyVStack(alignment: .leading, spacing: 0) {
                    if items.isEmpty && contactHits.isEmpty {
                        Text(emptyText).foregroundStyle(.secondary).padding(20)
                    }
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, app in
                        if query.isEmpty && i == 0 && pinnedCount > 0 { sectionTitle("Pinned") }
                        if query.isEmpty && i == pinnedCount && frequentCount > 0 { sectionTitle("Frequent") }
                        if query.isEmpty && i == pinnedCount + frequentCount { sectionTitle(showSystem ? "All apps" : "Apps") }
                        let items = overTunnel ? [] : shortcuts.items(for: app.package)
                        AppRow(app: app,
                               selected: i == selection,
                               pinned: catalog.isPinned(app),
                               open: sessions.session(for: app) != nil,
                               shortcuts: items.isEmpty ? nil : expanded == app.package,
                               toggle: { toggleShortcuts(app) })
                            .id(app.id)
                            .onTapGesture { launch(app) }
                            .contextMenu { menu(for: app) }
                        if expanded == app.package {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(items) { item in
                                    ShortcutRow(item: item).onTapGesture { launchShortcut(item, of: app) }
                                }
                            }
                            .padding(.bottom, 4)
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    let people = contactHits
                    if !people.isEmpty { sectionTitle("Contacts") }
                    ForEach(Array(people.enumerated()), id: \.element.id) { j, e in
                        ContactRow(entry: e, selected: items.count + j == selection)
                            .id(e.id)
                            .onTapGesture { call(e.number) }
                            .contextMenu {
                                Button("Call") { call(e.number) }
                                Button("Message") { message(e.number) }
                                Button("Copy Number") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(e.number, forType: .string)
                                }
                            }
                    }
                }
                .padding(.bottom, 6)
            }
            .onChange(of: selection) {
                if selection == 0 { proxy.scrollTo("top", anchor: .top) }   // back up, strips showing
                else if items.indices.contains(selection) { proxy.scrollTo(items[selection].id) }
            }
            // Each open starts at the top (again once the menu has laid out and the strips filled in).
            .defaultScrollAnchor(.top)
            .onReceive(NotificationCenter.default.publisher(for: .popoverWillShow)) { _ in toTop(proxy) }
            .onAppear { toTop(proxy) }
        }
    }

    private var emptyText: String {
        if catalog.loading { return "Loading apps…" }
        if device.current == nil { return "Connect the phone to see its apps." }
        return query.isEmpty ? "No apps." : "No matches."
    }

    @ViewBuilder private func menu(for app: AndroidApp) -> some View {
        Button("Open") { launch(app) }
        Button("Open with Sound") { launch(app, audio: true) }
        Button("Restart App in New Window") { launch(app, restart: true) }
        Divider()
        Button(catalog.isPinned(app) ? "Unpin" : "Pin") { catalog.togglePin(app) }
        if UserDefaults.standard.bool(forKey: Prefs.Key.underTitlebar) {
            Toggle("Title Bar Above App", isOn: Binding(get: { catalog.barAbove.contains(app.package) },
                                                        set: { _ in catalog.toggleBarAbove(app) }))
        }
        Button("Copy Package Name") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(app.package, forType: .string)
        }
    }

    private var footer: some View {
        HStack {
            if !bluetoothOnly {
                Toggle("System apps", isOn: $showSystem).toggleStyle(.checkbox).font(.caption)
            }
            Spacer()
            if !bluetoothOnly {
                Text("\(catalog.apps.count) apps").font(.caption).foregroundStyle(.secondary)
            }
            if device.current != nil {
                ForEach(SpecialWindow.allCases, id: \.self) { w in
                    Button { openSpecial(w) } label: { Image(systemName: w.symbol) }
                        .buttonStyle(.borderless).font(.caption)
                        .help(w == .phoneScreen ? "Phone screen: the whole phone in a window"
                                                : "Phone camera: see the phone’s camera in a window")
                }
            }
            if device.current != nil || hotspot.available {
                Button { hotspot.toggle(device: device.current) } label: {
                    Image(systemName: hotspot.busy ? "ellipsis" : (hotspot.joined ? "personalhotspot.slash" : "personalhotspot"))
                }
                .buttonStyle(.borderless).font(.caption).disabled(hotspot.busy)
                .help(hotspot.status ?? (hotspot.joined ? "Turn off the phone’s hotspot"
                                                        : "Connect the Mac to the internet through the phone’s hotspot"))
            }
            if device.current != nil || BluetoothRequest.ready {
                Button { dismiss(); ShareWiFi.share(to: device.current) } label: { Image(systemName: "wifi") }
                    .buttonStyle(.borderless).font(.caption)
                    .help(device.current == nil ? "Share this Mac’s Wi-Fi network with your phone over Bluetooth"
                                                : "Share this Mac’s Wi-Fi network with \(device.current!.displayName)")
            }
            if device.reachable {
                let t = device.current
                Button {
                    ringing.toggle()
                    let stop = !ringing
                    Task {
                        let r = await Companion.ring(t, stop: stop)
                        if !r.ok { ringing = false }
                        // It stops by itself after 30 s.
                        if !stop { try? await Task.sleep(for: .seconds(30)); ringing = false }
                    }
                } label: {
                    Image(systemName: ringing ? "speaker.slash.fill" : "bell.and.waves.left.and.right")
                }
                .buttonStyle(.borderless).font(.caption)
                .help(ringing ? "Stop ringing" : "Ring \(t?.displayName ?? "the phone") (even on silent)")
            }
            Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.borderless).font(.caption)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func sectionTitle(_ s: String) -> some View {
        Text(s.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 2)
    }

    // MARK: Actions

    private func toggleShortcuts(_ app: AndroidApp) {
        withAnimation(.snappy(duration: 0.22)) { expanded = expanded == app.package ? nil : app.package }
    }

    private func launchShortcut(_ item: AppShortcuts.Item, of app: AndroidApp) {
        guard let t = device.current else { sessions.error = "No phone connected."; return }
        dismiss()
        catalog.recordLaunch(app)
        Task { await sessions.openShortcut(item, of: app, on: t, device: device) }
    }

    private func move(_ delta: Int) {
        let n = results.count + contactHits.count
        guard n > 0 else { return }
        selection = min(max(selection + delta, 0), n - 1)
    }

    private func launchSelected() {
        let r = results
        if r.indices.contains(selection) { launch(r[selection]); return }
        let c = contactHits
        if c.indices.contains(selection - r.count) { call(c[selection - r.count].number) }
    }

    private func call(_ number: String) {
        dismiss()
        CallCenter.shared.dial(number)
    }

    private func message(_ number: String) {
        guard let t = device.current else { return }
        dismiss()
        Task { await sessions.message(number, on: t, device: device) }
    }

    private func openSpecial(_ w: SpecialWindow) {
        guard let t = device.current else {
            sessions.error = "No phone connected."
            return
        }
        dismiss()
        Task { await sessions.open(w, on: t, device: device) }
    }

        private func launch(_ app: AndroidApp, audio: Bool = false, restart: Bool = false) {
        guard let t = device.current ?? tunnel.transport else {
            sessions.error = "No phone connected."
            return
        }
        dismiss()
        catalog.recordLaunch(app)
        Task { await sessions.openUnlocking(app, on: t, device: device, forceAudio: audio, restart: restart) }
    }

    private func reload(force: Bool = false) {
        Task {
            await device.refresh()
            if let t = device.current {
                if force { await catalog.refresh(t) } else { await catalog.ensureLoaded(for: t) }
                if showRecent { await RecentFiles.shared.refresh(t, force: force) }
                if callsOn {
                    await Contacts.shared.refresh(t)
                    await RecentContacts.shared.refresh(t)
                }
                await IconStore.shared.sync(t, packages: catalog.apps.map(\.package), force: force)
            }
        }
    }
}

/// "Recent on phone": newest photos, videos and downloads. Click saves to Downloads;
/// drag a fetched file out to Finder or any app; right-click for more.
struct RecentStrip: View {
    @ObservedObject var recent: RecentFiles
    let transport: Transport

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("RECENT ON PHONE").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if let m = recent.message { Text(m).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
            }
            .padding(.horizontal, 12).padding(.top, 6)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(recent.items) { f in tile(f) }
                }
                .padding(.horizontal, 12)
            }
            .frame(height: 64)
            Divider().padding(.top, 4)
        }
    }

    @ViewBuilder private func tile(_ f: PhoneFile) -> some View {
        let img = recent.thumbnail(f)
        let base = ZStack {
            RoundedRectangle(cornerRadius: 8).fill(.quaternary)
            if let img {
                Image(nsImage: img).resizable()
                    .aspectRatio(contentMode: f.isImage || f.isVideo ? .fill : .fit)
                    .padding(f.isImage || f.isVideo ? 0 : 10)
            } else {
                Image(systemName: f.isVideo ? "video" : "photo").foregroundStyle(.secondary)
            }
            if f.isVideo {
                Image(systemName: "play.circle.fill").font(.title3)
                    .foregroundStyle(.white).shadow(radius: 2)
            }
            if recent.fetching.contains(f.key) { ProgressView().controlSize(.small) }
        }
        .frame(width: 60, height: 60)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .help("\(f.name) · \(ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file))\nDrag into any app, or click to save to Downloads.")
        .onTapGesture { Task { await recent.saveToDownloads(f, transport) } }
        .contextMenu {
            Button("Save to Downloads") { Task { await recent.saveToDownloads(f, transport) } }
            Button("Open") { Task { await recent.open(f, transport) } }
        }
        base.onDrag { dragItem(f) }
    }

    /// The file itself (Finder, Mail, Messages) plus its typed contents (apps that take an
    /// image, not a path). Not on the Mac yet: copied from the phone when it's dropped.
    private func dragItem(_ f: PhoneFile) -> NSItemProvider {
        if let u = recent.local[f.key], FileManager.default.fileExists(atPath: u.path),
           let p = NSItemProvider(contentsOf: u) {
            p.suggestedName = f.name
            return p
        }
        let p = NSItemProvider()
        p.suggestedName = f.name
        let type = UTType(filenameExtension: f.ext) ?? .data
        p.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { done in
            Task { @MainActor in
                if let u = await recent.fetch(f, transport) { done(u, false, nil) }
                else { done(nil, false, CocoaError(.fileReadUnknown)) }
            }
            return nil
        }
        return p
    }
}

struct AppRow: View {
    let app: AndroidApp
    let selected: Bool
    let pinned: Bool
    let open: Bool
    /// nil: the app has no shortcuts; otherwise whether they're slid out.
    var shortcuts: Bool? = nil
    var toggle: () -> Void = {}
    @State private var hover = false

    var body: some View {
        HStack(spacing: 8) {
            AppIcon(name: app.name, package: app.package)
            Text(app.name).lineLimit(1)
            Spacer()
            if open { Image(systemName: "macwindow").foregroundStyle(.secondary).help("Open") }
            if pinned { Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary) }
            if let shortcuts {
                Button(action: toggle) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(shortcuts ? 90 : 0))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .opacity(shortcuts || hover || selected ? 1 : 0)
                .help(shortcuts ? "Hide shortcuts" : "Shortcuts")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .help(app.package)
        .background(RoundedRectangle(cornerRadius: 6)
            .fill(selected ? Color.accentColor.opacity(0.25) : hover ? Color.primary.opacity(0.06) : .clear)
            .padding(.horizontal, 4))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

/// One of an app's shortcuts, slid out under it in the menu.
struct ShortcutRow: View {
    let item: AppShortcuts.Item
    @State private var hover = false

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let icon = item.icon {
                    Image(nsImage: icon).resizable().interpolation(.high)
                } else {
                    Image(systemName: "arrow.up.forward.app").resizable().scaledToFit().foregroundStyle(.secondary)
                }
            }
            .frame(width: 18, height: 18)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            Text(item.label).font(.callout).lineLimit(1)
            Spacer()
        }
        .padding(.leading, 48).padding(.trailing, 12).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6)
            .fill(hover ? Color.primary.opacity(0.06) : .clear)
            .padding(.leading, 40).padding(.trailing, 4))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

struct AppIcon: View {
    let name: String
    var package: String = ""
    var size: CGFloat = 28
    @ObservedObject private var icons = IconStore.shared

    @ViewBuilder var body: some View {
        let _ = icons.generation
        if let special = SpecialWindow(package: package) {
            Image(nsImage: special.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        } else if let img = icons.image(for: package) {
            Image(nsImage: img)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        let hue = Double(abs(name.hashValueStable) % 360) / 360
        return Text(String(name.prefix(1)).uppercased())
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size - 4, height: size - 4)
            .background(Circle().fill(Color(hue: hue, saturation: 0.5, brightness: 0.75)))
            .frame(width: size, height: size)
    }
}

extension String {
    /// Same value on every launch (unlike hashValue), so icon colours stay put.
    var hashValueStable: Int {
        unicodeScalars.reduce(5381) { ($0 &* 33) &+ Int($1.value) }
    }
}

// MARK: Settings

struct PINSection: View {
    @ObservedObject var device: DeviceManager
    @AppStorage(Prefs.Key.unlockOnRequest) private var onRequest = true
    @State private var pin = ""
    @State private var message = ""
    @State private var saved = false

    private var account: String { device.current?.deviceKey ?? Prefs.preferredDevice }

    var body: some View {
        Section("Unlock") {
            if saved {
                HStack {
                    Label("PIN saved, released only with Touch ID", systemImage: "touchid")
                    Spacer()
                    Button("Remove") { PINVault.delete(account); refresh(); message = "" }
                }
            } else {
                HStack {
                    SecureField("Phone PIN", text: $pin)
                    Button("Save") { save() }.disabled(pin.count < 4 || account.isEmpty)
                }
            }
            Toggle("Answer fingerprint prompts in windows with Touch ID", isOn: $onRequest)
                .disabled(!saved)
            Text(message.isEmpty ? "Apps run in their windows while the phone stays locked. The PIN is used by the Unlock button, after the phone restarts (apps can’t start before the first unlock), and to answer fingerprint prompts from apps in windows. Each use asks for Touch ID. Anyone who can use your Mac and your fingerprint can unlock the phone." : message)
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear(perform: refresh)
    }

    private func refresh() { saved = !account.isEmpty && PINVault.has(account) }

    private func save() {
        guard pin.allSatisfy({ $0.isLetter || $0.isNumber }) else {
            message = "Only letters and digits are supported."
            return
        }
        switch PINVault.save(pin, account: account) {
        case .success(.biometryBound):
            message = "Saved. The Keychain releases it only after Touch ID; adding a fingerprint to this Mac erases it."
        case .success(.appGated):
            message = "Saved in the login Keychain. This build can’t use the Touch ID–bound Keychain, so the app asks for Touch ID before reading it."
        case .failure(let e):
            message = "Couldn’t save: \(e.localizedDescription)"
        }
        pin = ""
        refresh()
    }
}

struct SettingsView: View {
    @ObservedObject var device: DeviceManager
    @AppStorage(Prefs.Key.displaySize) private var size = "1080x1920"
    @AppStorage(Prefs.Key.flexDisplay) private var flex = false
    @AppStorage(Prefs.Key.hideDecorations) private var hideDecorations = true
    @AppStorage(Prefs.Key.imeLocal) private var imeLocal = true
    @AppStorage(Prefs.Key.keepOnClose) private var keepOnClose = false
    @AppStorage(Prefs.Key.audio) private var audio = AudioMode.off.rawValue
    @AppStorage(Prefs.Key.bitrate) private var bitrate = "8M"
    @AppStorage(Prefs.Key.codec) private var codec = "h264"
    @AppStorage(Prefs.Key.smoothMotion) private var smoothMotion = true
    @AppStorage(Prefs.Key.underTitlebar) private var underTitlebar = true
    @AppStorage(Prefs.Key.turnScreenOff) private var screenOff = false
    @AppStorage(Prefs.Key.extraArgs) private var extra = ""
    @AppStorage(Prefs.Key.hotkey) private var hotkey = true
    @AppStorage(Prefs.Key.showFrequent) private var showFrequentApps = true
    @AppStorage(Prefs.Key.batteryInMenuBar) private var batteryInMenuBar = true
    @AppStorage(Prefs.Key.batteryAlerts) private var batteryAlerts = true
    @AppStorage(Prefs.Key.lastAddress) private var address = ""
    @AppStorage(Prefs.Key.quality) private var quality = Quality.balanced.rawValue
    @AppStorage(Prefs.Key.forwardNotifications) private var forward = true
    @AppStorage(Prefs.Key.includeSilent) private var includeSilent = false
    @AppStorage(Prefs.Key.engine) private var engine = "native"
    @AppStorage(Prefs.Key.shareClipboard) private var shareClipboard = true
    @AppStorage(Prefs.Key.showRecent) private var showRecentFiles = true
    @AppStorage(Prefs.Key.finderSidebar) private var finderSidebar = true
    @AppStorage(Prefs.Key.quickReply) private var quickReply = true
    @AppStorage(Prefs.Key.callsOnMac) private var callsOnMac = true
    @AppStorage(Prefs.Key.callAudioOnMac) private var callAudioOnMac = true
    @AppStorage(Prefs.Key.copyCodes) private var copyCodes = false
    @AppStorage(Prefs.Key.phoneMediaKeys) private var phoneMediaKeys = true
    @AppStorage(Prefs.Key.hotspotBluetooth) private var hotspotBluetooth = true
    @AppStorage(WalkAwayLock.enabledKey) private var walkAway = false
    @AppStorage(WalkAwayLock.thresholdKey) private var walkAwayThreshold = -75
    @AppStorage(WalkAwayLock.delayKey) private var walkAwayDelay = 8.0
    @ObservedObject private var walkAwayLock = WalkAwayLock.shared
    @AppStorage(Prefs.Key.spotlightApps) private var spotlightApps = true
    @State private var loginItem = SMAppService.mainApp.status == .enabled


    var initialTab = 0
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            Form {
                Section("Menu bar") {
                    Toggle("⌥Space opens the launcher", isOn: $hotkey)
                    Toggle("Show frequently used apps", isOn: $showFrequentApps)
                    Toggle("Show recent phone files", isOn: $showRecentFiles)
                    Toggle("Show phone battery in the menu bar", isOn: $batteryInMenuBar)
                    Toggle("Notify when the phone battery is low", isOn: $batteryAlerts)
                }
                Section("Mac") {
                    Toggle("Show phone apps in Spotlight", isOn: $spotlightApps)
                    Toggle("Show the phone in Finder’s sidebar", isOn: $finderSidebar)
                        .onChange(of: finderSidebar) {
                            if finderSidebar { FinderSidebar.update(device.current) } else { FinderSidebar.removeAll() }
                        }
                    Toggle("Open at login", isOn: $loginItem)
                        .onChange(of: loginItem) {
                            do {
                                if loginItem { try SMAppService.mainApp.register() }
                                else { try SMAppService.mainApp.unregister() }
                            } catch {
                                loginItem = SMAppService.mainApp.status == .enabled
                                if loginItem { UserDefaults.standard.set(Bundle.main.bundlePath, forKey: "loginItemPath") }
                            }
                        }
                }
                Section("Connection") {
                    TextField("Saved address", text: $address, prompt: Text("192.168.1.20:5555"))
                    Text("Used when the phone can’t be found by name on the network. Updated automatically after each connection.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("General", systemImage: "gearshape") }.tag(0)

            Form {
                Section {
                    Picker("Quality", selection: $quality) {
                        ForEach(Quality.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
                    }
                    if quality == Quality.custom.rawValue {
                        TextField("Display size", text: $size, prompt: Text("phone’s size"))
                        TextField("Bit rate", text: $bitrate, prompt: Text("8M"))
                    }
                    Picker("Motion", selection: $smoothMotion) {
                        Text("Smooth (up to 50 ms delay)").tag(true)
                        Text("Lowest delay").tag(false)
                    }
                    Picker("Sound on Mac", selection: $audio) {
                        ForEach(AudioMode.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
                    }
                } footer: {
                    Text("Windows use the phone’s own density (its Display size setting); many apps cut their text short at any other.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Resize the phone’s display with the window", isOn: $flex)
                    Toggle("Show the app under the title bar", isOn: $underTitlebar)
                    Toggle("Show the phone’s on-screen keyboard", isOn: $imeLocal)
                    Toggle("Keep the app running on the phone when its window closes", isOn: $keepOnClose)
                    Toggle("Turn the phone’s screen off while a window is open", isOn: $screenOff)
                } footer: {
                    Text("Changes apply to windows opened after this.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Advanced") {
                    Picker("Window", selection: $engine) {
                        Text("Portoid (Swift + Metal)").tag("native")
                        Text("scrcpy").tag("scrcpy")
                    }
                    Picker("Codec", selection: $codec) {
                        Text("H.264").tag("h264")
                        Text("H.265").tag("h265")
                        Text("AV1").tag("av1")
                    }
                    Toggle("Hide the phone’s launcher decorations", isOn: $hideDecorations)
                    TextField("Extra scrcpy options", text: $extra, prompt: Text("e.g. --keyboard=uhid"))
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Windows", systemImage: "macwindow") }.tag(1)

            Form {
                Section {
                    Toggle("Show phone notifications on the Mac", isOn: $forward)
                    Toggle("Include silent and low-priority ones", isOn: $includeSilent).disabled(!forward)
                    Toggle("Reply and use their buttons from the Mac", isOn: $quickReply).disabled(!forward)
                    Toggle("Copy verification codes automatically", isOn: $copyCodes).disabled(!forward)
                } footer: {
                    Text("Click one to open its app in a window. Ongoing ones (music, uploads) are skipped, and ones with a one-time code always get a Copy button.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Phone calls on the Mac", isOn: $callsOnMac)
                        .onChange(of: callsOnMac) { _, _ in
                            if let t = device.current { Task { await Companion.setCalls(t) } }
                        }
                    Toggle("Talk through the Mac", isOn: $callAudioOnMac).disabled(!callsOnMac)
                    Button("Use Portoid for phone links…") {
                        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: "tel") { _ in }
                    }
                    .disabled(!callsOnMac)
                } header: { Text("Calls and messages") } footer: {
                    Text("Answer, place and switch calls between Mac and phone from a panel on the Mac. Messages is in the app list like any other app.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Media") {
                    Toggle("Media keys control the phone while it plays", isOn: $phoneMediaKeys)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Notifications", systemImage: "bell.badge") }.tag(2)

            Form {
                Section {
                    Toggle("Share the clipboard with the phone", isOn: $shareClipboard)
                        .onChange(of: shareClipboard) { Task { @MainActor in ClipboardSync.shared.update(device.current) } }
                } header: { Text("Clipboard") } footer: {
                    Text("Text you copy on one is ready to paste on the other. Passwords from password managers stay on the Mac; the phone only shares while it’s unlocked.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Turn on the phone’s hotspot over Bluetooth", isOn: $hotspotBluetooth)
                } header: { Text("Hotspot") } footer: {
                    Text("Lets the hotspot button work when the Mac has no network. Needs the phone connected once after each restart.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Lock the Mac when the phone walks away", isOn: $walkAway)
                    if walkAway {
                        LabeledContent("Now", value: walkAwayLock.state)
                        Picker("Lock when the phone is", selection: $walkAwayThreshold) {
                            Text("A few steps away").tag(-65)
                            Text("Across the room").tag(-75)
                            Text("In the next room").tag(-85)
                        }
                        Picker("After", selection: $walkAwayDelay) {
                            Text("5 seconds").tag(5.0)
                            Text("8 seconds").tag(8.0)
                            Text("15 seconds").tag(15.0)
                            Text("30 seconds").tag(30.0)
                        }
                    }
                } header: { Text("Walk-away lock") } footer: {
                    Text("Uses the phone’s Bluetooth signal, checked with a code only your phone can make. It locks only after the phone has been near since you last unlocked, so it won’t lock you out when you work without it. Turning Bluetooth off on the phone counts as walking away.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Files") {
                    Text("Drop files on an app’s window to share them with that app, like attaching a PDF in Messages; drop them on the phone screen window to save them to Download. Drag recent photos out of the menu into any Mac app; the whole phone is in Finder’s sidebar.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }.tag(3)

            Form {
                PINSection(device: device)
            }
            .formStyle(.grouped)
            .tabItem { Label("Unlock", systemImage: "touchid") }.tag(4)
        }
        .onAppear { tab = initialTab }
        .padding(.top, 8)
        .frame(width: 500, height: 560)
    }
}


/// Shows a QR code for Wireless debugging → "Pair device with QR code".
struct PairingView: View {
    // One pairing at a time, owned by the app: it keeps going when the menu closes (you're
    // over at the phone), and reopening the menu shows the same code.
    @ObservedObject private var pairing = QRPairing.shared
    let onPaired: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            if let img = QRCode.image(pairing.qrText, size: 180) {
                Image(nsImage: img).interpolation(.none)
                    .frame(width: 180, height: 180)
                    .padding(8).background(.white, in: RoundedRectangle(cornerRadius: 8))
            }
            Group {
                switch pairing.state {
                case .waiting:
                    Text("On the phone: Developer options → Wireless debugging → Pair device with QR code, then scan this.")
                case .pairing:
                    HStack { ProgressView().controlSize(.small); Text("Pairing…") }
                case .done:
                    Text("Paired. Connecting…")
                case .failed(let msg):
                    VStack {
                        Text(msg)
                        Button("Try again") { pairing.start(onPaired: onPaired) }.controlSize(.small)
                    }
                }
            }
            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .onAppear { if !pairing.isRunning { pairing.start(onPaired: onPaired) } }
    }
}

enum QRCode {
    static func image(_ text: String, size: CGFloat) -> NSImage? {
        guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        f.setValue(Data(text.utf8), forKey: "inputMessage")
        f.setValue("M", forKey: "inputCorrectionLevel")
        guard let ci = f.outputImage else { return nil }
        let scale = size / ci.extent.width
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}

/// A contact in the menu's search results.
struct ContactRow: View {
    let entry: Contacts.Entry
    let selected: Bool
    var body: some View {
        HStack(spacing: 8) {
            PersonAvatar(photo: nil, initials: String(entry.name.split(separator: " ").filter { $0.first?.isLetter == true }
                .prefix(2).compactMap(\.first)).uppercased(), size: 28)
            Text(entry.name).lineLimit(1)
            Text([entry.label, Contacts.format(entry.number)].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            Image(systemName: "phone.fill").foregroundStyle(Color.callGreen)
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .contentShape(Rectangle())
        .background(RoundedRectangle(cornerRadius: 6)
            .fill(selected ? Color.accentColor.opacity(0.25) : hover ? Color.primary.opacity(0.06) : .clear)
            .padding(.horizontal, 4))
        .onHover { hover = $0 }
    }
    @State private var hover = false
}


/// CPU, memory, storage and power draw on one line under the phone's name.
struct PhoneStatsRow: View {
    let stats: PhoneStats?

    var body: some View {
        HStack(spacing: 10) {
            if let stats { content(stats) } else {
                item("cpu", "–", help: "Phone CPU"); item("memorychip", "–", help: "Memory in use")
                item("internaldrive", "–", help: "Storage used")
            }
            Spacer(minLength: 0)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    @ViewBuilder private func content(_ stats: PhoneStats) -> some View {
            item("cpu", String(format: "%.0f%%", stats.cpu * 100),
                 help: String(format: "Phone CPU, all cores. Portoid’s share: %.0f%%.", stats.portoidCPU * 100))
            item("memorychip", "\(PhoneStats.bytes(stats.ramUsed)) of \(PhoneStats.bytes(stats.ramTotal))",
                 help: "Memory in use")
            item("internaldrive", "\(PhoneStats.bytes(stats.diskUsed)) of \(PhoneStats.bytes(stats.diskTotal))",
                 help: "Storage used")
            if let w = stats.drawWatts {
                item("bolt", String(format: "%.1f W", w), help: "Power the phone is drawing from its battery")
            }
    }

    private func item(_ symbol: String, _ text: String, help: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
            Text(text).lineLimit(1)
        }
        .help(help)
    }
}


/// Everything the menu shows about the phone, loaded when the phone connects (and refreshed,
/// throttled by each source, whenever the menu opens), so nothing pops in after opening it.
@MainActor
enum MenuData {
    static func refresh(_ t: Transport, catalog: AppCatalog) async {
        let d = Prefs.d
        await withTaskGroup(of: Void.self) { g in
            g.addTask { await catalog.ensureLoaded(for: t) }
            if d.bool(forKey: Prefs.Key.showRecent) { g.addTask { await RecentFiles.shared.refresh(t) } }
            if d.bool(forKey: Prefs.Key.showFrequent) { g.addTask { await catalog.refreshUsage(t) } }
            if d.bool(forKey: Prefs.Key.callsOnMac) {
                g.addTask { await RecentContacts.shared.refresh(t) }
                g.addTask { await Contacts.shared.refresh(t) }
            }
            g.addTask { await PhoneStatsMonitor.shared.sampleOnce(t) }
        }
        await IconStore.shared.sync(t, packages: catalog.apps.map(\.package))
        await AppShortcuts.shared.refresh(t, packages: catalog.apps.filter { !$0.system || catalog.isPinned($0) }.map(\.package))
    }
}
