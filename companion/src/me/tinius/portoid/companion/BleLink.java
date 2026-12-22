package me.tinius.portoid.companion;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothServerSocket;
import android.bluetooth.BluetoothSocket;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.os.BatteryManager;

import org.json.JSONObject;

import java.io.DataInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Arrays;
import java.util.Iterator;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

import javax.crypto.Cipher;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * Portoid's Bluetooth link: one long-lived, encrypted connection to the Mac over an LE L2CAP
 * channel, for when there's no Wi-Fi (or adb) between them. It carries the same JSON events the
 * Wi-Fi stream does (notifications, calls, media, plus battery), and commands from the Mac.
 *
 * The channel's PSM is read from the Bluetooth service's PSM characteristic. The channel itself
 * has no Bluetooth pairing; this protocol authenticates and encrypts it with the shared secret:
 *   Mac → phone   "PL1" + Mc (16 random bytes)
 *   phone → Mac   Pc (16 random bytes) + HMAC(secret, "portoid link v1 phone" + Mc + Pc)[0..16]
 *   Mac → phone   HMAC(secret, "portoid link v1 mac" + Mc + Pc)[0..16]
 * Then frames both ways: 4-byte big-endian length, AES-256-GCM ciphertext + tag. Keys are
 * HMAC(secret, "portoid link v1 m2p" / "p2m" + Mc + Pc); the nonce is 4 zero bytes and an 8-byte
 * counter per direction, so a frame can't be replayed or reordered.
 * Plaintext is one JSON object. From the Mac: {"id": n, "cmd": ..., ...extras} answered by
 * {"type":"reply","id":n,"ok":bool,"text":...}.
 */
final class BleLink {
    private static final String TAG = "PortoidLink";
    /** Commands the Mac may send over Bluetooth (the rest need adb). */
    private static final Set<String> ALLOWED = Set.of("ping", "actions", "reply", "action", "call", "media",
            "ring", "ring-stop", "ringing", "clip", "link", "photo", "battery", "hotspot-on", "hotspot-off", "wifi-add",
            "tunnel-open");

    private static BluetoothServerSocket server;
    private static volatile Session session;
    private static Context app;
    private static BroadcastReceiver batteryReceiver;
    private static int lastLevel = -1;
    private static boolean lastCharging;

