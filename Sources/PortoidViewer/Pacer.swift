import Foundation
import QuartzCore
import CoreVideo

/// Jitter buffer. The phone captures frames at an even pace, but Wi-Fi delivers them in clumps
/// with gaps between; drawing each the moment it arrives makes motion pulse. Frames wait here
/// and are shown on the Mac's display refresh at their capture time plus a small, adaptive
/// delay: the 90th percentile of recent delivery jitter, capped at 100 ms (so a calm network
/// adds almost nothing).
final class FramePacer {
    private struct Frame { let pts: Int64; let pb: CVPixelBuffer }
    private struct Sample { let at: Int64; let delay: Int64 }   // µs, local clock

    private let lock = NSLock()
    private var queue: [Frame] = []
    private var samples: [Sample] = []
    private var offset: Int64 = .max        // smallest (arrival - pts) seen recently: fastest delivery
    private var hold: Int64 = 0             // extra delay to absorb jitter
    private var lastRecompute: Int64 = 0
    private var latency: Int64 = -1         // playout delay actually used; eases toward offset + hold

    /// Set by the window's "Motion" preference (µs); 0 turns the hold off.
    var maxHold: Int64 = 50_000
    static let window: Int64 = 3_000_000

    static func now() -> Int64 { Int64(CACurrentMediaTime() * 1_000_000) }

    /// Any thread: a decoded frame with the phone's capture time (µs).
    func push(_ pb: CVPixelBuffer, pts: Int64) {
        let t = Self.now()
        lock.lock(); defer { lock.unlock() }
        // A new encoder on the phone (the camera turning, a resize) can restart or jump its
        // clock: start the timing afresh, or new frames would wait for the old clock.
        if lastPts >= 0, pts < lastPts || pts - lastPts > 1_000_000 { resetLocked() }
        lastPts = pts
        samples.append(Sample(at: t, delay: t - pts))
        if t - lastRecompute > 250_000 { recompute(t) } else { offset = min(offset, t - pts) }
        queue.append(Frame(pts: pts, pb: pb))
        // Never let the queue grow without bound (e.g. a long stall then a flood).
        if queue.count > 12 { queue.removeFirst(queue.count - 12) }
    }

    private func recompute(_ t: Int64) {
        lastRecompute = t
        samples.removeAll { t - $0.at > Self.window }
        guard let best = samples.map(\.delay).min() else { return }
        offset = best
        let extra = samples.map { $0.delay - best }.sorted()
        let p90 = extra[min(extra.count - 1, extra.count * 9 / 10)]
        hold = min(maxHold, p90)
    }

    /// Display refresh: at most one frame, the oldest that's due. Jumps in the playout delay
    /// would bunch frames together, so the delay eases toward its target: up by at most 2 ms
    /// per refresh (a late network needs it quickly), down by 0.5 ms (about 30 ms a second).
    /// If more than two frames are overdue (a stall), skip ahead to stay current.
    func due(at t: Int64) -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        guard offset != .max else { return nil }
        let target = offset + hold
        if latency < 0 { latency = target }
        latency += max(-500, min(2000, target - latency))
        let overdue = queue.prefix { $0.pts + latency <= t }.count
        guard overdue > 0 else { return nil }
        if overdue > 2 { queue.removeFirst(overdue - 1) }
        return queue.removeFirst().pb
    }

    private var lastPts: Int64 = -1

    /// Forget the timing (any thread), e.g. when the stream restarts.
    func reset() {
        lock.lock(); defer { lock.unlock() }
        resetLocked()
    }

    private func resetLocked() {
        samples.removeAll()
        offset = .max
        hold = 0
        latency = -1
        lastRecompute = 0
        lastPts = -1
    }

    var currentHoldMs: Double { lock.lock(); defer { lock.unlock() }; return Double(hold) / 1000 }
}
