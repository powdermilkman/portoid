import AppIntents
import CoreSpotlight
import Foundation

// The phone's apps as App Intents entities, so Spotlight lists them: on macOS 27, items added
// with CSSearchableIndex.indexSearchableItems are stored but never shown, while IndexedEntity
// items are. Picking one runs OpenPhoneApp. This file only depends on Foundation and App
// Intents (the build compiles it alone to produce the App Intents metadata); the app plugs in
// through PortoidIntentHooks.

enum PortoidIntentHooks {
    struct App: Sendable { let package: String; let name: String; let phone: String; let icon: URL? }
    nonisolated(unsafe) static var apps: @Sendable () -> [App] = { [] }
    nonisolated(unsafe) static var open: @Sendable (String) async -> Void = { _ in }
}

@available(macOS 15.0, *)
struct PhoneAppEntity: AppEntity, IndexedEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Android App"
    static let defaultQuery = PhoneAppQuery()

    var id: String
    var name: String
    var phone: String
    var icon: URL?

    init(_ a: PortoidIntentHooks.App) {
        id = a.package; name = a.name; phone = a.phone; icon = a.icon
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "Android app on \(phone)",
                              image: icon.map { .init(url: $0) })
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let a = CSSearchableItemAttributeSet(contentType: .item)
        a.title = name
        a.displayName = name
        a.contentDescription = "Android app on \(phone)"
        a.keywords = [name, id, "Android", "Portoid", phone]
        if let icon { a.thumbnailURL = icon }
        return a
    }
}

@available(macOS 15.0, *)
struct PhoneAppQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [PhoneAppEntity] {
        PortoidIntentHooks.apps().filter { identifiers.contains($0.package) }.map(PhoneAppEntity.init)
    }

    func entities(matching string: String) async throws -> [PhoneAppEntity] {
        PortoidIntentHooks.apps().filter { $0.name.localizedCaseInsensitiveContains(string) }.map(PhoneAppEntity.init)
    }

    func suggestedEntities() async throws -> [PhoneAppEntity] {
        PortoidIntentHooks.apps().map(PhoneAppEntity.init)
    }
}

@available(macOS 15.0, *)
struct OpenPhoneApp: OpenIntent {
    static let title: LocalizedStringResource = "Open Android App"
    static let description = IntentDescription("Opens an app from your Android phone in a Portoid window.")

    @Parameter(title: "App")
    var target: PhoneAppEntity

    func perform() async throws -> some IntentResult {
        await PortoidIntentHooks.open(target.id)
        return .result()
    }
}
