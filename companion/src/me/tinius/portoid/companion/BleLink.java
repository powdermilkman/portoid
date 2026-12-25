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
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * Portoid's Bluetooth link: a long-lived, encrypted connection to each computer over an LE L2CAP
 * channel, for when there's no Wi-Fi (or adb) between them. It carries the same JSON events the
 * Wi-Fi stream does (notifications, calls, media, plus battery), and commands from the Mac.
 *
 * The channel's PSM is read from the Bluetooth service's PSM characteristic. The channel itself
 * has no Bluetooth pairing; this protocol authenticates and encrypts it with that computer's secret (see Keys):
 *   Mac → phone   "PL1" + Mc (16 random bytes), or "PL2" + the key's 4-byte tag + Mc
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
    /** At most one per computer. */
    private static final CopyOnWriteArrayList<Session> sessions = new CopyOnWriteArrayList<>();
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
        for (Session s : sessions) s.close();
        if (batteryReceiver != null) {
            try { app.unregisterReceiver(batteryReceiver); } catch (Exception ignored) { }
            batteryReceiver = null;
        }
    }

    static int psm() {
        BluetoothServerSocket s = server;
        return s == null ? 0 : s.getPsm();
    }

    /** Ends that computer's link, if it has one. */
    static void drop(String computer) {
        for (Session s : sessions) if (s.key.computer.equals(computer)) s.close();
    }

    /** An event for every computer with a Bluetooth link. One with a picture is left to the Wi-Fi
     *  stream for the computers that have that too (it's faster, and they keep the first copy). */
    static void send(JSONObject o, Set<String> onWifi) {
        for (Session s : sessions)
            if (!(o.has("picture") && onWifi.contains(s.key.computer))) s.post(o);
    }

    private static void sendBattery() {
        try {
            JSONObject o = new JSONObject();
            o.put("type", "battery");
            o.put("level", lastLevel);
            o.put("charging", lastCharging);
            send(o, Set.of());
        } catch (Exception ignored) { }
    }

    private static final class Session {
        private final BluetoothSocket socket;
        private InputStream in;
        private OutputStream out;
        private SecretKeySpec sendKey, recvKey;
        private long sendCounter, recvCounter;
        private Keys.Key key;
        private final ExecutorService writer = Executors.newSingleThreadExecutor();

        Session(BluetoothSocket s) { socket = s; }

        void run() {
            try {
                in = socket.getInputStream();
                out = socket.getOutputStream();
                DataInputStream din = new DataInputStream(in);
                // Handshake (10 seconds at most).
                byte[] hello = new byte[3];
                din.readFully(hello);
                byte[] tag = null;
                if (hello[0] != 'P' || hello[1] != 'L' || (hello[2] != '1' && hello[2] != '2')) { close(); return; }
                if (hello[2] == '2') din.readFully(tag = new byte[Keys.TAG]);
                key = Keys.find(app, tag);
                if (key == null) { close(); return; }
                byte[] mc = new byte[16];
                din.readFully(mc);
                byte[] pc = new byte[16];
                new SecureRandom().nextBytes(pc);
                byte[] proof = Arrays.copyOf(key.hmac("portoid link v1 phone", mc, pc), 16);
                byte[] reply = new byte[32];
                System.arraycopy(pc, 0, reply, 0, 16);
                System.arraycopy(proof, 0, reply, 16, 16);
                out.write(reply);
                out.flush();
                byte[] macProof = new byte[16];
                din.readFully(macProof);
                byte[] want = Arrays.copyOf(key.hmac("portoid link v1 mac", mc, pc), 16);
                if (!MessageDigest.isEqual(want, macProof)) { close(); return; }
                recvKey = new SecretKeySpec(key.hmac("portoid link v1 m2p", mc, pc), "AES");
                sendKey = new SecretKeySpec(key.hmac("portoid link v1 p2m", mc, pc), "AES");
                JSONObject hi = new JSONObject();
                hi.put("type", "hello");
                post(hi);   // before joining the list, so no event gets ahead of it
                synchronized (sessions) {
                    drop(key.computer);   // its earlier link, if the phone hasn't noticed that one end
                    sessions.add(this);
                }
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
            sessions.remove(this);
            writer.shutdownNow();
            try { socket.close(); } catch (IOException ignored) { }
        }
    }
}
