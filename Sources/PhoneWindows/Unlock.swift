import Foundation
import LocalAuthentication
import Security

/// The phone's PIN, kept in the macOS Keychain and released only after Touch ID.
///
/// Preferred: a data-protection Keychain item with `.biometryCurrentSet`, so the Keychain
/// itself refuses to release it without a fingerprint, and adding a new fingerprint to the
/// Mac invalidates it. If this build isn't allowed to use that Keychain (missing
/// entitlement), it falls back to a login-Keychain item and asks for Touch ID in the app
/// before reading it, which is weaker; `mode` says which one is in use.
enum PINVault {
    enum Mode: String { case biometryBound, appGated }

    private static let service = "me.tinius.phonewindows.pin"
    private static let modeKey = "pinVaultMode"

    static var mode: Mode? {
        Prefs.d.string(forKey: modeKey).flatMap(Mode.init(rawValue:))
    }

    static func has(_ account: String) -> Bool {
        guard let mode else { return false }
        var q = base(account, mode)
        q[kSecReturnAttributes as String] = true
        let ctx = LAContext()
        ctx.interactionNotAllowed = true  // just check it exists, never prompt
        q[kSecUseAuthenticationContext as String] = ctx
        let status = SecItemCopyMatching(q as CFDictionary, nil)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    @discardableResult
    static func save(_ pin: String, account: String) -> Result<Mode, Error> {
        delete(account)
        let data = Data(pin.utf8)

        // 1) Biometry-bound item in the data-protection Keychain.
        var err: Unmanaged<CFError>?
        if let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, &err) {
            var q = base(account, .biometryBound)
            q[kSecValueData as String] = data
            q[kSecAttrAccessControl as String] = access
            let status = SecItemAdd(q as CFDictionary, nil)
            if status == errSecSuccess {
                Prefs.d.set(Mode.biometryBound.rawValue, forKey: modeKey)
                return .success(.biometryBound)
            }
            if status != errSecMissingEntitlement {
                return .failure(NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
            }
        }

        // 2) Fallback: login Keychain, gated by Touch ID in the app.
        var q = base(account, .appGated)
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else {
            return .failure(NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
        }
        Prefs.d.set(Mode.appGated.rawValue, forKey: modeKey)
        return .success(.appGated)
    }

    static func delete(_ account: String) {
        for m in [Mode.biometryBound, .appGated] {
            SecItemDelete(base(account, m) as CFDictionary)
        }
    }

    /// Asks for Touch ID, then returns the PIN. Never call on the main thread.
    static func read(_ account: String, reason: String) throws -> String {
        guard let mode else { throw NSError(domain: "PINVault", code: 1) }
        let ctx = LAContext()
        ctx.localizedReason = reason
        if mode == .appGated {
            // Nothing in the Keychain enforces Touch ID here, so ask first.
            var authErr: Error?
            let sem = DispatchSemaphore(value: 0)
            var ok = false
            ctx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { success, e in
                ok = success; authErr = e; sem.signal()
            }
            sem.wait()
            guard ok else { throw authErr ?? NSError(domain: "PINVault", code: 2) }
        }
        var q = base(account, mode)
        q[kSecReturnData as String] = true
        q[kSecUseAuthenticationContext as String] = ctx
        q[kSecUseOperationPrompt as String] = reason
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data,
              let pin = String(data: data, encoding: .utf8) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return pin
    }

    private static func base(_ account: String, _ mode: Mode) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if mode == .biometryBound { q[kSecUseDataProtectionKeychain as String] = true }
        return q
    }
}

/// Locks state and unlocking over ADB. Works even when the lock screen mirrors as black,
/// since it only injects keys.
enum PhoneUnlocker {
    /// Whether the phone's own screen (power group 0) is off or showing the always-on
    /// display, as opposed to awake. App windows' displays are separate and unaffected.
    static func mainScreenOff(_ t: Transport) async -> Bool {
        guard let adb = Tools.adb else { return false }
        let r = await run(adb, ["-s", t.serial, "shell",
            "dumpsys power | grep -A1 'Power Group powerGroupId: 0' | grep -o 'current wakefulness: [0-9]*'"], timeout: 8)
        guard let n = Int(r.out.split(separator: " ").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") else { return false }
        return n != 1   // 1 = awake
    }

    static func isLocked(_ t: Transport) async -> Bool {
        guard let adb = Tools.adb else { return false }
        let r = await run(adb, ["-s", t.serial, "shell", "dumpsys window | grep -m1 isKeyguardShowing"], timeout: 8)
        return r.out.contains("isKeyguardShowing=true")
    }

    /// Apps keep running on virtual displays behind the lock screen (tested on the Fold:
    /// locked, screen off, app drew normally). Unlocking is only needed before the first
    /// unlock after a reboot, while the user's app data is still encrypted.
    static func appsNeedUnlock(_ t: Transport) async -> Bool {
        guard let adb = Tools.adb else { return false }
        let r = await run(adb, ["-s", t.serial, "shell", "dumpsys user | grep -m1 'State:'"], timeout: 8)
        return r.ok && r.out.contains("State:") && !r.out.contains("RUNNING_UNLOCKED")
    }

    /// Turns the screen on if it's off (no PIN involved: used when the phone is already unlocked).
    static func wake(_ t: Transport) async {
        guard let adb = Tools.adb else { return }
        let r = await run(adb, ["-s", t.serial, "shell", "dumpsys power | grep -m1 mWakefulness="], timeout: 8)
        if !r.out.contains("Awake") {
            _ = await run(adb, ["-s", t.serial, "shell", "input -d 0 keyevent KEYCODE_WAKEUP"], timeout: 8)
        }
    }

    enum Outcome { case unlocked, noPIN, cancelled(String), stillLocked }

    /// Phone shell lines that type `pin` and Enter on the phone's own screen (display 0: an app
    /// window's display can hold input focus, and typing would go there) only if the system's
    /// own PIN entry has focus there right now (Portoid's phone app checks the focused window belongs to SystemUI), so
    /// a PIN never lands in an app's text box. Without that app, or with its typing service
    /// off (`requireTyping` false), the lock screen must at least be showing. Prints "pin-not-ready" when it doesn't type.
    static func guardedTyping(_ pin: String, requireTyping: Bool) -> String {
        // The phone app answers in base64: "ok" is b2s=, "off" (accessibility off) is b2Zm.
        let fallback = requireTyping ? "echo pin-not-ready"
            : "if dumpsys window | grep -q isKeyguardShowing=true; then input -d 0 text \(pin); input -d 0 keyevent KEYCODE_ENTER; else echo pin-not-ready; fi"
        return """
        r=$(am broadcast -n \(Companion.package)/.Command --es cmd pin-ready 2>/dev/null)
        case "$r" in
        *'data="b2s="'*) input -d 0 text \(pin); input -d 0 keyevent KEYCODE_ENTER ;;
        *'data="b2Zm"'*) \(fallback) ;;
        *'data="'*) echo pin-not-ready ;;
        *) \(fallback) ;;
        esac
        exit
        """
    }

    /// Touch ID → PIN from the Keychain → wake, swipe up, type, Enter.
    static func unlock(_ t: Transport, reason: String? = nil) async -> Outcome {
        guard let adb = Tools.adb else { return .stillLocked }
        guard PINVault.has(t.deviceKey) else { return .noPIN }
        let pin: String
        do {
            pin = try await Task.detached {
                try PINVault.read(t.deviceKey, reason: reason ?? "unlock your \(t.displayName)")
            }.value
        } catch {
            return .cancelled(error.localizedDescription)
        }
        guard pin.allSatisfy({ $0.isLetter || $0.isNumber }) else { return .stillLocked }

        // Screen size for the swipe.
        let size = await run(adb, ["-s", t.serial, "shell", "wm size"], timeout: 8).out
        var w = 1080, h = 2340
        if let m = size.split(separator: "\n").last?.split(separator: ":").last?
            .trimmingCharacters(in: .whitespaces).split(separator: "x"), m.count == 2 {
            w = Int(m[0]) ?? w; h = Int(m[1]) ?? h
        }
        // The PIN goes in on adb's stdin, not the command line, so it never shows up in `ps`.
        let script = """
        input -d 0 keyevent KEYCODE_WAKEUP
        sleep 0.3
        input -d 0 swipe \(w / 2) \(h * 4 / 5) \(w / 2) \(h / 4) 200
        sleep 0.5
        \(guardedTyping(pin, requireTyping: false))
        """
        _ = await runWithInput(adb, ["-s", t.serial, "shell"], input: script, timeout: 15)
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(400))
            if !(await isLocked(t)) { return .unlocked }
        }
        return .stillLocked
    }
}

/// Like `run`, but writes `input` to the command's stdin.
func runWithInput(_ path: String, _ args: [String], input: String, timeout: TimeInterval) async -> RunResult {
    await withCheckedContinuation { cont in
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            p.environment = Tools.environment
            let inPipe = Pipe(), outPipe = Pipe()
            p.standardInput = inPipe
            p.standardOutput = outPipe
            p.standardError = outPipe
            do { try p.run() } catch {
                cont.resume(returning: RunResult(status: -1, out: "", err: error.localizedDescription))
                return
            }
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            inPipe.fileHandleForWriting.write(Data(input.utf8))
            try? inPipe.fileHandleForWriting.close()
            let out = outPipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            killer.cancel()
            cont.resume(returning: RunResult(status: p.terminationStatus,
                                             out: String(decoding: out, as: UTF8.self), err: ""))
        }
    }
}
