package me.tinius.portoid;

import android.net.LocalSocket;
import android.net.LocalSocketAddress;

import java.io.Closeable;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.BufferedOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.NetworkInterface;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

import javax.crypto.Cipher;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * App windows without Wireless debugging: an encrypted port on the phone's Wi-Fi or hotspot
 * address, for one window. The Mac picks a random key for it and sends that over the Bluetooth
 * link (paired and encrypted); without the key nothing on this port answers.
 *
 * Each connection: Mac sends "PT1\n" + 16 random bytes, the phone answers 16 random bytes, and both
 * derive one key per direction: HMAC-SHA256(key, "portoid tunnel v1 m2p"/"p2m" + Mac's + phone's).
 * Then frames: 4-byte length, AES-256-GCM (nonce: a counter). The first frame from the Mac says
 * what the connection is for, and only these are possible:
 *   connect scrcpy_xxxxxxxx               a socket of the window server
 *   server <jar> <version> <key=value>…   runs the window server; its output comes back
 *   move-task <task> <display>            moves an app opened by a link to its own window
 *   prompts                               the system log's lines about fingerprint prompts, as they come
 *   prompt-up | screen | wake | sleep     is a fingerprint prompt up; is the phone's screen on; turn it on/off
 *   use-pin | prompt-ids                  taps the prompt's "Use PIN" (Portoid's phone app does it)
 *   type-pin                              then the PIN: typed only if the system's PIN entry has focus
 *   awake <display>                       keeps that display on while connected
 */
final class Tunnel {
    private static final int MAX_FRAME = 64 * 1024;
    private static final int IDLE_MS = 60_000;
    private static final int MAX_FAILURES = 20;
    private static final AtomicInteger open = new AtomicInteger();

    private final byte[] key;
    private final List<ServerSocket> servers = new ArrayList<>();
    private final AtomicInteger connections = new AtomicInteger();
    private final AtomicInteger pending = new AtomicInteger();
    private final AtomicInteger failures = new AtomicInteger();
    private volatile long lastUsed = System.nanoTime();
    private volatile boolean closed;

    private Tunnel(byte[] key) { this.key = key; }

    /** Opens a port for one window: "ok <port> <address>[,<address>…]". */
    static String open(String key64) throws Exception {
        byte[] key = android.util.Base64.decode(key64, android.util.Base64.DEFAULT);
        if (key.length != 32) return "error bad key";
        if (open.incrementAndGet() > 8) { open.decrementAndGet(); return "error too many windows"; }
        Tunnel t = new Tunnel(key);
        try {
            List<InetAddress> addresses = localAddresses();
            if (addresses.isEmpty()) throw new IOException("the phone isn't on Wi-Fi and its hotspot is off");
            int port = 0;
            StringBuilder list = new StringBuilder();
            for (InetAddress a : addresses) {
                ServerSocket s = new ServerSocket();
                t.servers.add(s);
                s.bind(new InetSocketAddress(a, port), 8);
                port = s.getLocalPort();
                list.append(list.length() == 0 ? "" : ",").append(a.getHostAddress());
            }
            for (ServerSocket s : t.servers) start("accept", () -> t.accept(s));
            start("idle", t::watchIdle);
            return "ok " + port + " " + list;
        } catch (Exception e) {
            t.close();
            throw e;
        }
    }

    /** The phone's own addresses on Wi-Fi, its hotspot or a USB network: never mobile data or a VPN. */
    private static List<InetAddress> localAddresses() throws IOException {
        List<InetAddress> out = new ArrayList<>();
        for (NetworkInterface n : Collections.list(NetworkInterface.getNetworkInterfaces())) {
            if (!n.isUp() || !n.getName().matches("(wlan|swlan|ap|softap|rndis|ncm|usb|eth).*")) continue;
            for (InetAddress a : Collections.list(n.getInetAddresses())) {
                if (a instanceof Inet4Address && a.isSiteLocalAddress()) out.add(a);
            }
        }
        return out;
    }

