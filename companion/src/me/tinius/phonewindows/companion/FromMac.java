package me.tinius.phonewindows.companion;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;

/** Links and text sent from the Mac when the phone is locked: a silent notification to tap. */
final class FromMac {
    private static final String CHANNEL = "from-mac";

    static String link(Context ctx, String url, String title) {
        Uri u = Uri.parse(url);
        String scheme = u.getScheme() == null ? "" : u.getScheme().toLowerCase();
        if (!scheme.equals("http") && !scheme.equals("https")) return "not a web link";
        Intent open = new Intent(Intent.ACTION_VIEW, u).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent pi = PendingIntent.getActivity(ctx, url.hashCode(), open,
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
        post(ctx, url.hashCode(), title == null || title.isEmpty() ? "Link from your Mac" : title,
                u.getHost() + (u.getPath() == null ? "" : u.getPath()), pi);
        return "posted";
    }

    static String clip(Context ctx, String text) {
        ClipboardManager cm = ctx.getSystemService(ClipboardManager.class);
        cm.setPrimaryClip(ClipData.newPlainText("From your Mac", text));
        return "copied";
    }

    private static void post(Context ctx, int id, String title, String text, PendingIntent pi) {
        NotificationManager nm = ctx.getSystemService(NotificationManager.class);
        NotificationChannel ch = new NotificationChannel(CHANNEL, "From your Mac", NotificationManager.IMPORTANCE_HIGH);
        ch.setSound(null, null);          // silent: shows, never makes a sound
        ch.enableVibration(false);
        nm.createNotificationChannel(ch);
        nm.notify(id, new Notification.Builder(ctx, CHANNEL)
                .setSmallIcon(android.R.drawable.ic_menu_share)
                .setContentTitle(title)
                .setContentText(text)
                .setContentIntent(pi)
                .setAutoCancel(true)
                .build());
    }
}
