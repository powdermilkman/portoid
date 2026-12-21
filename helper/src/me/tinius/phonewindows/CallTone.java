package me.tinius.phonewindows;

import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioDeviceInfo;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioTrack;
import android.os.Looper;

/**
 * Experiment: plays a 440 Hz tone into the call's uplink (what the other person hears) through the
 * telephony output device ("in-call music"), as the shell. Lists output devices first.
 */
public final class CallTone {
    public static void main(String[] args) throws Exception {
        Looper.prepareMainLooper();
        int seconds = args.length > 0 ? Integer.parseInt(args[0]) : 6;
        Context ctx = IconDump.systemContext();
        AudioManager am = (AudioManager) ctx.getSystemService(Context.AUDIO_SERVICE);
        AudioDeviceInfo tx = null;
        for (AudioDeviceInfo d : am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)) {
            System.out.println("output: type " + d.getType() + " " + d.getProductName());
            if (d.getType() == AudioDeviceInfo.TYPE_TELEPHONY) tx = d;
        }
        System.out.println("telephony output: " + (tx != null));
        int rate = 48000;
        short[] buf = new short[rate * seconds];
        for (int i = 0; i < buf.length; i++) buf[i] = (short) (Math.sin(2 * Math.PI * 440 * i / rate) * 0.5 * Short.MAX_VALUE);
        AudioTrack t = new AudioTrack.Builder()
                .setAudioAttributes(new AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                .setAudioFormat(new AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(rate).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                .setTransferMode(AudioTrack.MODE_STATIC).setBufferSizeInBytes(buf.length * 2).build();
        if (tx != null) System.out.println("preferred device set: " + t.setPreferredDevice(tx));
        t.write(buf, 0, buf.length);
        t.play();
        Thread.sleep(500);
        AudioDeviceInfo routed = t.getRoutedDevice();
        System.out.println("routed to: " + (routed == null ? "none" : "type " + routed.getType()));
        Thread.sleep(seconds * 1000L);
        t.release();
        System.out.println("tone done");
        System.exit(0);
    }
}