    private static void start(String name, Runnable r) {
        Thread t = new Thread(() -> {
            // One connection's trouble must never stop the helper.
            try { r.run(); } catch (Throwable ignored) { }
        }, "portoid-tunnel-" + name);
        t.setDaemon(true);
        t.start();
    }

    private void accept(ServerSocket server) {
        while (!closed) {
            Socket s;
            try { s = server.accept(); } catch (IOException e) { return; }
            if (pending.incrementAndGet() > 8) { pending.decrementAndGet(); quiet(s); continue; }
            start("connection", () -> serve(s));
        }
    }

    private void watchIdle() {
        while (!closed) {
            try { Thread.sleep(5000); } catch (InterruptedException e) { return; }
            if (connections.get() == 0 && System.nanoTime() - lastUsed > IDLE_MS * 1_000_000L) close();
        }
    }

    private synchronized void close() {
        if (closed) return;
        closed = true;
        for (ServerSocket s : servers) quiet(s);
        open.decrementAndGet();
    }

    private static void quiet(Closeable c) { try { if (c != null) c.close(); } catch (IOException ignored) { } }

    private void serve(Socket s) {
        Stream stream = null;
        String request = null;
        try {
            s.setTcpNoDelay(true);
            s.setSoTimeout(5000);
            stream = new Stream(s, key);
            byte[] first = stream.read();
            if (first != null) request = new String(first, StandardCharsets.UTF_8);
            s.setSoTimeout(0);
        } catch (Exception e) {
            request = null;
        } finally {
            pending.decrementAndGet();
        }
        if (request == null) {
            quiet(s);
            if (failures.incrementAndGet() >= MAX_FAILURES && connections.get() == 0) close();
            return;
        }
        connections.incrementAndGet();
        try {
            run(request, stream);
        } catch (Exception e) {
            try { stream.write(("error " + e.getMessage()).getBytes(StandardCharsets.UTF_8)); } catch (Exception ignored) { }
        } finally {
            quiet(s);
            lastUsed = System.nanoTime();
            connections.decrementAndGet();
        }
    }

