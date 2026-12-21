import Foundation

/// Finds adb and scrcpy. A menu bar app does not get the login shell's PATH,
/// so look in the usual Homebrew / SDK locations.
enum Tools {
    static let searchPaths: [String] = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/opt/homebrew/share/android-commandlinetools/platform-tools",
        NSHomeDirectory() + "/Library/Android/sdk/platform-tools",
        "/usr/bin",
        "/bin",
    ]

    static func find(_ name: String) -> String? {
        for dir in searchPaths {
            let path = dir + "/" + name
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    static let adb: String? = find("adb")
    static let scrcpy: String? = find("scrcpy")

    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = searchPaths.joined(separator: ":") + ":" + (env["PATH"] ?? "")
        // scrcpy uses $ADB if set, so it talks to the same adb we use.
        if let adb { env["ADB"] = adb }
        return env
    }

    /// Start the adb server detached from any pipe. If the daemon were forked
    /// from a call whose stdout we read, it would inherit the pipe and the
    /// read would never finish.
    /// adb's server, run by Portoid itself (`adb nodaemon server`) rather than left to fork into
    /// the background: macOS gives a detached adb no Local Network access of its own ("No route
    /// to host" on some networks), while a child of Portoid uses Portoid's. A server some earlier
    /// run left detached is replaced once. It ends with Portoid.
    nonisolated(unsafe) private static var server: Process?
    nonisolated(unsafe) private static var replacedStray = false
    private static let serverLock = NSLock()

    static func ensureAdbServer() async {
        guard let adb else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                serverLock.lock()
                defer { serverLock.unlock(); cont.resume() }
                if server?.isRunning == true { return }
                func quiet(_ args: [String]) {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: adb)
                    p.arguments = args
                    p.environment = environment
                    p.standardInput = FileHandle.nullDevice
                    p.standardOutput = FileHandle.nullDevice
                    p.standardError = FileHandle.nullDevice
                    try? p.run()
                    p.waitUntilExit()
                }
                if !replacedStray {
                    replacedStray = true
                    quiet(["kill-server"])   // a detached one from before (or another tool): ours replaces it
                }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: adb)
                p.arguments = ["nodaemon", "server"]
                p.environment = environment
                p.standardInput = FileHandle.nullDevice
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                do { try p.run() } catch { quiet(["start-server"]); return }
                server = p
                // Wait until it answers (a second or so).
                for _ in 0..<30 {
                    let fd = socket(AF_INET, SOCK_STREAM, 0)
                    var a = sockaddr_in()
                    a.sin_family = sa_family_t(AF_INET)
                    a.sin_port = UInt16(5037).bigEndian
                    a.sin_addr.s_addr = inet_addr("127.0.0.1")
                    let ok = withUnsafePointer(to: &a) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                        }
                    }
                    close(fd)
                    if ok { return }
                    if !p.isRunning {   // another server took the port meanwhile: use that one
                        server = nil; return
                    }
                    usleep(100_000)
                }
            }
        }
    }

    static func stopAdbServer() {
        serverLock.lock(); defer { serverLock.unlock() }
        server?.terminate(); server = nil
    }
}

struct RunResult {
    let status: Int32
    let out: String
    let err: String
    var ok: Bool { status == 0 }
    var combined: String { out + (err.isEmpty ? "" : "\n" + err) }
}

/// Run a command to completion off the main thread, with a timeout.
func run(_ path: String, _ args: [String], timeout: TimeInterval = 30) async -> RunResult {
    await withCheckedContinuation { cont in
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            p.environment = Tools.environment
            let out = Pipe(), err = Pipe()
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = out
            p.standardError = err
            do { try p.run() } catch {
                cont.resume(returning: RunResult(status: -1, out: "", err: error.localizedDescription))
                return
            }
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)

            var errData = Data()
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global().async {
                errData = err.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            group.wait()
            p.waitUntilExit()
            killer.cancel()
            cont.resume(returning: RunResult(
                status: p.terminationStatus,
                out: String(decoding: outData, as: UTF8.self),
                err: String(decoding: errData, as: UTF8.self)))
        }
    }
}
