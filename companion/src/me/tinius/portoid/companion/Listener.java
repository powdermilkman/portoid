package me.tinius.portoid.companion;

import android.app.Notification;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.drawable.BitmapDrawable;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.Icon;
import android.os.Bundle;
import android.util.Base64;
import android.os.Process;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.IOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Held by the system while notification access is on. Gives Command the active notifications,
 * and pushes each one to the Mac the moment it's posted or removed: one JSON line per event on
 * the abstract socket "portoid-notify", which the Mac reaches with
 * `adb forward tcp:N localabstract:portoid-notify`. Only the adb shell (uid 2000) and root
 * may connect; anything else is dropped before it reads a byte.
 */
public final class Listener extends NotificationListenerService {
    static volatile Listener instance;
    private static final String SOCKET = "portoid-notify";
    private static Thread server;
    /** A connected Mac, with its own writer thread: one that stops reading can't hold up the others. */
    private static final class Client {
        final LocalSocket socket; final OutputStream os;
        /** Its id (see Keys), once it has said so: {"computer": id} on a line. The Mac app doesn't. */
        volatile String computer = "";
        final java.util.concurrent.ThreadPoolExecutor writer = new java.util.concurrent.ThreadPoolExecutor(
                1, 1, 0, java.util.concurrent.TimeUnit.MILLISECONDS, new java.util.concurrent.LinkedBlockingQueue<>(500));
        Client(LocalSocket s) throws IOException { socket = s; os = s.getOutputStream(); }
        void listen() {
            try {   // not closed after: that would close the socket
                String line = new java.io.BufferedReader(new java.io.InputStreamReader(
                        socket.getInputStream(), StandardCharsets.UTF_8)).readLine();
                if (line == null) return;
                String id = new JSONObject(line).optString("computer");
                if (Keys.validId(id)) computer = id;
            } catch (Exception ignored) { }
        }
        void drop() {
            clients.remove(this);
            writer.shutdownNow();
            try { socket.close(); } catch (IOException ignored) { }
        }
    }
    private static final CopyOnWriteArrayList<Client> clients = new CopyOnWriteArrayList<>();
    private final Map<String, String> lastText = new HashMap<>();

    @Override public void onListenerConnected() {
        instance = this;
        startServer();
        Media.start(this);
        // List apps already showing notifications on the Portoid screen.
        try {
            for (StatusBarNotification sbn : getActiveNotifications())
                if (!getPackageName().equals(sbn.getPackageName())) MainActivity.noteSeen(this, sbn.getPackageName());
        } catch (Exception ignored) { }
    }
    @Override public void onListenerDisconnected() { if (instance == this) instance = null; Media.stop(); }

    /** True while a Mac is reading the live notification stream. */
    static boolean macConnected() { return !clients.isEmpty(); }

    @Override
    public void onNotificationPosted(StatusBarNotification sbn, RankingMap rankings) {
        try {
            // Settings on the phone's Portoid screen: forwarding off, or this app kept on the phone.
            String pkg = sbn.getPackageName();
            if (!getPackageName().equals(pkg)) MainActivity.noteSeen(this, pkg);
            if (MainActivity.muted(this, pkg)) return;
            Notification n = sbn.getNotification();
            Bundle x = n.extras;
            String title = str(x.getCharSequence(Notification.EXTRA_TITLE));
            String text = str(x.getCharSequence(Notification.EXTRA_TEXT));
            String big = str(x.getCharSequence(Notification.EXTRA_BIG_TEXT));
            // An update alerts again unless the app asked not to or nothing visible changed.
            String fingerprint = title + "\u0000" + text + "\u0000" + big;
            String before = lastText.put(sbn.getKey(), fingerprint);
            boolean alert = before == null
                    || ((n.flags & Notification.FLAG_ONLY_ALERT_ONCE) == 0 && !before.equals(fingerprint));

            Ranking r = new Ranking();
            boolean ranked = rankings != null && rankings.getRanking(sbn.getKey(), r);

            JSONObject o = new JSONObject();
            o.put("type", "posted");
            o.put("key", sbn.getKey());
            o.put("package", sbn.getPackageName());
            o.put("title", title);
            o.put("text", text);
            o.put("bigText", big);
            o.put("subText", str(x.getCharSequence(Notification.EXTRA_SUB_TEXT)));
            o.put("conversationTitle", str(x.getCharSequence(Notification.EXTRA_CONVERSATION_TITLE)));
            o.put("importance", ranked ? r.getImportance() : 3);
            o.put("intercepted", ranked && !r.matchesInterruptionFilter());
            o.put("ongoing", (n.flags & (Notification.FLAG_ONGOING_EVENT | Notification.FLAG_FOREGROUND_SERVICE
                    | Notification.FLAG_NO_CLEAR)) != 0);
            o.put("summary", (n.flags & Notification.FLAG_GROUP_SUMMARY) != 0);
            o.put("alert", alert);
            o.put("time", sbn.getPostTime());
            JSONArray actions = new JSONArray();
            if (n.actions != null) {
                for (int i = 0; i < n.actions.length; i++) {
                    Notification.Action a = n.actions[i];
                    if (a == null || a.actionIntent == null || a.title == null) continue;
                    JSONObject ja = new JSONObject();
                    ja.put("index", i);
                    ja.put("reply", a.getRemoteInputs() != null && a.getRemoteInputs().length > 0);
                    ja.put("title", a.title.toString());
                    actions.put(ja);
                }
            }
            o.put("actions", actions);
            String picture = picture(x);
            if (picture != null) o.put("picture", picture);
            send(o);
        } catch (Exception ignored) { }
    }

