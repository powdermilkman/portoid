import PortoidTunnel
import AVFoundation
import Foundation

/// `PortoidViewer --call-audio`: a phone call's sound on the Mac, both ways, no window.
/// - The other person: scrcpy's server captures the call downlink (only their side, so you
///   don't hear yourself) and streams raw 48 kHz stereo PCM; played here.
/// - You: the Mac's microphone, 48 kHz mono PCM, goes to a helper on the phone (CallMic) that
///   plays it to the telephony output, which Android mixes into the call. The launcher mutes the
///   phone's own mic while this runs.
/// One AVAudioEngine with Apple's voice processing does both, so its echo canceller keeps the
/// other person's voice (from the Mac's speakers) out of the mic.
final class CallAudioBridge {
    let opts: ViewerOptions
    var session: ServerSession!
    var engine = AVAudioEngine()
    private var source: AVAudioSourceNode!
    private var mic: Process?
    private var micSock: TCPSocket?
    private var micPort: UInt16?
    private let sendQueue = DispatchQueue(label: "callaudio.mic")
    private var converter: AVAudioConverter?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true)!

    // Downlink ring buffer (interleaved stereo s16), like AudioPlayer.
    private var ring = [Int16](repeating: 0, count: 48_000 * 2)
    private var readPos = 0, writePos = 0, count = 0
    private var primed = false
    private let lock = NSLock()
    private static let target = 48 * 2 * 60
    private static let maxQueued = 48 * 2 * 200
    private var downBytes = 0, upBytes = 0
    private var micMuted = false   // "mute"/"unmute" on stdin from the launcher

    init(_ o: ViewerOptions) {
        var o = o
        o.video = false
        o.audio = true
        o.audioSource = "voice-call-downlink"
        opts = o
    }

    func log(_ m: String) { FileHandle.standardError.write("[call-audio] \(m)\n".data(using: .utf8)!) }

    func start() {
        session = ServerSession(opts)
        DispatchQueue.global(qos: .userInitiated).async {
            do { _ = try self.session.start() } catch {
                self.log("ERROR: \(error)")
                exit(1)
            }
            self.startMicHelper()
            Thread.detachNewThread { self.readCommands() }
            DispatchQueue.main.async { self.startEngine() }
            DispatchQueue.global().async { self.drainControl() }
            DispatchQueue.main.async {
                Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                    guard let self else { return }
                    self.log("down \(self.downBytes / 1000) kB, up \(self.upBytes / 1000) kB")
                }
            }
            self.readDownlink()
            self.log("phone closed the call audio")
            self.stop()
            exit(0)
        }
    }

    func stop() {
        voiceIO?.stop()
        engine.stop()
        micSock?.close()
        mic?.terminate()
        if let p = micPort {
            _ = session.shell(opts.adb, ["-s", opts.serial, "forward", "--remove", "tcp:\(p)"])
        }
        session?.stop()
    }

    private func readCommands() {
        while let line = readLine() {
            switch line.trimmingCharacters(in: .whitespaces) {
            case "mute": micMuted = true; log("mic muted")
            case "unmute": micMuted = false; log("mic on")
            default: break
            }
        }
    }

    // MARK: Phone → Mac

    private func readDownlink() {
        guard let a = session.audio, let codec = a.read(4)?.u32(0) else { return }
        guard codec == 0x0072_6177 else { log("ERROR call audio unavailable (code \(codec))"); return }
        log("hearing the call")
        while let hdr = a.read(12) {
            let size = Int(hdr.u32(8))
            guard let payload = a.read(size) else { break }
            if hdr.u64(0) & (1 << 62) == 0 { enqueue(payload); downBytes += payload.count }
        }
    }

    private func drainControl() {
        guard let c = session.control else { return }
        while c.read(1) != nil {}
    }

    private func enqueue(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.withUnsafeBytes { raw in
            for s in raw.bindMemory(to: Int16.self) {
                ring[writePos] = Int16(littleEndian: s)
                writePos = (writePos + 1) % ring.count
                if count < ring.count { count += 1 } else { readPos = (readPos + 1) % ring.count }
            }
        }
        if count > Self.maxQueued {
            let drop = (count - Self.target) & ~1
            readPos = (readPos + drop) % ring.count
            count -= drop
        }
        if !primed && count >= Self.target { primed = true }
    }

    // MARK: Audio engine (speaker + mic, echo cancelled)

    private var voiceIO: VoiceIO?

    private func startEngine() {
        // Apple's voice-processing unit, used directly: plays the call and cancels its echo
        // from the mic. (AVAudioEngine's own voice processing fails to start on macOS 26.4–27.2.)
        let io = VoiceIO(render: { [unowned self] p, frames in self.renderMono(p, frames) },
                         mic: { [unowned self] p, frames in self.sendMicSamples(p, frames) })
        if let e = io.start() {
            log("echo cancellation unavailable (\(e)); using the plain mic")
            io.stop()
            engine = AVAudioEngine()
            if !configureEngine(voiceProcessing: false, variant: 2) { log("ERROR no audio engine") }
            return
        }
        voiceIO = io
        log("audio running (echo cancellation on)")
    }

    /// Downlink (interleaved stereo s16) → mono float for the voice-processing unit.
    private func renderMono(_ p: UnsafeMutablePointer<Float>, _ frames: Int) {
        lock.lock()
        for i in 0..<frames {
            if primed && count >= 2 {
                let l = Float(ring[readPos]), r = Float(ring[(readPos + 1) % ring.count])
                p[i] = (l + r) / 65536
                readPos = (readPos + 2) % ring.count
                count -= 2
            } else {
                primed = false
                p[i] = 0
            }
        }
        lock.unlock()
    }

    /// Echo-cancelled mic, 48 kHz mono float → s16 to the phone.
    private func sendMicSamples(_ p: UnsafePointer<Float>, _ frames: Int) {
        guard let sock = micSock else { return }
        var out = [Int16](repeating: 0, count: frames)
        if !micMuted {
            for i in 0..<frames { out[i] = Int16(max(-1, min(1, p[i])) * 32767) }
        }
        let data = out.withUnsafeBufferPointer { Data(buffer: $0) }
        sendQueue.async {
            if sock.write(data) { self.upBytes += data.count }
        }
    }

    private func configureEngine(voiceProcessing: Bool, variant: Int) -> Bool {
        let input = engine.inputNode
        let output = engine.outputNode
        if voiceProcessing {
            do { try input.setVoiceProcessingEnabled(true) } catch { log("voice processing unavailable: \(error)"); return false }
        }
        let playFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        source = AVAudioSourceNode(format: playFormat) { [unowned self] _, _, frames, abl in
            let b = UnsafeMutableAudioBufferListPointer(abl)
            guard b.count >= 2, let l = b[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = b[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            self.lock.lock()
            for i in 0..<Int(frames) {
                if self.primed && self.count >= 2 {
                    l[i] = Float(self.ring[self.readPos]) / 32768
                    r[i] = Float(self.ring[(self.readPos + 1) % self.ring.count]) / 32768
                    self.readPos = (self.readPos + 2) % self.ring.count
                    self.count -= 2
                } else {
                    self.primed = false
                    l[i] = 0; r[i] = 0
                }
            }
            self.lock.unlock()
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: playFormat)

        let micFormat = input.outputFormat(forBus: 0)
        log("variant \(variant): mic \(micFormat.sampleRate) Hz \(micFormat.channelCount) ch, out \(output.inputFormat(forBus: 0).sampleRate) Hz \(output.inputFormat(forBus: 0).channelCount) ch, voice processing \(voiceProcessing)")
        // Variant 0: the mixer feeds the output in the voice processor's own format.
        // Variant 1: also route the mic into the graph (a silent mixer), as some setups need.
        engine.connect(engine.mainMixerNode, to: output, format: output.inputFormat(forBus: 0))
        if variant == 1 {
            let sink = AVAudioMixerNode()
            engine.attach(sink)
            engine.connect(input, to: sink, format: micFormat)
            engine.connect(sink, to: engine.mainMixerNode, format: nil)
            sink.outputVolume = 0
        }
        // Voice processing can report several channels; the first is the processed voice.
        let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: micFormat.sampleRate, channels: 1, interleaved: false)!
        converter = AVAudioConverter(from: mono, to: outFormat)
        input.installTap(onBus: 0, bufferSize: 960, format: micFormat) { [weak self] buf, _ in
            self?.sendMic(buf, mono: mono)
        }
        engine.prepare()
        do {
            try engine.start()
            log("engine running (echo cancellation \(voiceProcessing ? "on" : "off"))")
            return true
        } catch {
            log("variant \(variant) failed: \((error as NSError).code)")
            return false
        }
    }

    private var tapCount = 0
    private func sendMic(_ buf: AVAudioPCMBuffer, mono: AVAudioFormat) {
        tapCount += 1
        if tapCount == 1 || tapCount == 200 {
            log("mic tap #\(tapCount): \(buf.frameLength) frames, sock \(micSock != nil), converter \(converter != nil), float \(buf.floatChannelData != nil)")
        }
        guard let sock = micSock, let converter, let ch0 = buf.floatChannelData?[0] else { return }
        guard let m = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buf.frameLength) else { return }
        m.frameLength = buf.frameLength
        m.floatChannelData![0].update(from: ch0, count: Int(buf.frameLength))
        let cap = AVAudioFrameCount(Double(buf.frameLength) * 48_000 / mono.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return m
        }
        guard err == nil, out.frameLength > 0, let p = out.int16ChannelData?[0] else {
            if tapCount < 5 { log("mic convert: err \(String(describing: err)), frames \(out.frameLength)") }
            return
        }
        if micMuted { p.update(repeating: 0, count: Int(out.frameLength)) }
        let data = Data(bytes: p, count: Int(out.frameLength) * 2)
        sendQueue.async {
            if sock.write(data) { self.upBytes += data.count } else if self.upBytes == 0 { self.log("mic write failed") }
        }
    }

    // MARK: Mac mic → phone

    private func startMicHelper() {
        let jar = URL(fileURLWithPath: opts.serverJar).deletingLastPathComponent()
            .appendingPathComponent("icon-helper.jar").path
        let remote = "/data/local/tmp/portoid-helper.jar"
        _ = session.shell(opts.adb, ["-s", opts.serial, "push", jar, remote])
        let name = "portoid_callmic_\(getpid())"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: opts.adb)
        p.arguments = ["-s", opts.serial, "shell", "CLASSPATH=\(remote) app_process / me.tinius.portoid.CallMic \(name)"]
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        let ready = DispatchSemaphore(value: 0)
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let text = String(decoding: d, as: UTF8.self)
            self?.log("mic helper: " + text.trimmingCharacters(in: .whitespacesAndNewlines))
            if text.contains("ready") { ready.signal() }
        }
        do { try p.run() } catch { log("ERROR mic helper: \(error)"); return }
        mic = p
        guard ready.wait(timeout: .now() + 10) == .success else { log("ERROR mic helper didn’t start"); return }
        let fwd = session.shell(opts.adb, ["-s", opts.serial, "forward", "tcp:0", "localabstract:\(name)"])
        guard let port = UInt16(fwd.out.trimmingCharacters(in: .whitespacesAndNewlines)),
              let sock = TCPSocket.connect(port: port) else { log("ERROR mic forward: \(fwd.out)"); return }
        micPort = port
        micSock = sock
        log("sending the mic")
    }
}