    private void run(String request, Stream stream) throws Exception {
        String[] a = request.split(" ");
        if (a[0].equals("connect") && a.length == 2 && a[1].matches("scrcpy_[0-9a-f]{8}")) {
            try (LocalSocket local = new LocalSocket()) {
                local.connect(new LocalSocketAddress(a[1]));
                stream.write("ok".getBytes());
                pipe(stream, local.getInputStream(), local.getOutputStream(), () -> {
                    try { local.shutdownInput(); } catch (IOException ignored) { }
                    try { local.shutdownOutput(); } catch (IOException ignored) { }
                });
            }
        } else if (a[0].equals("server") && a.length >= 4 && a[1].matches("portoid-server-[0-9a-f]{12}\\.jar")
                && a[2].matches("[0-9.]{1,10}")) {
            String jar = "/data/local/tmp/" + a[1];
            if (!new java.io.File(jar).exists()) throw new IOException("no server on the phone");
            List<String> cmd = new ArrayList<>(Arrays.asList("app_process", "/", "com.genymobile.scrcpy.Server", a[2]));
            for (int i = 3; i < a.length; i++) {
                if (!a[i].matches("[a-z_]+=[A-Za-z0-9_./:-]*")) throw new IOException("bad argument");
                cmd.add(a[i]);
            }
            exec(jar, cmd, stream);
        } else if (a[0].equals("awake") && a.length == 2 && a[1].matches("[0-9]{1,9}")) {
            exec("/data/local/tmp/portoid-helper.jar", Arrays.asList("app_process", "/", "me.tinius.portoid.Awake", a[1]), stream);
        } else if (a[0].equals("move-task") && a.length == 3 && a[1].matches("[0-9]{1,9}") && a[2].matches("[0-9]{1,9}")) {
            java.lang.Process p = new ProcessBuilder("cmd", "activity", "display", "move-stack", a[1], a[2]).redirectErrorStream(true).start();
            quiet(p.getOutputStream());
            String out = new String(p.getInputStream().readAllBytes(), StandardCharsets.UTF_8).trim();
            stream.write("ok".getBytes());
            stream.write((p.waitFor() == 0 && !out.toLowerCase().contains("exception") ? "done" : "failed " + out)
                    .getBytes(StandardCharsets.UTF_8));
        } else if (request.equals("prompts")) {
            exec("", Arrays.asList("logcat", "-T", "1", "-v", "brief", "BiometricService/PreAuthInfo:D", "*:S"), stream);
        } else if (a.length == 1 && a[0].matches("prompt-up|screen|wake|sleep|use-pin|prompt-ids|type-pin")) {
            stream.write("ok".getBytes());
            String r;
            switch (a[0]) {
                case "prompt-up": {
                    boolean up = false;
                    for (String line : output("dumpsys", "window", "windows").split("\n"))
                        if (line.contains("Window{") && line.contains("BiometricPrompt}")) { up = true; break; }
                    r = up ? "yes" : "no";
                    break;
                }
                case "screen": {
                    String power = output("dumpsys", "power");
                    int g = power.indexOf("Power Group powerGroupId: 0");
                    int w = g < 0 ? -1 : power.indexOf("current wakefulness: ", g);
                    // Only that group's own line (1 = awake).
                    r = w < 0 || w - g > 200 ? "unknown" : power.charAt(w + 21) == '1' ? "on" : "off";
                    break;
                }
                case "wake": output("input", "-d", "0", "keyevent", "KEYCODE_WAKEUP"); r = "done"; break;
                case "sleep": output("input", "-d", "0", "keyevent", "KEYCODE_SLEEP"); r = "done"; break;
                case "use-pin": r = phoneApp("prompt-use-pin"); break;
                case "prompt-ids": r = phoneApp("prompt-ids"); break;
                default: {
                    byte[] d = stream.read();
                    String pin = d == null ? "" : new String(d, StandardCharsets.UTF_8);
                    if (!pin.matches("[A-Za-z0-9]{1,64}")) { r = "bad"; break; }
                    // Right before typing: a PIN must never land in an app's text box.
                    if (!phoneApp("pin-ready").equals("ok")) { r = "pin-not-ready"; break; }
                    output("input", "-d", "0", "text", pin);
                    output("input", "-d", "0", "keyevent", "KEYCODE_ENTER");
                    r = "done";
                }
            }
            stream.write(r.getBytes(StandardCharsets.UTF_8));
        } else {
            throw new IOException("not allowed");
        }
    }

    private static String output(String... cmd) throws Exception {
        java.lang.Process p = new ProcessBuilder(cmd).redirectErrorStream(true).start();
        quiet(p.getOutputStream());
        String out = new String(p.getInputStream().readAllBytes(), StandardCharsets.UTF_8);
        p.waitFor();
        return out;
    }

    /** Asks Portoid's phone app (its Command receiver only answers the shell). */
    private static String phoneApp(String cmd) throws Exception {
        String out = output("am", "broadcast", "-n", Daemon.COMPANION + "/.Command", "--es", "cmd", cmd);
        java.util.regex.Matcher m = java.util.regex.Pattern.compile("data=\"([^\"]*)\"").matcher(out);
        return m.find() ? new String(android.util.Base64.decode(m.group(1), android.util.Base64.DEFAULT), StandardCharsets.UTF_8) : "";
    }

