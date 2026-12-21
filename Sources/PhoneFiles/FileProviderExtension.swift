import FileProvider
import Foundation
import OSLog
import UniformTypeIdentifiers

/// The phone's internal storage in Finder (sidebar → Locations). Sandboxed; reaches the
/// phone through the Mac's adb server on 127.0.0.1:5037. Item identifiers are paths on the
/// phone; the root is /storage/emulated/0 (what /sdcard points to).
enum Shared {
    static let group = Bundle.main.object(forInfoDictionaryKey: "PortoidAppGroup") as? String ?? ""   // <Team ID>.me.tinius.phonewindows, set by build.sh
    static let root = "/storage/emulated/0"
    static var defaults: UserDefaults { UserDefaults(suiteName: group) ?? .standard }

    /// Debug log in the shared container (the extension is sandboxed):
    /// ~/Library/Group Containers/<Team ID>.me.tinius.phonewindows/finder-extension.log
    static let logger = Logger(subsystem: "me.tinius.phonewindows.files", category: "finder")
    static func log(_ s: String) {
        logger.notice("\(s, privacy: .public)")
        guard let dir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return }
        let url = dir.appendingPathComponent("finder-extension.log")
        let line = "\(Date()) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }
    /// The launcher writes the current adb serial for each phone (domain id = device key).
    static func serial(for domain: NSFileProviderDomain) -> String? {
        defaults.string(forKey: "serial." + domain.identifier.rawValue)
    }
}

final class PhoneItem: NSObject, NSFileProviderItem {
    let path: String
    let entry: RemoteEntry

    init(path: String, entry: RemoteEntry) {
        self.path = path
        self.entry = entry
    }

    static func identifier(for path: String) -> NSFileProviderItemIdentifier {
        path == Shared.root ? .rootContainer : NSFileProviderItemIdentifier(path)
    }
    static func path(for id: NSFileProviderItemIdentifier) -> String {
        id == .rootContainer ? Shared.root : id.rawValue
    }

    var itemIdentifier: NSFileProviderItemIdentifier { Self.identifier(for: path) }
    var parentItemIdentifier: NSFileProviderItemIdentifier {
        path == Shared.root ? .rootContainer : Self.identifier(for: (path as NSString).deletingLastPathComponent)
    }
    var filename: String { path == Shared.root ? "Internal storage" : (path as NSString).lastPathComponent }
    var contentType: UTType {
        if entry.isDirectory { return .folder }
        return UTType(filenameExtension: (path as NSString).pathExtension) ?? .data
    }
    var documentSize: NSNumber? { entry.isDirectory ? nil : NSNumber(value: entry.size) }
    var contentModificationDate: Date? { Date(timeIntervalSince1970: TimeInterval(entry.mtime)) }
    var creationDate: Date? { contentModificationDate }
    var capabilities: NSFileProviderItemCapabilities {
        entry.isDirectory
            ? [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems, .allowsRenaming,
               .allowsReparenting, .allowsDeleting]
            : [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting]
    }
    var itemVersion: NSFileProviderItemVersion {
        let v = Data("\(entry.mtime)-\(entry.size)".utf8)
        return NSFileProviderItemVersion(contentVersion: v, metadataVersion: v)
    }
}