    @Override
    public void onNotificationRemoved(StatusBarNotification sbn) {
        lastText.remove(sbn.getKey());
        try {
            JSONObject o = new JSONObject();
            o.put("type", "removed");
            o.put("key", sbn.getKey());
            send(o);
        } catch (Exception ignored) { }
    }

    private static String str(CharSequence c) { return c == null ? null : c.toString(); }

    static void send(JSONObject o) {
        java.util.Set<String> onWifi = new java.util.HashSet<>();
        for (Client c : clients) onWifi.add(c.computer);
        BleLink.send(o, onWifi);
        byte[] line = (o.toString() + "\n").getBytes(StandardCharsets.UTF_8);
        for (Client c : clients) {
            try {
                c.writer.execute(() -> {
                    try { c.os.write(line); c.os.flush(); }
                    catch (IOException e) { c.drop(); }
                });
            } catch (java.util.concurrent.RejectedExecutionException e) {
                c.drop();   // 500 messages behind: that Mac has stopped reading
            }
        }
    }

    static synchronized void startServer() {
        if (server != null) return;
        server = new Thread(() -> {
            try (LocalServerSocket ss = new LocalServerSocket(SOCKET)) {
                while (true) {
                    LocalSocket s = ss.accept();
                    int uid;
                    try { uid = s.getPeerCredentials().getUid(); } catch (IOException e) { uid = -1; }
                    if (uid != Process.SHELL_UID && uid != Process.ROOT_UID) { s.close(); continue; }
                    Client c = new Client(s);
                    c.os.write("{\"type\":\"hello\"}\n".getBytes(StandardCharsets.UTF_8));
                    c.os.flush();
                    clients.add(c);
                    Thread t = new Thread(c::listen, "portoid-notify-client");
                    t.setDaemon(true);
                    t.start();
                    Calls.resend();
                    Media.resend();
                }
            } catch (IOException e) {
                synchronized (Listener.class) { server = null; }
            }
        }, "portoid-notify");
        server.setDaemon(true);
        server.start();
    }

    /** A "big picture" notification's image (a camera snapshot, a photo), as a base64 JPEG no
     *  larger than 1280 px on its longest side; null if it has none. */
    private String picture(Bundle x) {
        try {
            Bitmap bm = null;
            Object p = x.get(Notification.EXTRA_PICTURE);
            if (p instanceof Bitmap) bm = (Bitmap) p;
            if (bm == null && android.os.Build.VERSION.SDK_INT >= 31) {
                Object ic = x.get(Notification.EXTRA_PICTURE_ICON);
                if (ic instanceof Icon) {
                    Drawable d = ((Icon) ic).loadDrawable(this);
                    if (d instanceof BitmapDrawable) bm = ((BitmapDrawable) d).getBitmap();
                    else if (d != null && d.getIntrinsicWidth() > 0 && d.getIntrinsicHeight() > 0) {
                        bm = Bitmap.createBitmap(d.getIntrinsicWidth(), d.getIntrinsicHeight(), Bitmap.Config.ARGB_8888);
                        Canvas c = new Canvas(bm);
                        d.setBounds(0, 0, c.getWidth(), c.getHeight());
                        d.draw(c);
                    }
                }
            }
            if (bm == null || bm.getWidth() < 2 || bm.getHeight() < 2) return null;
            int w = bm.getWidth(), h = bm.getHeight(), max = Math.max(w, h);
            if (max > 1280) {
                float s = 1280f / max;
                bm = Bitmap.createScaledBitmap(bm, Math.round(w * s), Math.round(h * s), true);
            }
            java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream();
            bm.compress(Bitmap.CompressFormat.JPEG, 82, out);
            return Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP);
        } catch (Throwable t) {
            return null;
        }
    }
}
