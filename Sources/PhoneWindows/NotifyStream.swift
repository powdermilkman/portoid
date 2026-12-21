import Foundation
import Network

/// Live notification events from the companion app: `adb forward` to its shell-only abstract
/// socket, then one JSON object per line ("hello", "posted", "removed").
@MainActor
final class NotifyStream {
    private(set) var connected = false
    private var connecting = false
    private var serial: String?
    private var port: Int?
    private var conn: NWConnection?
    private var buffer = Data()
    var onEvent: (([String: Any]) -> Void)?

    func ensure(_ t: Transport) async {
        if connected && serial == t.serial { return }
        guard !connecting, let adb = Tools.adb else { return }
        connecting = true
        defer { connecting = false }
        stop()
        let r = await run(adb, ["-s", t.serial, "forward", "tcp:0", "localabstract:phonewindows-notify"], timeout: 10)
        guard let p = Int(r.out.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            NotificationForwarder.log("live stream: forward failed: \(r.combined)")
            return
        }
        serial = t.serial
        port = p
        let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(integerLiteral: UInt16(p)), using: .tcp)
        conn = c
        c.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.conn === c else { return }
                switch state {
                case .failed, .cancelled: self.dropped("connection \(state)")
                default: break
                }
            }
        }
        c.start(queue: .main)
        receive(c)
    }

    private func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self, self.conn === c else { return }
                if let data { self.consume(data) }
                if done || error != nil { self.dropped(error.map { "\($0)" } ?? "closed by phone") }
                else { self.receive(c) }
            }
        }
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            if type == "hello" {
                if !connected { NotificationForwarder.log("live stream connected") }
                connected = true
            } else {
                onEvent?(obj)
            }
        }
    }

    private func dropped(_ why: String) {
        if connected { NotificationForwarder.log("live stream dropped: \(why)") }
        stop()
    }

    func stop() {
        connected = false
        conn?.cancel()
        conn = nil
        buffer.removeAll()
        if let s = serial, let p = port, let adb = Tools.adb {
            Task.detached { _ = await run(adb, ["-s", s, "forward", "--remove", "tcp:\(p)"], timeout: 5) }
        }
        serial = nil
        port = nil
    }
}
