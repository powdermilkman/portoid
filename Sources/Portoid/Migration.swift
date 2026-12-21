import Foundation

/// One-time move from the app's earlier identity (it used to be called PhoneWindows) to Portoid:
/// settings and window positions, logs, and the old phone app. Remove once no install predates it.
enum Migration {
    private static let legacyID = "me.tinius." + "phonewindows"
    private static let legacyName = "Phone" + "Windows"

    /// On the Mac, at launch, before anything reads the settings.
    static func runOnMac() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "migratedFromLegacyID") else { return }
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        // Settings: the app's own, and each app window's (frames saved under the old prefix).
        let prefs = home.appendingPathComponent("Library/Preferences")
        let files = (try? fm.contentsOfDirectory(atPath: prefs.path)) ?? []
        for f in files where f.hasPrefix(legacyID) && f.hasSuffix(".plist") {
            let old = String(f.dropLast(6))
            let new = "me.tinius.portoid" + old.dropFirst(legacyID.count)
            guard let keys = CFPreferencesCopyKeyList(old as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String],
                  let values = CFPreferencesCopyMultiple(keys as CFArray, old as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any]
            else { continue }
            var moved: [String: Any] = [:]
            for (k, v) in values where !k.contains(legacyID) {
                moved[k.replacingOccurrences(of: legacyName + ".", with: "Portoid.")] = v
            }
            // Keep anything the new identity already has.
            let have = (CFPreferencesCopyKeyList(new as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String]) ?? []
            for k in have { moved.removeValue(forKey: k) }
            CFPreferencesSetMultiple(moved as CFDictionary, nil, new as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            CFPreferencesAppSynchronize(new as CFString)
        }
        d.synchronize()
        // Logs.
        let oldLogs = home.appendingPathComponent("Library/Logs/" + legacyName)
        let newLogs = home.appendingPathComponent("Library/Logs/Portoid")
        if fm.fileExists(atPath: oldLogs.path) {
            if !fm.fileExists(atPath: newLogs.path) { try? fm.moveItem(at: oldLogs, to: newLogs) }
            else { try? fm.removeItem(at: oldLogs) }
        }
        // App wrappers and the old phone app's signing key: made again as needed.
        try? fm.removeItem(at: home.appendingPathComponent("Library/Caches/" + legacyID))
        try? fm.removeItem(at: home.appendingPathComponent("Library/Application Support/" + legacyName))
        d.set(true, forKey: "migratedFromLegacyID")
    }

    /// On the phone, each time it connects: the old phone app and helper, if still there.
    static func phoneCommand() -> String {
        "pm path \(legacyID).companion >/dev/null 2>&1 && pm uninstall \(legacyID).companion >/dev/null 2>&1; "
            + "C=\(legacyID).Daem; pkill -f \"${C}on serve\" 2>/dev/null; true"
    }
}
