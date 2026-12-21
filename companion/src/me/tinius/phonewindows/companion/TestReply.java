package me.tinius.phonewindows.companion;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.RemoteInput;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.graphics.drawable.Icon;
import android.os.Bundle;

/** A test notification with a Reply button that shows what it received (for checking Quick Reply). */
public final class TestReply extends BroadcastReceiver {
    static final String CHANNEL = "test", KEY = "reply";

    static void post(Context ctx, String text) {
        NotificationManager nm = ctx.getSystemService(NotificationManager.class);
        nm.createNotificationChannel(new NotificationChannel(CHANNEL, "Test", NotificationManager.IMPORTANCE_DEFAULT));
        PendingIntent pi = PendingIntent.getBroadcast(ctx, 0, new Intent(ctx, TestReply.class),
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_MUTABLE);
        Notification.Action reply = new Notification.Action.Builder(
                Icon.createWithResource(ctx, android.R.drawable.ic_menu_send), "Reply", pi)
                .addRemoteInput(new RemoteInput.Builder(KEY).setLabel("Reply").build()).build();
        Notification n = new Notification.Builder(ctx, CHANNEL)
                .setSmallIcon(Icon.createWithResource(ctx, R.drawable.ic_stat))
                .setContentTitle("Portoid reply test")
                .setContentText(text)
                .addAction(reply)
                .build();
        nm.notify(42, n);
    }

    /** A silent "big picture" test notification (a generated image), for checking pictures. */
    static void postPicture(Context ctx) {
        NotificationManager nm = ctx.getSystemService(NotificationManager.class);
        NotificationChannel ch = new NotificationChannel("test-silent", "Test (silent)", NotificationManager.IMPORTANCE_LOW);
        ch.setSound(null, null);
        ch.enableVibration(false);
        nm.createNotificationChannel(ch);
        android.graphics.Bitmap bm = android.graphics.Bitmap.createBitmap(960, 540, android.graphics.Bitmap.Config.ARGB_8888);
        android.graphics.Canvas c = new android.graphics.Canvas(bm);
        android.graphics.Paint p = new android.graphics.Paint();
        p.setShader(new android.graphics.LinearGradient(0, 0, 960, 540, 0xff1e3a8a, 0xff14b8a6, android.graphics.Shader.TileMode.CLAMP));
        c.drawRect(0, 0, 960, 540, p);
        p.setShader(null);
        p.setColor(0xffffffff);
        p.setTextSize(64);
        p.setAntiAlias(true);
        c.drawText("Portoid picture test", 140, 290, p);
        Notification n = new Notification.Builder(ctx, "test-silent")
                .setSmallIcon(Icon.createWithResource(ctx, R.drawable.ic_stat))
                .setContentTitle("Portoid picture test")
                .setContentText("A notification with a picture")
                .setStyle(new Notification.BigPictureStyle().bigPicture(bm))
                .build();
        nm.notify(43, n);
    }

    @Override
    public void onReceive(Context ctx, Intent intent) {
        Bundle r = RemoteInput.getResultsFromIntent(intent);
        CharSequence text = r == null ? null : r.getCharSequence(KEY);
        post(ctx, "Received: " + text);
    }
}
