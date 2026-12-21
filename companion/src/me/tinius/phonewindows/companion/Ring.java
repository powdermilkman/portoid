package me.tinius.phonewindows.companion;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.media.AudioAttributes;
import android.media.AudioManager;
import android.media.MediaPlayer;
import android.media.RingtoneManager;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.os.VibrationEffect;
import android.os.Vibrator;

/**
 * "Ring my phone" from the Mac: the ringtone on the alarm stream at full volume (heard on
 * silent and in Do Not Disturb), with vibration, for 30 s or until stopped from the Mac or the
 * notification. The alarm volume is put back afterwards.
 */
public final class Ring extends BroadcastReceiver {
    private static MediaPlayer player;
    private static int savedVolume = -1;
    private static final Handler main = new Handler(Looper.getMainLooper());
    private static final String CHANNEL = "ring";
    private static final int ID = 0x5249;

    static synchronized String start(Context ctx) {
        if (player != null) return "already ringing";
        AudioManager am = ctx.getSystemService(AudioManager.class);
        savedVolume = am.getStreamVolume(AudioManager.STREAM_ALARM);
        am.setStreamVolume(AudioManager.STREAM_ALARM, am.getStreamMaxVolume(AudioManager.STREAM_ALARM), 0);
        Uri tone = RingtoneManager.getActualDefaultRingtoneUri(ctx, RingtoneManager.TYPE_RINGTONE);
        if (tone == null) tone = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM);
        try {
            MediaPlayer p = new MediaPlayer();
            p.setAudioAttributes(new AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build());
            p.setDataSource(ctx, tone);
            p.setLooping(true);
            p.prepare();
            p.start();
            player = p;
        } catch (Exception e) {
            restoreVolume(ctx);
            return "couldn't play: " + e;
        }
        Vibrator v = ctx.getSystemService(Vibrator.class);
        if (v != null) v.vibrate(VibrationEffect.createWaveform(new long[] { 0, 800, 600 }, 0));

        NotificationManager nm = ctx.getSystemService(NotificationManager.class);
        nm.createNotificationChannel(new NotificationChannel(CHANNEL, "Ring my phone", NotificationManager.IMPORTANCE_HIGH));
        PendingIntent stop = PendingIntent.getBroadcast(ctx, 0, new Intent(ctx, Ring.class),
                PendingIntent.FLAG_IMMUTABLE);
        nm.notify(ID, new Notification.Builder(ctx, CHANNEL)
                .setSmallIcon(android.R.drawable.ic_lock_silent_mode_off)
                .setContentTitle("Ringing from your Mac")
                .setContentText("Tap to stop")
                .setContentIntent(stop)
                .setDeleteIntent(stop)
                .addAction(new Notification.Action.Builder(null, "Stop", stop).build())
                .setOngoing(true)
                .build());
        main.postDelayed(() -> stop(ctx), 30_000);
        return "ringing";
    }

    static synchronized String stop(Context ctx) {
        main.removeCallbacksAndMessages(null);
        if (player == null) return "not ringing";
        try { player.stop(); } catch (Exception ignored) { }
        player.release();
        player = null;
        Vibrator v = ctx.getSystemService(Vibrator.class);
        if (v != null) v.cancel();
        restoreVolume(ctx);
        ctx.getSystemService(NotificationManager.class).cancel(ID);
        return "stopped";
    }

    static synchronized boolean ringing() { return player != null; }

    private static void restoreVolume(Context ctx) {
        if (savedVolume < 0) return;
        ctx.getSystemService(AudioManager.class).setStreamVolume(AudioManager.STREAM_ALARM, savedVolume, 0);
        savedVolume = -1;
    }

    /** The notification's Stop button (and tapping or dismissing it). */
    @Override
    public void onReceive(Context ctx, Intent intent) { stop(ctx.getApplicationContext()); }
}
