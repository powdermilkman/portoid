import Foundation

/// Text Android's key injection can't type (emoji, most non-Latin letters) goes to the
/// Portoid phone app's typing service instead, through one long-lived `adb shell`, so each
/// insert costs one broadcast rather than a new adb connection.
final class UnicodeTyper {
    private let adb: String
    private var serial: String
    private var shell: Process?
    private var input: FileHandle?
    private let queue = DispatchQueue(label: "portoid.typer")
    /// Inserts sent and not yet answered; while any are, all typing goes this way so it stays in order.
    private(set) var pending = 0
    /// Called (on the main queue) with text the typing service couldn't place, to try key injection.
    var fallback: ((String) -> Void)?
    var log: ((String) -> Void)?
    private var waiting: [String] = []

    init(adb: String, serial: String) { self.adb = adb; self.serial = serial }

    func retarget(_ serial: String) {
        queue.async { if serial != self.serial { self.serial = serial; self.close() } }
    }

    static func needsService(_ s: String) -> Bool {
        !s.unicodeScalars.allSatisfy { $0.isASCII }
    }

    func type(_ text: String, display: Int) {
        DispatchQueue.main.async { self.pending += 1 }
        queue.async {
            if self.shell?.isRunning != true { self.open() }
            guard let input = self.input else {
                DispatchQueue.main.async { self.pending -= 1; self.fallback?(text) }
                return
            }
            self.waiting.append(text)
            let b64 = Data(text.utf8).base64EncodedString()
            let cmd = "am broadcast -n me.tinius.phonewindows.companion/.Command --es cmd type --es text64 \(b64) --ei display \(display) 2>/dev/null | grep -o 'data=\"[^\"]*\"' || echo 'data=\"ZmFpbA==\"'\n"
            input.write(Data(cmd.utf8))
        }
    }

    private func open() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = ["-s", serial, "shell"]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        var buffer = ""
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }   // end of stream: don't spin
            guard let self, let s = String(data: d, encoding: .utf8) else { return }
            buffer += s
            while let nl = buffer.firstIndex(of: "\n") {
                let line = String(buffer[..<nl]); buffer = String(buffer[buffer.index(after: nl)...])
                guard let r = line.range(of: "data=\"") else { continue }
                // The phone app answers in base64 ("ok" → "b2s=").
                let raw = String(line[r.upperBound...].prefix { $0 != "\"" })
                let result = Data(base64Encoded: raw).flatMap { String(data: $0, encoding: .utf8) } ?? raw
                self.queue.async {
                    let text = self.waiting.isEmpty ? nil : self.waiting.removeFirst()
                    DispatchQueue.main.async {
                        self.pending -= 1
                        if result != "ok" {
                            self.log?("typing service: \(result)")
                            if let text { self.fallback?(text) }
                        }
                    }
                }
            }
        }
        p.terminationHandler = { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                let lost = self.waiting; self.waiting = []
                self.shell = nil; self.input = nil
                DispatchQueue.main.async { for t in lost { self.pending -= 1; self.fallback?(t) } }
            }
        }
        do { try p.run() } catch { log?("couldn't start adb shell for typing"); return }
        shell = p
        input = inPipe.fileHandleForWriting
    }

    private func close() {
        shell?.terminate()
        shell = nil; input = nil
    }

    func stop() { queue.sync { close() } }
}