    /** Runs one of our own programs (no shell involved) for as long as the Mac stays connected. */
    private void exec(String classpath, List<String> cmd, Stream stream) throws Exception {
        ProcessBuilder b = new ProcessBuilder(cmd).redirectErrorStream(true);
        if (!classpath.isEmpty()) b.environment().put("CLASSPATH", classpath);
        java.lang.Process p = b.start();
        try {
            stream.write("ok".getBytes());
            pipe(stream, p.getInputStream(), p.getOutputStream(), () -> {
                // Its sockets (or input) have closed, so it ends by itself; make sure.
                quiet(p.getOutputStream());
                try { if (!p.waitFor(3, TimeUnit.SECONDS)) p.destroy(); } catch (InterruptedException ignored) { }
            });
        } finally {
            quiet(p.getOutputStream());
            if (!p.waitFor(3, TimeUnit.SECONDS)) p.destroy();
        }
    }

    /** Both ways until either side ends. */
    private static void pipe(Stream stream, InputStream in, OutputStream out, Runnable macGone) throws IOException {
        start("from-mac", () -> {
            try {
                byte[] d;
                while ((d = stream.read()) != null) { out.write(d); out.flush(); }
            } catch (Exception ignored) { }
            macGone.run();
        });
        byte[] buf = new byte[MAX_FRAME];
        try {
            int n;
            while ((n = in.read(buf)) > 0) stream.write(buf, n);
        } catch (Exception ignored) { }
    }

    /** One encrypted connection. */
    private static final class Stream {
        private final DataInputStream in;
        private final DataOutputStream out;
        private final SecretKeySpec m2p, p2m;
        private final Cipher open, seal;
        private long received, sent;

        Stream(Socket s, byte[] key) throws Exception {
            in = new DataInputStream(new java.io.BufferedInputStream(s.getInputStream(), MAX_FRAME));
            out = new DataOutputStream(new BufferedOutputStream(s.getOutputStream(), MAX_FRAME + 32));
            byte[] hello = new byte[20];
            in.readFully(hello);
            if (!new String(hello, 0, 4, StandardCharsets.US_ASCII).equals("PT1\n")) throw new IOException("not Portoid");
            byte[] macNonce = Arrays.copyOfRange(hello, 4, 20), phoneNonce = new byte[16];
            new SecureRandom().nextBytes(phoneNonce);
            out.write(phoneNonce);
            out.flush();
            m2p = derive(key, "m2p", macNonce, phoneNonce);
            p2m = derive(key, "p2m", macNonce, phoneNonce);
            open = Cipher.getInstance("AES/GCM/NoPadding");
            seal = Cipher.getInstance("AES/GCM/NoPadding");
        }

        private static SecretKeySpec derive(byte[] key, String way, byte[] m, byte[] p) throws Exception {
            Mac h = Mac.getInstance("HmacSHA256");
            h.init(new SecretKeySpec(key, "HmacSHA256"));
            h.update(("portoid tunnel v1 " + way).getBytes(StandardCharsets.UTF_8));
            h.update(m);
            return new SecretKeySpec(h.doFinal(p), "AES");
        }

        private static GCMParameterSpec nonce(long counter) {
            return new GCMParameterSpec(128, ByteBuffer.allocate(12).putInt(0).putLong(counter).array());
        }

        /** The next message, or null at the end. Throws if it wasn't sealed with this window's key. */
        byte[] read() throws Exception {
            int n;
            try { n = in.readInt(); } catch (java.io.EOFException e) { return null; }
            if (n < 16 || n > MAX_FRAME + 16) throw new IOException("bad frame");
            byte[] d = new byte[n];
            in.readFully(d);
            open.init(Cipher.DECRYPT_MODE, m2p, nonce(received++));
            return open.doFinal(d);
        }

        void write(byte[] d) throws Exception { write(d, d.length); }

        synchronized void write(byte[] d, int n) throws Exception {
            seal.init(Cipher.ENCRYPT_MODE, p2m, nonce(sent++));
            byte[] c = seal.doFinal(d, 0, n);
            out.writeInt(c.length);
            out.write(c);
            out.flush();
        }
    }
}