    static synchronized int start(Context ctx, BluetoothAdapter adapter) {
        app = ctx.getApplicationContext();
        if (server != null) return server.getPsm();
        try {
            server = adapter.listenUsingInsecureL2capChannel();
        } catch (IOException | SecurityException e) {
            android.util.Log.w(TAG, "listen failed: " + e);
            return 0;
        }
        final BluetoothServerSocket ss = server;
        Thread t = new Thread(() -> {
            while (true) {
                BluetoothSocket s;
                try { s = ss.accept(); } catch (IOException e) { break; }
                Session old = session;
                if (old != null) old.close();
                Session n = new Session(s);
                new Thread(n::run, "portoid-link").start();
            }
        }, "portoid-link-accept");
        t.setDaemon(true);
        t.start();
        if (batteryReceiver == null) {
            batteryReceiver = new BroadcastReceiver() {
                @Override public void onReceive(Context c, Intent i) {
                    int level = i.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) * 100
                            / Math.max(1, i.getIntExtra(BatteryManager.EXTRA_SCALE, 100));
                    boolean charging = i.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) != 0;
                    if (level == lastLevel && charging == lastCharging) return;
                    lastLevel = level;
                    lastCharging = charging;
                    sendBattery();
                }
            };
            app.registerReceiver(batteryReceiver, new IntentFilter(Intent.ACTION_BATTERY_CHANGED));
        }
        return server.getPsm();
    }

    static synchronized void stop() {
        try { if (server != null) server.close(); } catch (IOException ignored) { }
        server = null;
        Session s = session;
        if (s != null) s.close();
        if (batteryReceiver != null) {
            try { app.unregisterReceiver(batteryReceiver); } catch (Exception ignored) { }
            batteryReceiver = null;
        }
    }

    static int psm() {
        BluetoothServerSocket s = server;
        return s == null ? 0 : s.getPsm();
    }

    static boolean connected() { return session != null && session.ready; }

    /** An event for the Mac (no-op without a Bluetooth link). One with a picture is left to the
     *  Wi-Fi stream while the Mac has that too (it's faster, and the Mac keeps the first copy). */
    static void send(JSONObject o, boolean wifiToo) {
        Session s = session;
        if (s == null || !s.ready) return;
        if (wifiToo && o.has("picture")) return;
        s.post(o);
    }

    private static void sendBattery() {
        try {
            JSONObject o = new JSONObject();
            o.put("type", "battery");
            o.put("level", lastLevel);
            o.put("charging", lastCharging);
            send(o, false);
        } catch (Exception ignored) { }
    }

    private static byte[] secret() {
        String s = app.getSharedPreferences("hotspot", Context.MODE_PRIVATE).getString("secret", null);
        return s == null ? null : android.util.Base64.decode(s, android.util.Base64.DEFAULT);
    }

    private static byte[] hmac(byte[] key, String label, byte[] a, byte[] b) throws Exception {
        Mac m = Mac.getInstance("HmacSHA256");
        m.init(new SecretKeySpec(key, "HmacSHA256"));
        m.update(label.getBytes(StandardCharsets.UTF_8));
        m.update(a);
        m.update(b);
        return m.doFinal();
    }

    private static final class Session {
        private final BluetoothSocket socket;
        private InputStream in;
        private OutputStream out;
        private SecretKeySpec sendKey, recvKey;
        private long sendCounter, recvCounter;
        volatile boolean ready;
        private final ExecutorService writer = Executors.newSingleThreadExecutor();

        Session(BluetoothSocket s) { socket = s; }

        void run() {
            try {
                in = socket.getInputStream();
                out = socket.getOutputStream();
                DataInputStream din = new DataInputStream(in);
                byte[] secret = secret();
                if (secret == null) { close(); return; }
                // Handshake (10 seconds at most).
                byte[] hello = new byte[19];
                din.readFully(hello);
                if (hello[0] != 'P' || hello[1] != 'L' || hello[2] != '1') { close(); return; }
                byte[] mc = Arrays.copyOfRange(hello, 3, 19);
                byte[] pc = new byte[16];
                new SecureRandom().nextBytes(pc);
                byte[] proof = Arrays.copyOf(hmac(secret, "portoid link v1 phone", mc, pc), 16);
                byte[] reply = new byte[32];
                System.arraycopy(pc, 0, reply, 0, 16);
                System.arraycopy(proof, 0, reply, 16, 16);
                out.write(reply);
                out.flush();
                byte[] macProof = new byte[16];
                din.readFully(macProof);
                byte[] want = Arrays.copyOf(hmac(secret, "portoid link v1 mac", mc, pc), 16);
                if (!MessageDigest.isEqual(want, macProof)) { close(); return; }
                recvKey = new SecretKeySpec(hmac(secret, "portoid link v1 m2p", mc, pc), "AES");
                sendKey = new SecretKeySpec(hmac(secret, "portoid link v1 p2m", mc, pc), "AES");
                session = this;
                ready = true;
                JSONObject hi = new JSONObject();
                hi.put("type", "hello");
                post(hi);
                sendBattery();
                Calls.resend();
                Media.resend();
                while (true) {
                    int len = din.readInt();
                    if (len < 16 || len > 1 << 20) break;
                    byte[] frame = new byte[len];
                    din.readFully(frame);
                    JSONObject msg = new JSONObject(new String(open(frame), StandardCharsets.UTF_8));
                    handle(msg);
                }
            } catch (Exception e) {
                android.util.Log.i(TAG, "link closed: " + e);
            }
            close();
        }

        private byte[] nonce(long counter) {
            return ByteBuffer.allocate(12).putInt(0).putLong(counter).array();
        }

        private byte[] open(byte[] frame) throws Exception {
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.DECRYPT_MODE, recvKey, new GCMParameterSpec(128, nonce(recvCounter++)));
            return c.doFinal(frame);
        }

        void post(JSONObject o) {
            final byte[] plain = o.toString().getBytes(StandardCharsets.UTF_8);
            try {
                writer.execute(() -> {
                    try {
                        Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
                        c.init(Cipher.ENCRYPT_MODE, sendKey, new GCMParameterSpec(128, nonce(sendCounter++)));
                        byte[] sealed = c.doFinal(plain);
                        byte[] head = ByteBuffer.allocate(4).putInt(sealed.length).array();
                        synchronized (this) {
                            out.write(head);
                            out.write(sealed);
                            out.flush();
                        }
                    } catch (Exception e) {
                        close();
                    }
                });
            } catch (java.util.concurrent.RejectedExecutionException ignored) { }
        }

        private void handle(JSONObject msg) {
            final long id = msg.optLong("id", -1);
            final String cmd = msg.optString("cmd", "");
            new Thread(() -> {
                JSONObject r = new JSONObject();
                try {
                    r.put("type", "reply");
                    r.put("id", id);
                    if (!ALLOWED.contains(cmd)) throw new IllegalArgumentException("not over Bluetooth: " + cmd);
                    String text;
                    if ("battery".equals(cmd)) { sendBattery(); text = "ok"; }
                    else if ("hotspot-on".equals(cmd) || "hotspot-off".equals(cmd)) {
                        text = Hotspot.askHelper(app, cmd);
                    } else if ("tunnel-open".equals(cmd)) {
                        // An app window over the phone's Wi-Fi or hotspot, without Wireless debugging.
                        String key = msg.optString("key");
                        if (!key.matches("[A-Za-z0-9+/]{43}=")) throw new IllegalArgumentException("bad key");
                        text = Hotspot.askHelper(app, "tunnel-open " + key);
                    } else if ("wifi-add".equals(cmd)) {
                        // A Wi-Fi network from the Mac (already encrypted by this link).
                        String sec = msg.optString("security");
                        if (!sec.matches("open|owe|wpa2|wpa3")) throw new IllegalArgumentException("bad security");
                        String ssid64 = msg.optString("ssid64"), pass64 = msg.optString("pass64");
                        if (ssid64.isEmpty() || !ssid64.matches("[A-Za-z0-9+/=]+") || !pass64.matches("[A-Za-z0-9+/=]*"))
                            throw new IllegalArgumentException("bad network");
                        text = Hotspot.askHelper(app, "wifi-add " + ssid64 + " " + sec + (pass64.isEmpty() ? "" : " " + pass64));
                    }
                    else {
                        Intent i = new Intent();
                        for (Iterator<String> it = msg.keys(); it.hasNext(); ) {
                            String k = it.next();
                            if ("id".equals(k)) continue;
                            Object v = msg.get(k);
                            if ("ms".equals(k)) i.putExtra(k, ((Number) v).longValue());
                            else if (v instanceof Number) i.putExtra(k, ((Number) v).intValue());
                            else i.putExtra(k, String.valueOf(v));
                        }
                        text = Command.run(app, i);
                    }
                    r.put("ok", true);
                    r.put("text", text == null ? "" : text);
                } catch (Throwable t) {
                    try { r.put("ok", false); r.put("text", String.valueOf(t)); } catch (Exception ignored) { }
                }
                post(r);
            }, "portoid-link-cmd").start();
        }

        void close() {
            ready = false;
            if (session == this) session = null;
            writer.shutdownNow();
            try { socket.close(); } catch (IOException ignored) { }
        }
    }
}
