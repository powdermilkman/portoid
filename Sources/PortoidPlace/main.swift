import FileProvider
import Foundation

// Portoid's Finder helper. It holds the Finder extension (PhoneFiles.appex), because Finder labels a
// File Provider location with the *file name of the app that contains the extension*. Portoid copies
// this app to ~/Library/Application Support/Portoid/Places/<phone name>.app, so the sidebar shows
// just the phone's name.
//
// Background-only; started by Portoid and lives as long as it does. Commands arrive on stdin, one
// per line, tab-separated:
//   add <domain id> <display name>   register the phone with Finder
//   signal <domain id>               ask the extension to look for changes on the phone
//   remove                           take every location out of Finder
// When stdin closes (Portoid quit or crashed) it removes its locations and exits, so the phone
// never stays in Finder without Portoid.

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PhoneWindows/finder.log")
func log(_ s: String) {
    let line = "\(Date()) [helper] \(s)\n"
    try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
    else { try? line.write(to: logURL, atomically: true, encoding: .utf8) }
}

func domain(_ id: String, _ name: String) -> NSFileProviderDomain {
    NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(id), displayName: name)
}

var names: [String: String] = [:]   // domain id → display name, for signalling

/// Everything in the location is a copy of what's on the phone (edits go to the phone as they
/// happen), so local copies are removed too; keeping them leaves a dated folder behind.
func removeAll(_ done: @escaping () -> Void) {
    NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
        let group = DispatchGroup()
        for d in domains {
            group.enter()
            NSFileProviderManager.remove(d, mode: .removeAll) { _, error in
                if let error { log("remove \(d.identifier.rawValue) failed: \(error)") }
                group.leave()
            }
        }
        group.notify(queue: .main) { names.removeAll(); done() }
    }
}

func handle(_ line: String) {
    let p = line.components(separatedBy: "\t")
    switch p.first {
    case "add" where p.count >= 3:
        let (id, name) = (p[1], p[2])
        names[id] = name
        NSFileProviderManager.add(domain(id, name)) { error in
            if let error { log("add \(id) failed: \(error)") } else { log("location \(id) ready") }
        }
    case "signal" where p.count >= 2:
        guard let name = names[p[1]] else { return }
        NSFileProviderManager(for: domain(p[1], name))?.signalEnumerator(for: .workingSet) { _ in }
    case "remove":
        removeAll { log("locations removed") }
    default:
        log("unknown command: \(line)")
    }
}

log("started as \(Bundle.main.bundleURL.lastPathComponent)")
Thread {
    while let line = readLine() {
        DispatchQueue.main.async { handle(line) }
    }
    // Portoid is gone: leave Finder clean, then exit (at most 5 s).
    DispatchQueue.main.async {
        removeAll { log("Portoid quit; locations removed"); exit(0) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { exit(0) }
    }
}.start()
dispatchMain()
