import AppKit
import CoreSpotlight
import UniformTypeIdentifiers

/// The phone's apps in macOS Spotlight: ⌘Space, "Signal", Return opens Signal in a window.
///
/// Each app the launcher lists is a CoreSpotlight item (identifier = package, domain "apps").
/// Picking one makes macOS hand Portoid an NSUserActivity of type CSSearchableItemActionType
/// (see AppDelegate.application(_:continue:restorationHandler:)). Items stay while the phone is
/// away, so a search still finds them and opening one reconnects first.
@MainActor
enum SpotlightApps {
    static let domain = "apps"
    private static let indexedKey = "spotlightIndexed"   // packages currently in the index
    private static var signature: String?                 // what was last indexed, this run
    private static var index: CSSearchableIndex { .default() }

    /// The apps Spotlight should offer: the same ones the launcher lists.
    static func visible(_ catalog: AppCatalog) -> [AndroidApp] {
        let showSystem = Prefs.d.bool(forKey: Prefs.Key.showSystem)
        return catalog.apps.filter { showSystem || !$0.system || catalog.isPinned($0) }
    }

    /// Index the catalog (or remove everything when the setting is off). Cheap to call often:
    /// nothing is sent unless the apps, the phone's name or the icons changed.
    static func update(catalog: AppCatalog, phone: Transport?) {
        guard Prefs.d.bool(forKey: Prefs.Key.spotlightApps) else {
            if signature != "off" { removeAll() }
            return
        }
        // Without a phone (or before its list loads) keep what's indexed.
        guard let phone, !catalog.apps.isEmpty else { return }
        let apps = visible(catalog)
        let icons = IconStore.shared
        let sig = phone.deviceKey + "|" + phone.displayName + "|" + apps.map {
            $0.package + "=" + $0.name + (icons.url(for: $0.package) != nil ? "+" : "")
        }.joined(separator: ",")
        guard sig != signature else { return }
        signature = sig

        let phoneName = phone.displayName
        let entries = apps.map { PortoidIntentHooks.App(package: $0.package, name: $0.name, phone: phoneName,
                                                        icon: icons.url(for: $0.package)) }
        PortoidIntentHooks.apps = { entries }
        let now = Set(apps.map(\.package))
        let gone = Set(Prefs.d.stringArray(forKey: indexedKey) ?? []).subtracting(now)
        Prefs.d.set(Array(now).sorted(), forKey: indexedKey)
        let idx = index
        Task {
            // Items from the old CSSearchableItem indexing (not shown on macOS 27).
            try? await idx.deleteSearchableItems(withDomainIdentifiers: [domain])
            guard #available(macOS 15.0, *) else { return }
            do {
                if !gone.isEmpty { try await idx.deleteAppEntities(identifiedBy: Array(gone), ofType: PhoneAppEntity.self) }
                try await idx.indexAppEntities(entries.map(PhoneAppEntity.init))
            } catch {
                await MainActor.run { signature = nil }   // try again on the next poll
            }
        }
    }

    static func removeAll() {
        signature = "off"
        Prefs.d.removeObject(forKey: indexedKey)
        let idx = index
        Task {
            try? await idx.deleteSearchableItems(withDomainIdentifiers: [domain])
            if #available(macOS 15.0, *) { try? await idx.deleteAppEntities(ofType: PhoneAppEntity.self) }
        }
    }

    /// The package in a Spotlight selection, if the activity is one.
    static func package(from activity: NSUserActivity) -> String? {
        guard activity.activityType == CSSearchableItemActionType else { return nil }
        return activity.userInfo?[CSSearchableItemActivityIdentifier] as? String
    }
}

/// portoid:// links, for Shortcuts, Raycast, Alfred and the like:
///   portoid://open/<package>         e.g. portoid://open/org.thoughtcrime.securesms
///   portoid://open/<app name>        e.g. portoid://open/Signal (exact name, any case)
///   portoid://open?package=<package>
/// and, from the Share menu's extension (not for outside use):
///   portoid://send/<id>              sends what's waiting in the app group's Outbox/<id>/
enum PortoidURL {
    static let scheme = "portoid"

    /// What to open: a package name or an app name, or nil if the link isn't an open link.
    static func target(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == scheme, url.host?.lowercased() == "open" else { return nil }
        if let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "package" || $0.name == "app" })?.value, !q.isEmpty {
            return q
        }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let t = path.removingPercentEncoding ?? path
        return t.isEmpty ? nil : t
    }

    /// The outbox folder a Share menu send names, or nil if the link isn't a send link.
    static func sendID(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == scheme, url.host?.lowercased() == "send" else { return nil }
        let id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return UUID(uuidString: id) != nil ? id : nil
    }
}
