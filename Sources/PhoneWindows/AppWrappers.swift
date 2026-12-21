import AppKit
import Foundation

/// Per-app launcher bundles, so each scrcpy window is its own Mac "app":
///
///   ~/Library/Caches/me.tinius.phonewindows/wrappers/<phone>/<package>.app
///     Contents/Info.plist        name, bundle id, icon
///     Contents/MacOS/scrcpy      copy of the Homebrew scrcpy binary (246 KB)
///     Contents/Resources/icon.icns
///
/// macOS takes the Dock icon and the ⌘-Tab / menu bar name from the bundle the process
/// starts from, so the window shows as "Airbnb" with Airbnb's icon from the first frame.
/// The binary still loads its libraries and scrcpy-server from Homebrew; wrappers are
/// rebuilt when scrcpy is upgraded or the icon or name changes.
@MainActor
enum AppWrappers {
    private static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("me.tinius.phonewindows/wrappers", isDirectory: true)
    }

    enum Engine { case native, scrcpy }

    /// The executable to run for this app, or nil to fall back to plain scrcpy.
    /// The bundle holds both the Swift viewer (its main executable) and a scrcpy copy.
    static func executable(for app: AndroidApp, deviceKey: String, engine: Engine) -> URL? {
        guard let scrcpy = Tools.scrcpy,
              let viewer = Bundle.main.url(forAuxiliaryExecutable: "PhoneWindowsViewer") else { return nil }
        let binary = URL(fileURLWithPath: scrcpy).resolvingSymlinksInPath()
        let iconPNG = IconStore.shared.url(for: app.package)

        let safeKey = deviceKey.replacingOccurrences(of: "/", with: "_")
        let safePackage = app.package.replacingOccurrences(of: "/", with: "_")
        let bundle = root.appendingPathComponent(safeKey, isDirectory: true)
            .appendingPathComponent(safePackage + ".app", isDirectory: true)
        let exe = bundle.appendingPathComponent("Contents/MacOS/scrcpy")
        let viewerExe = bundle.appendingPathComponent("Contents/MacOS/PhoneWindowsViewer")
        let chosen = engine == .native ? viewerExe : exe
        // Kept beside the bundle, not in it, so it doesn't break the signature.
        let stampURL = bundle.deletingLastPathComponent().appendingPathComponent(safePackage + ".stamp")

        // Rebuild when any input changes.
        let mtime = { (u: URL?) -> String in
            guard let u, let d = try? FileManager.default.attributesOfItem(atPath: u.path)[.modificationDate] as? Date
            else { return "-" }
            return String(Int(d.timeIntervalSince1970))
        }
        let stamp = [binary.path, mtime(binary), mtime(viewer), mtime(iconPNG), app.name, "v2"].joined(separator: "|")
        if (try? String(contentsOf: stampURL, encoding: .utf8)) == stamp,
           FileManager.default.isExecutableFile(atPath: chosen.path) {
            return chosen
        }

        let fm = FileManager.default
        try? fm.removeItem(at: bundle)
        do {
            try fm.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createDirectory(at: bundle.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
            try fm.copyItem(at: binary, to: exe)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
            try fm.copyItem(at: viewer, to: viewerExe)

            var hasIcon = false
            let iconImage = iconPNG.flatMap { NSImage(contentsOf: $0) } ?? SpecialWindow(package: app.package)?.icon
            if let img = iconImage, let icns = icns(from: img) {
                try icns.write(to: bundle.appendingPathComponent("Contents/Resources/icon.icns"))
                hasIcon = true
            }
            let plist: [String: Any] = [
                "CFBundleIdentifier": "me.tinius.phonewindows.app." + app.package,
                "CFBundleName": String(app.name.prefix(15)),
                "CFBundleDisplayName": app.name,
                "CFBundleExecutable": "PhoneWindowsViewer",
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "1",
                "LSMinimumSystemVersion": "14.0",
                "NSHighResolutionCapable": true,
            ].merging(hasIcon ? ["CFBundleIconFile": "icon"] : [:]) { a, _ in a }
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: bundle.appendingPathComponent("Contents/Info.plist"))

            // Ad-hoc signature sealing the plist and icon (no keychain access needed).
            let sign = Process()
            sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            sign.arguments = ["--force", "--sign", "-", bundle.path]
            sign.standardOutput = FileHandle.nullDevice
            sign.standardError = FileHandle.nullDevice
            try sign.run()
            sign.waitUntilExit()

            // Keep the wrappers out of Spotlight.
            fm.createFile(atPath: root.appendingPathComponent(".metadata_never_index").path, contents: nil)

            try stamp.write(to: stampURL, atomically: true, encoding: .utf8)
            return chosen
        } catch {
            try? fm.removeItem(at: bundle)
            return nil
        }
    }

    /// An .icns with PNG entries (128, 256, 512, 1024 px), inset like other Dock icons.
    private static func icns(from icon: NSImage) -> Data? {
        let entries: [(String, Int)] = [("ic07", 128), ("ic08", 256), ("ic09", 512), ("ic10", 1024)]
        var body = Data()
        for (type, px) in entries {
            guard let png = render(icon, px: px) else { return nil }
            body.append(contentsOf: Array(type.utf8))
            body.append(bigEndian(UInt32(png.count + 8)))
            body.append(png)
        }
        var out = Data("icns".utf8)
        out.append(bigEndian(UInt32(body.count + 8)))
        out.append(body)
        return out
    }

    private static func render(_ icon: NSImage, px: Int) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        let inset = CGFloat(px) * 0.1
        icon.draw(in: NSRect(x: inset, y: inset, width: CGFloat(px) - 2 * inset, height: CGFloat(px) - 2 * inset))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    private static func bigEndian(_ v: UInt32) -> Data {
        withUnsafeBytes(of: v.bigEndian) { Data($0) }
    }
}
