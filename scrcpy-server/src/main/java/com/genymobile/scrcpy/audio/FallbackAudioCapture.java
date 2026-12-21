package com.genymobile.scrcpy.audio;

import com.genymobile.scrcpy.util.Ln;

import android.media.MediaCodec;

import java.nio.ByteBuffer;

/**
 * PhoneWindows/Portoid: apps' audio by playback capture (full level, unaffected by the phone's
 * volume), falling back to the remote submix ("output", which arrives about 34 dB quieter) where
 * playback capture isn't available.
 */
public final class FallbackAudioCapture implements AudioCapture {

    private final AudioCapture primary = new AudioPlaybackCapture(false);
    private final AudioCapture fallback = new AudioDirectCapture(AudioSource.OUTPUT);
    private AudioCapture active = primary;

    @Override
    public void checkCompatibility() throws AudioCaptureException {
        try {
            primary.checkCompatibility();
        } catch (AudioCaptureException e) {
            Ln.i("Playback capture not available; using the audio output");
            active = fallback;
            fallback.checkCompatibility();
        }
    }

    @Override
    public void start() throws AudioCaptureException {
        if (active == primary) {
            try {
                primary.start();
                Ln.i("Audio: playback capture");
                return;
            } catch (Throwable e) {
                Ln.w("Playback capture failed (" + e + "); using the audio output");
                active = fallback;
            }
        }
        fallback.start();
        Ln.i("Audio: output capture");
    }

    @Override
    public void stop() {
        active.stop();
    }

    @Override
    public int read(ByteBuffer outDirectBuffer, MediaCodec.BufferInfo outBufferInfo) {
        return active.read(outDirectBuffer, outBufferInfo);
    }
}
