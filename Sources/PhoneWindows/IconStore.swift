import AppKit
import Foundation

/// App icons fetched from the phone, cached as PNGs on disk:
///   ~/Library/Caches/me.tinius.phonewindows/icons/<phone>/<package>.png
/// Used by the launcher and the scrcpy windows' Dock icons; meant to be reused for
/// forwarded notifications later (`url(for:)` gives a file a notification can attach).
@MainActor
final class IconStore: ObservableObject {
    static let shared = IconStore()

    /// Bumped whenever new icons land on disk, so views redraw.
    @Published private(set) var generation = 0
    @Published private(set) var syncing = false

    private var deviceKey = ""
    private let memory = NSCache<NSString, NSImage>()
    private var pushedHelperTo: String?
    private static let size = 256
    static let remoteJar = "/data/local/tmp/phonewindows-icons.jar"
    private static let remoteDir = "/data/local/tmp/phonewindows-icons"

    private static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("me.tinius.phonewindows/icons", isDirectory: true)
    }

    private func dir(for key: String) -> URL {
        let safe = key.replacingOccurrences(of: "/", with: "_")
        // v2: icons fetched at 256 px (v1 folders held 192 px ones and are refetched).
        return Self.root.appendingPathComponent(safe + "-v2", isDirectory: true)
    }

    /// A folder for scrcpy's SCRCPY_ICON_DIR: `scrcpy.png` (window and Dock icon) and
    /// `disconnected.png`. The phone's icon is full-bleed, so it's inset to sit like
    /// other Dock icons; the disconnected one is faded.
    func scrcpyIconDir(for package: String) -> URL? {
        guard let src = url(for: package), let icon = NSImage(contentsOf: src) else { return nil }
        let out = dir(for: deviceKey).appendingPathComponent("dock/" + package, isDirectory: true)
        let main = out.appendingPathComponent("scrcpy.png")
        if let a = try? FileManager.default.attributesOfItem(atPath: main.path)[.modificationDate] as? Date,
           let b = try? FileManager.default.attributesOfItem(atPath: src.path)[.modificationDate] as? Date,
           a >= b {
            return out
        }
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        guard Self.writeDockPNG(icon, alpha: 1, to: main),
              Self.writeDockPNG(icon, alpha: 0.35, to: out.appendingPathComponent("disconnected.png"))
        else { return nil }
        return out
    }

    private static func writeDockPNG(_ icon: NSImage, alpha: CGFloat, to url: URL) -> Bool {
        let px = 512
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return false }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        let inset = CGFloat(px) * 0.1  // macOS Dock icons leave about 10% margin
        icon.draw(in: NSRect(x: inset, y: inset, width: CGFloat(px) - 2 * inset, height: CGFloat(px) - 2 * inset),
                  from: .zero, operation: .sourceOver, fraction: alpha)
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }

    func use(_ t: Transport) {
        if deviceKey != t.deviceKey {
            deviceKey = t.deviceKey
            memory.removeAllObjects()
            generation += 1
        }
    }

    func url(for package: String) -> URL? {
        guard !deviceKey.isEmpty else { return nil }
        let u = dir(for: deviceKey).appendingPathComponent(package + ".png")
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    func image(for package: String) -> NSImage? {
        let key = (deviceKey + "|" + package) as NSString
        if let img = memory.object(forKey: key) { return img }
        guard let u = url(for: package), let img = NSImage(contentsOf: u) else { return nil }
        memory.setObject(img, forKey: key)
        return img
    }

    /// Puts this build's helper on the phone (once per connection), for other helper commands.
    func ensureHelper(_ t: Transport) async -> Bool {
        if pushedHelperTo == t.serial { return true }
        guard let adb = Tools.adb,
              let jar = Bundle.main.url(forResource: "icon-helper", withExtension: "jar") else { return false }
        let r = await run(adb, ["-s", t.serial, "push", jar.path, Self.remoteJar], timeout: 30)
        if r.ok { pushedHelperTo = t.serial }
        return r.ok
    }

    /// Fetch icons for packages not cached yet (all of them with `force`).
    func sync(_ t: Transport, packages: [String], force: Bool = false) async {
        use(t)
        guard !syncing, let adb = Tools.adb,
              let jar = Bundle.main.url(forResource: "icon-helper", withExtension: "jar") else { return }
        let local = dir(for: t.deviceKey)
        try? FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let missing = force ? packages : packages.filter { url(for: $0) == nil }
        guard !missing.isEmpty else { return }

        syncing = true
        defer { syncing = false }
        let s = t.serial
        if pushedHelperTo != s {
            let r = await run(adb, ["-s", s, "push", jar.path, Self.remoteJar], timeout: 30)
            guard r.ok else { return }
            pushedHelperTo = s
        }
        // Batches keep each command line short and show icons as they arrive.
        for batch in stride(from: 0, to: missing.count, by: 40).map({ Array(missing[$0..<min($0 + 40, missing.count)]) }) {
            let cmd = "rm -rf \(Self.remoteDir); CLASSPATH=\(Self.remoteJar) app_process / me.tinius.phonewindows.IconDump \(Self.remoteDir) \(Self.size) " + batch.joined(separator: " ")
            let r = await run(adb, ["-s", s, "shell", cmd], timeout: 120)
            if !r.out.contains("ok ") {
                pushedHelperTo = nil  // jar may have been cleared (reboot); push again next time
                return
            }
            _ = await run(adb, ["-s", s, "pull", Self.remoteDir + "/.", local.path], timeout: 120)
            memory.removeAllObjects()
            generation += 1
        }
        _ = await run(adb, ["-s", s, "shell", "rm -rf \(Self.remoteDir)"], timeout: 10)
    }
}