@objc(FileProviderExtension)
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension {
    let domain: NSFileProviderDomain
    let queue = DispatchQueue(label: "phonefiles", qos: .userInitiated, attributes: .concurrent)
    lazy var manager = NSFileProviderManager(for: domain)

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        super.init()
    }

    func invalidate() {}

    // MARK: Helpers

    func serial() throws -> String {
        guard let s = Shared.serial(for: domain) else { throw NSFileProviderError(.serverUnreachable) }
        return s
    }

    /// adb failures surface in Finder as "server unreachable" (phone not connected).
    static func mapped(_ error: Error) -> Error {
        if error is NSFileProviderError { return error }
        let text = "\(error)"
        if text.contains("No such file") || text.contains("does not exist") {
            return NSFileProviderError(.noSuchItem)
        }
        if text.contains("adb server") || text.contains("not found") || text.contains("offline")
            || text.contains("connection closed") || text.contains("device") {
            return NSFileProviderError(.serverUnreachable)
        }
        return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                       userInfo: [NSLocalizedDescriptionKey: text])
    }

    func item(at path: String) throws -> PhoneItem {
        let sync = try ADB.sync(try serial())
        guard let e = try sync.stat(path) else { throw NSFileProviderError(.noSuchItem) }
        return PhoneItem(path: path, entry: e)
    }

    private func run<T>(_ progress: Progress, _ work: @escaping () throws -> T,
                        done: @escaping (Result<T, Error>) -> Void) {
        queue.async {
            do { done(.success(try work())) } catch { done(.failure(Self.mapped(error))) }
            progress.completedUnitCount = progress.totalUnitCount
        }
    }

    // MARK: NSFileProviderReplicatedExtension

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        if identifier == .trashContainer || identifier == .workingSet {
            completionHandler(nil, NSFileProviderError(.noSuchItem))
            return progress
        }
        run(progress, { try self.item(at: PhoneItem.path(for: identifier)) }) {
            switch $0 {
            case .success(let i): completionHandler(i, nil)
            case .failure(let e): completionHandler(nil, e)
            }
        }
        return progress
    }

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let path = PhoneItem.path(for: itemIdentifier)
        let progress = Progress(totalUnitCount: 100)
        run(progress, { () -> (URL, PhoneItem) in
            let item = try self.item(at: path)
            guard let manager = self.manager else { throw NSFileProviderError(.providerNotFound) }
            let tmp = try manager.temporaryDirectoryURL().appendingPathComponent(UUID().uuidString)
            let total = max(Int64(item.entry.size), 1)
            try ADB.sync(try self.serial()).recv(path, to: tmp) { got in
                progress.completedUnitCount = min(99, got * 100 / total)
            }
            return (tmp, item)
        }) {
            switch $0 {
            case .success(let (url, item)): completionHandler(url, item, nil)
            case .failure(let e): completionHandler(nil, nil, e)
            }
        }
        return progress
    }

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
                    options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let parent = PhoneItem.path(for: itemTemplate.parentItemIdentifier)
        let path = (parent as NSString).appendingPathComponent(itemTemplate.filename)
        let isFolder = itemTemplate.contentType == .folder
        run(progress, { () -> PhoneItem in
            let serial = try self.serial()
            if isFolder {
                try ADB.shell(serial, "mkdir -p " + ADB.quote(path))
            } else if let url {
                let size = max((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 1, 1)
                try ADB.sync(serial).sendFile(url, to: path) { sent in
                    progress.completedUnitCount = min(99, sent * 100 / Int64(size))
                }
            } else {
                try ADB.shell(serial, "touch " + ADB.quote(path))
            }
            Self.scan(serial, path)
            return try self.item(at: path)
        }) {
            switch $0 {
            case .success(let i): completionHandler(i, [], false, nil)
            case .failure(let e): completionHandler(nil, [], false, e)
            }
        }
        return progress
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion,
                    changedFields: NSFileProviderItemFields, contents newContents: URL?,
                    options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let oldPath = PhoneItem.path(for: item.itemIdentifier)
        run(progress, { () -> PhoneItem in
            let serial = try self.serial()
            var path = oldPath
            if changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier) {
                let parent = PhoneItem.path(for: item.parentItemIdentifier)
                path = (parent as NSString).appendingPathComponent(item.filename)
                if path != oldPath {
                    let out = try ADB.shell(serial, "mv -n \(ADB.quote(oldPath)) \(ADB.quote(path)) && echo ok")
                    guard out.contains("ok") else { throw ADBError("Couldn’t move: \(out)") }
                }
            }
            if changedFields.contains(.contents), let newContents {
                try ADB.sync(serial).sendFile(newContents, to: path)
            }
            Self.scan(serial, path)
            return try self.item(at: path)
        }) {
            switch $0 {
            case .success(let i): completionHandler(i, [], false, nil)
            case .failure(let e): completionHandler(nil, [], false, e)
            }
        }
        return progress
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let path = PhoneItem.path(for: identifier)
        guard path != Shared.root, path.hasPrefix(Shared.root + "/") else {
            completionHandler(NSFileProviderError(.deletionRejected))
            return progress
        }
        run(progress, {
            let serial = try self.serial()
            let out = try ADB.shell(serial, "rm -rf \(ADB.quote(path)) && echo ok")
            guard out.contains("ok") else { throw ADBError("Couldn’t delete: \(out)") }
            Self.scan(serial, path)
        }) {
            if case .failure(let e) = $0 { completionHandler(e) } else { completionHandler(nil) }
        }
        return progress
    }

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier,
                    request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        if containerItemIdentifier == .workingSet { return WorkingSetEnumerator(ext: self) }
        if containerItemIdentifier == .trashContainer { return EmptyEnumerator() }
        return FolderEnumerator(ext: self, path: PhoneItem.path(for: containerItemIdentifier))
    }

    /// Tell the phone's media index about a change, so Gallery and other apps see it.
    static func scan(_ serial: String, _ path: String) {
        _ = try? ADB.shell(serial, "am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d "
                           + ADB.quote("file://" + path) + " >/dev/null 2>&1")
    }
}

