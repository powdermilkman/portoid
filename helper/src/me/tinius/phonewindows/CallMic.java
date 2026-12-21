package me.tinius.phonewindows;

import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioDeviceInfo;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioTrack;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.os.Looper;

import java.io.InputStream;

/**
 * The Mac's microphone into a phone call: reads 48 kHz 16-bit mono PCM from a local socket
 * (the Mac connects through an adb forward) and plays it to the telephony output, which Android
 * mixes into what the other person hears ("in-call music"). Runs as the shell, which may do that.
 * Usage: CallMic <socket name>. Exits when the Mac disconnects.
 */
public final class CallMic {
    public static void main(String[] args) throws Exception {
        Looper.prepareMainLooper();
        String name = args.length > 0 ? args[0] : "portoid_callmic";
        Context ctx = IconDump.systemContext();
        AudioManager am = (AudioManager) ctx.getSystemService(Context.AUDIO_SERVICE);
        AudioDeviceInfo tx = null;
        for (AudioDeviceInfo d : am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)) {
            if (d.getType() == AudioDeviceInfo.TYPE_TELEPHONY) tx = d;
        }
        if (tx == null) { System.out.println("ERROR no telephony output"); System.exit(1); }

        LocalServerSocket server = new LocalServerSocket(name);
        System.out.println("ready");
        LocalSocket client = server.accept();
        InputStream in = client.getInputStream();

        int rate = 48000;
        int min = AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT);
        AudioTrack t = new AudioTrack.Builder()
                .setAudioAttributes(new AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                .setAudioFormat(new AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(rate).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                .setTransferMode(AudioTrack.MODE_STREAM)
                .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                .setBufferSizeInBytes(Math.max(min, rate / 10 * 2)).build();
        t.setPreferredDevice(tx);
        t.play();
        System.out.println("playing");
        byte[] buf = new byte[1920];   // 20 ms
        int n;
        while ((n = in.read(buf)) > 0) {
            t.write(buf, 0, n & ~1);
        }
        t.stop();
        t.release();
        client.close();
        server.close();
        System.out.println("done");
        System.exit(0);
    }
}
