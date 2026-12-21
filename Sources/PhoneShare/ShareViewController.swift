import AppKit
import UniformTypeIdentifiers

/// "Send to Phone" in the Share menu (Finder, Safari, Photos, any app's Share button).
///
/// App extensions are sandboxed, so this one can't run adb. It hands what was shared to Portoid
/// instead: files are copied into the app group's container under Outbox/<id>/ with a
/// manifest.json beside them, then portoid://send/<id> wakes Portoid (launching it if needed),
/// which sends them and deletes the folder. See SendToPhone.sendOutbox in the app.
@objc(ShareViewController)
final class ShareViewController: NSViewController {
    static let group = Bundle.main.object(forInfoDictionaryKey: "PortoidAppGroup") as? String ?? ""   // <Team ID>.me.tinius.phonewindows, set by build.sh
    private var started = false

    /// Nothing to show: the request is handled as soon as it arrives.
    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        preferredContentSize = NSSize(width: 1, height: 1)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        guard !started, let context = extensionContext else { return }
        started = true
        let items = context.inputItems.compactMap { $0 as? NSExtensionItem }
        Task { @MainActor in
            do {
                try await Self.handOff(items)
                context.completeRequest(returningItems: nil)
            } catch {
                context.cancelRequest(withError: error)
            }
        }
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ s: String) { errorDescription = s }
    }

    /// Same shape as the app's OutboxManifest.
    struct Manifest: Codable {
        var kind: String          // files | url | text
        var items: [String]       // file names in the folder, links, or text
        var title: String?
    }

    @MainActor
    static func handOff(_ items: [NSExtensionItem]) async throws {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw Failure("Portoid’s shared folder isn’t available.")
        }
        let id = UUID().uuidString
        let dir = container.appendingPathComponent("Outbox", isDirectory: true).appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var files: [String] = [], links: [String] = [], texts: [String] = []
        var title: String?
        for item in items {
            if title == nil, let t = item.attributedContentText?.string.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                title = t
            }
            for provider in item.attachments ?? [] {
                if let url = await fileOrLink(provider) {
                    if url.isFileURL {
                        if let name = copy(url, into: dir) { files.append(name) }
                    } else {
                        links.append(url.absoluteString)
                    }
                } else if let name = await copyData(provider, into: dir) {
                    files.append(name)
                } else if let text = await plainText(provider), !text.isEmpty {
                    texts.append(text)
                }
            }
        }

        let manifest: Manifest
        if !files.isEmpty {
            manifest = Manifest(kind: "files", items: files)
        } else if !links.isEmpty {
            manifest = Manifest(kind: "url", items: links, title: title)
        } else if !texts.isEmpty {
            manifest = Manifest(kind: "text", items: [texts.joined(separator: "\n")])
        } else if let title {
            // Some apps share only text in the item itself (no attachments).
            manifest = Manifest(kind: "text", items: [title])
        } else {
            try? FileManager.default.removeItem(at: dir)
            throw Failure("Nothing to send.")
        }
        // The manifest goes last: its presence means the folder is complete.
        try JSONEncoder().encode(manifest).write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)

        let wake = URL(string: "portoid://send/\(id)")!
        if !NSWorkspace.shared.open(wake) {
            try? FileManager.default.removeItem(at: dir)
            throw Failure("Couldn’t reach Portoid.")
        }
    }

    /// A file (public.file-url) or a link (public.url).
    private static func fileOrLink(_ p: NSItemProvider) async -> URL? {
        for type in [UTType.fileURL, UTType.url] where p.hasItemConformingToTypeIdentifier(type.identifier) {
            guard let item = try? await p.loadItem(forTypeIdentifier: type.identifier) else { continue }
            if let url = item as? URL { return url }
            if let url = item as? NSURL { return url as URL }
            if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) { return url }
            if let s = item as? String, let url = URL(string: s) { return url }
        }
        return nil
    }

    /// Images, movies and other data with no file of their own (Photos, a picture in Safari):
    /// the provider writes a temporary file, copied out before it's removed.
    private static func copyData(_ p: NSItemProvider, into dir: URL) async -> String? {
        guard let type = p.registeredTypeIdentifiers.compactMap(UTType.init).first(where: {
            $0.conforms(to: .data) && !$0.conforms(to: .text) && !$0.conforms(to: .url)
        }) else { return nil }
        let suggestedName = p.suggestedName
        return await withCheckedContinuation { cont in
            _ = p.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                guard let url else { cont.resume(returning: nil); return }
                var name = url.lastPathComponent
                if let suggested = suggestedName, !suggested.isEmpty {
                    let ext = url.pathExtension.isEmpty ? (type.preferredFilenameExtension ?? "") : url.pathExtension
                    name = (suggested as NSString).pathExtension.isEmpty && !ext.isEmpty ? suggested + "." + ext : suggested
                }
                cont.resume(returning: copy(url, into: dir, as: name))
            }
        }
    }

    private static func plainText(_ p: NSItemProvider) async -> String? {
        guard p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
              let item = try? await p.loadItem(forTypeIdentifier: UTType.plainText.identifier) else { return nil }
        if let s = item as? String { return s }
        if let s = item as? NSAttributedString { return s.string }
        if let d = item as? Data { return String(data: d, encoding: .utf8) }
        return nil
    }

    /// Copies (APFS clones, usually) a file or folder into the outbox under a free name.
    private static func copy(_ src: URL, into dir: URL, as name: String? = nil) -> String? {
        let scoped = src.startAccessingSecurityScopedResource()
        defer { if scoped { src.stopAccessingSecurityScopedResource() } }
        var base = (name ?? src.lastPathComponent).replacingOccurrences(of: "/", with: "_")
        if base.isEmpty || base.hasPrefix(".") { base = "shared" + base }
        if base == "manifest.json" { base = "manifest 2.json" }
        let stem = (base as NSString).deletingPathExtension, ext = (base as NSString).pathExtension
        var final = base, i = 2
        while FileManager.default.fileExists(atPath: dir.appendingPathComponent(final).path) {
            final = ext.isEmpty ? "\(stem) \(i)" : "\(stem) \(i).\(ext)"
            i += 1
        }
        do {
            try FileManager.default.copyItem(at: src, to: dir.appendingPathComponent(final))
            return final
        } catch {
            return nil
        }
    }
}
