import AVFoundation
import Foundation

/// Plays the phone's sound: raw 48 kHz 16-bit stereo PCM from the server ("raw" codec,
/// about 1.5 Mbit/s, fine on a LAN and with no decoder delay). A small ring buffer absorbs
/// Wi-Fi jitter; if it grows past ~200 ms the oldest audio is dropped to stay in sync.
final class AudioPlayer {
    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode!
    private var ring = [Int16](repeating: 0, count: 48_000 * 2)  // 1 s of stereo samples
    private var readPos = 0, writePos = 0, count = 0
    private var primed = false
    private let lock = NSLock()
    private static let target = 48 * 2 * 60    // start playing with 60 ms queued
    private static let maxQueued = 48 * 2 * 200 // drop above 200 ms

    init?() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        source = AVAudioSourceNode(format: format) { [unowned self] _, _, frames, abl in
            let buffers = UnsafeMutableAudioBufferListPointer(abl)
            guard buffers.count >= 2,
                  let l = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            self.lock.lock()
            for i in 0..<Int(frames) {
                if self.primed && self.count >= 2 {
                    l[i] = Float(self.ring[self.readPos]) / 32768
                    r[i] = Float(self.ring[(self.readPos + 1) % self.ring.count]) / 32768
                    self.readPos = (self.readPos + 2) % self.ring.count
                    self.count -= 2
                } else {
                    self.primed = false  // ran dry: wait to rebuild the cushion
                    l[i] = 0; r[i] = 0
                }
            }
            self.lock.unlock()
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        do { try engine.start() } catch { return nil }
    }

    /// Interleaved s16le stereo bytes.
    func enqueue(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for s in samples {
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

    func stop() { engine.stop() }
}
