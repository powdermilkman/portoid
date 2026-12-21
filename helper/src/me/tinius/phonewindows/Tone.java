package me.tinius.phonewindows;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioTrack;

/** Test tone: plays a 440 Hz sine as media for N seconds (default 6). For measuring audio capture. */
public final class Tone {
    public static void main(String[] args) throws Exception {
        int seconds = args.length > 0 ? Integer.parseInt(args[0]) : 6;
        int rate = 48000;
        short[] buf = new short[rate * seconds];
        for (int i = 0; i < buf.length; i++) {
            buf[i] = (short) (Math.sin(2 * Math.PI * 440 * i / rate) * 0.5 * Short.MAX_VALUE);
        }
        AudioTrack t = new AudioTrack.Builder()
                .setAudioAttributes(new AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                .setAudioFormat(new AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(rate).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                .setTransferMode(AudioTrack.MODE_STATIC).setBufferSizeInBytes(buf.length * 2).build();
        t.write(buf, 0, buf.length);
        t.play();
        Thread.sleep(seconds * 1000L + 300);
        t.release();
        System.out.println("tone done");
        System.exit(0);
    }
}
