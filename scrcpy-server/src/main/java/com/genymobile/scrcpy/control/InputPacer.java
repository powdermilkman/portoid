package com.genymobile.scrcpy.control;

import com.genymobile.scrcpy.util.Ln;

import java.util.ArrayDeque;
import java.util.Arrays;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;

/**
 * PhoneWindows: jitter buffer for input. Each touch or scroll carries the Mac's event time;
 * Wi-Fi delivers them in clumps, which made scrolling stop-start. Each is injected at
 * (Mac time + playout delay), on the phone's clock, with that as its event time, so apps see
 * the original even spacing (and fling velocities come out right).
 * The playout delay is the fastest delivery seen lately plus the 90th percentile of the extra
 * delay (capped at MAX_HOLD), easing toward its target so the spacing doesn't jump.
 */
final class InputPacer {
    interface Sink {
        void inject(ControlMessage msg, long eventTimeMs);
    }

    private static final long MAX_HOLD_US = 50_000;
    private static final long WINDOW_US = 3_000_000;

    private final Sink sink;
    private final ScheduledExecutorService executor = Executors.newSingleThreadScheduledExecutor(r -> {
        Thread t = new Thread(r, "phonewindows-input");
        t.setDaemon(true);
        return t;
    });

    private final ArrayDeque<long[]> samples = new ArrayDeque<>();   // {arrivalUs, arrival - macTs}
    private long offset = Long.MAX_VALUE;
    private long hold;
    private long latency = -1;
    private long lastRecompute;
    private long lastDue;

    InputPacer(Sink sink) {
        this.sink = sink;
    }

    /** Microseconds on the same clock as SystemClock.uptimeMillis (CLOCK_MONOTONIC). */
    private static long nowUs() {
        return System.nanoTime() / 1000;
    }

    synchronized void submit(ControlMessage msg) {
        long now = nowUs();
        long ts = msg.getTimestampUs();
        long d = now - ts;
        samples.addLast(new long[] {now, d});
        if (now - lastRecompute > 250_000) {
            recompute(now);
        } else {
            offset = Math.min(offset, d);
        }
        long target = offset + hold;
        if (latency < 0) {
            latency = target;
        }
        latency += Math.max(-250, Math.min(2000, target - latency));

        // The event keeps its true place in time even when it arrives later than the buffer
        // allows: it's injected at once, but stamped with when it should have happened, so
        // Android's resampling and fling velocity still see even spacing.
        long due = Math.max(ts + latency, lastDue);
        lastDue = due;
        final long eventTimeMs = due / 1000;
        try {
            executor.schedule(() -> sink.inject(msg, eventTimeMs), Math.max(0, due - now), TimeUnit.MICROSECONDS);
        } catch (Exception e) {
            Ln.w("Input pacer: " + e);
        }
    }

    private void recompute(long now) {
        lastRecompute = now;
        while (!samples.isEmpty() && now - samples.peekFirst()[0] > WINDOW_US) {
            samples.removeFirst();
        }
        if (samples.isEmpty()) {
            return;
        }
        long best = Long.MAX_VALUE;
        for (long[] s : samples) {
            best = Math.min(best, s[1]);
        }
        long[] extra = new long[samples.size()];
        int i = 0;
        for (long[] s : samples) {
            extra[i++] = s[1] - best;
        }
        Arrays.sort(extra);
        offset = best;
        hold = Math.min(MAX_HOLD_US, extra[Math.min(extra.length - 1, extra.length * 9 / 10)]);
    }
}
