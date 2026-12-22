import PortoidTunnel
import AppKit

/// `PortoidViewer --clipboard`: no window. A control-only scrcpy server session that
/// keeps the Mac and phone clipboards in step (text), started by the launcher while the
/// phone is connected. Copy on either side, paste on the other.
final class ClipboardBridge {
    let opts: ViewerOptions
    var session: ServerSession!
    let sendQueue = DispatchQueue(label: "clipboard.send")
    var lastChange = NSPasteboard.general.changeCount
    var lastText: String?
    var sequence: UInt64 = 1
    var timer: Timer?

    init(_ o: ViewerOptions) {
        var o = o
        o.video = false
        o.audio = false
        opts = o
    }

    func log(_ m: String) { FileHandle.standardError.write("[clipboard] \(m)\n".data(using: .utf8)!) }

    func start() {
        session = ServerSession(opts)
        DispatchQueue.global(qos: .utility).async {
            do { _ = try self.session.start() } catch {
                self.log("ERROR: \(error)")
                exit(1)
            }
            self.log("ready")
            // Test hook: set the phone's clipboard once and quit.
            if let t = TestEnv["PW_CLIP_TEST_SEND"] {
                _ = self.session.control?.write(Control.setClipboard(sequence: 7, text: t, paste: false))
                sleep(2)
                exit(0)
            }
            if TestEnv["PW_CLIP_TEST_GET"] != nil {
                _ = self.session.control?.write(Control.getClipboard(copyKey: 0))
            }
            DispatchQueue.main.async { self.startWatchingMac() }
            self.readPhone()
            self.log("phone closed the connection")
            exit(0)
        }
    }

    /// Phone → Mac.
    private func readPhone() {
        guard let c = session.control else { return }
        while let type = c.read(1)?.first {
            switch type {
            case 0:
                guard let len = c.read(4)?.u32(0), let d = c.read(Int(len)) else { return }
                let text = String(decoding: d, as: UTF8.self)
                DispatchQueue.main.async {
                    guard text != self.lastText else { return }
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(text, forType: .string)
                    self.lastText = text
                    self.lastChange = pb.changeCount
                    self.log("phone → Mac (\(text.count) chars)")
                }
            case 1: _ = c.read(8)
            case 2:
                guard let hdr = c.read(4) else { return }
                _ = c.read(Int(hdr.u16(2)))
            default: return
            }
        }
    }

    /// Mac → phone: NSPasteboard has no change notification, so poll its change count.
    private func startWatchingMac() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let pb = NSPasteboard.general
            guard pb.changeCount != self.lastChange else { return }
            self.lastChange = pb.changeCount
            // Skip what password managers mark as concealed/transient.
            let types = pb.types ?? []
            if types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
                || types.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType")) { return }
            guard let text = pb.string(forType: .string), text != self.lastText else { return }
            self.lastText = text
            self.sequence += 1
            let msg = Control.setClipboard(sequence: self.sequence, text: text, paste: false)
            self.sendQueue.async { _ = self.session.control?.write(msg) }
            self.log("Mac → phone (\(text.count) chars)")
        }
    }

    func stop() { session?.stop() }
}