// MARK: Enumerators

final class FolderEnumerator: NSObject, NSFileProviderEnumerator {
    let ext: FileProviderExtension
    let path: String
    init(ext: FileProviderExtension, path: String) { self.ext = ext; self.path = path }
    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        ext.queue.async {
            do {
                let items = try Listing.items(in: self.path, serial: try self.ext.serial())
                Listing.remember(self.path, items)
                observer.didEnumerate(items)
                observer.finishEnumerating(upTo: nil)
            } catch {
                observer.finishEnumeratingWithError(FileProviderExtension.mapped(error))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(Listing.anchor())
    }
}

/// Changes on the phone: re-list every folder Finder has opened and report differences.
/// The launcher signals this every poll while the phone is connected.
final class WorkingSetEnumerator: NSObject, NSFileProviderEnumerator {
    let ext: FileProviderExtension
    init(ext: FileProviderExtension) { self.ext = ext }
    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        observer.finishEnumerating(upTo: nil)
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        ext.queue.async {
            guard let serial = try? self.ext.serial() else {
                observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
                return
            }
            var updated: [NSFileProviderItem] = []
            var deleted: [NSFileProviderItemIdentifier] = []
            // The top folder always, so Finder recovers even if every earlier listing was lost
            // (a failed first listing, or the extension's memory reset).
            var folders = Set(Listing.knownFolders())
            folders.insert(Shared.root)
            for folder in folders {
                let known = Listing.isKnown(folder)
                let before = Listing.snapshot(folder)
                guard let now = try? Listing.items(in: folder, serial: serial) else {
                    // Folder gone: everything that was in it.
                    if (try? ADB.sync(serial).stat(folder)) == nil {
                        deleted += before.keys.map { NSFileProviderItemIdentifier($0) }
                        Listing.forget(folder)
                    }
                    continue
                }
                let nowVersions = Dictionary(now.map { ($0.path, Listing.version($0)) }, uniquingKeysWith: { a, _ in a })
                // Not seen before: report all of it, since Finder may hold an empty or stale copy.
                for item in now where !known || before[item.path] != Listing.version(item) { updated.append(item) }
                for gone in before.keys where nowVersions[gone] == nil {
                    deleted.append(NSFileProviderItemIdentifier(gone))
                }
                Listing.remember(folder, now)
            }
            if !updated.isEmpty { observer.didUpdate(updated) }
            if !deleted.isEmpty { observer.didDeleteItems(withIdentifiers: deleted) }
            observer.finishEnumeratingChanges(upTo: Listing.anchor(), moreComing: false)
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(Listing.anchor())
    }
}

final class EmptyEnumerator: NSObject, NSFileProviderEnumerator {
    func invalidate() {}
    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        observer.finishEnumerating(upTo: nil)
    }
}

/// Folder listings Finder has seen (path → item versions), kept in the extension's
/// container so changes can be found after the extension restarts.
enum Listing {
    private static let lock = NSLock()
    private static var cache: [String: [String: String]] = load()
    private static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("listings.plist")
    }

    static func items(in path: String, serial: String) throws -> [PhoneItem] {
        try ADB.sync(serial).list(path)
            .filter { $0.isDirectory || $0.isFile }
            .map { PhoneItem(path: (path as NSString).appendingPathComponent($0.name), entry: $0) }
    }

    static func version(_ i: PhoneItem) -> String { "\(i.entry.mtime)-\(i.entry.size)-\(i.entry.mode)" }

    static func remember(_ folder: String, _ items: [PhoneItem]) {
        lock.lock(); defer { lock.unlock() }
        cache[folder] = Dictionary(items.map { ($0.path, version($0)) }, uniquingKeysWith: { a, _ in a })
        save()
    }
    static func forget(_ folder: String) {
        lock.lock(); defer { lock.unlock() }
        cache[folder] = nil
        save()
    }
    static func snapshot(_ folder: String) -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        return cache[folder] ?? [:]
    }
    static func isKnown(_ folder: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cache[folder] != nil
    }
    static func knownFolders() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return Array(cache.keys)
    }
    static func anchor() -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data("\(Date().timeIntervalSince1970)".utf8))
    }

    private static func load() -> [String: [String: String]] {
        guard let d = try? Data(contentsOf: fileURL),
              let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: [String: String]]
        else { return [:] }
        return p
    }
    private static func save() {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? PropertyListSerialization.data(fromPropertyList: cache, format: .binary, options: 0) {
            try? d.write(to: fileURL)
        }
    }
}
