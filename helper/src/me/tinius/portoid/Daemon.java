package me.tinius.portoid;

import android.content.AttributionSource;
import android.content.Context;
import android.content.ContextWrapper;
import android.os.IBinder;
import android.os.Looper;
import android.os.Process;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.lang.reflect.Constructor;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.function.Supplier;

/**
 * Portoid's long-lived helper on the phone, started over adb (it runs as the shell user, which
 * may switch tethering on; ordinary apps can't on Android 16+). It stays up after adb goes away
 * (until the phone restarts), so Portoid's phone app can ask it to turn the hotspot on when the
 * Mac has no network, e.g. over Bluetooth.
 *
 *   app_process / me.tinius.portoid.Daemon serve          dial in to Portoid's phone app and serve it
 *   app_process / me.tinius.portoid.Daemon <command>      run one command and print the answer
 * Commands: ping | hotspot-status | hotspot-on | hotspot-off
 *           wifi-add <base64 name> open|owe|wpa2|wpa3 [<base64 password>]   saves a Wi-Fi network
 *           tunnel-open <base64 key>   an encrypted port for one app window (Tunnel.java; serve only)
 * Answers are one line: "ok ..." or "error ...".
 */
public final class Daemon {
    static final String COMPANION = "me.tinius.portoid.companion";
    static final int VERSION = 4;
    private static Context ctx;

    public static void main(String[] args) throws Exception {
        if (Looper.getMainLooper() == null) Looper.prepareMainLooper();
        if (args.length == 0 || "serve".equals(args[0])) {
            // If the helper ever stops, leave a note on why (Portoid starts it again on its next check).
            Thread.setDefaultUncaughtExceptionHandler((th, e) -> {
                try (java.io.PrintWriter w = new java.io.PrintWriter(new java.io.FileWriter("/data/local/tmp/portoid-helper.log", true))) {
                    w.println(new java.util.Date() + " helper stopped: " + e);
                    for (StackTraceElement el : e.getStackTrace()) w.println("  at " + el);
                } catch (Exception ignored) { }
                System.exit(1);
            });
        }
        ctx = new ShellContext(IconDump.systemContext());
        if (args.length > 0 && !"serve".equals(args[0])) {
            System.out.println(run(args[0]));
            System.exit(0);
        }
        serve();
    }

    /**
     * SELinux keeps apps and the shell from connecting to each other's sockets, but Binder calls
     * from apps to the shell are allowed (Shizuku works the same way). So the helper hands Portoid's
     * phone app a Binder in a broadcast (repeated, in case the app restarted), and the app calls it.
     * The broadcast goes to the app's receiver, which only senders holding DUMP (the shell) reach.
     */
    private static void serve() throws Exception {
        android.os.Binder binder = new android.os.Binder() {
            @Override
            protected boolean onTransact(int code, android.os.Parcel data, android.os.Parcel reply, int flags) {
                if (code != 1) return false;
                int uid = android.os.Binder.getCallingUid();
                int app;
                try { app = ctx.getPackageManager().getPackageUid(COMPANION, 0); } catch (Exception e) { app = -2; }
                String answer = uid == app || uid == Process.SHELL_UID || uid == 0
                        ? run(data.readString()) : "error not allowed";
                if (reply != null) reply.writeString(answer);
                return true;
            }
        };
        System.out.println("ready");
        System.out.flush();
        while (true) {
            try { sendBinder(binder); } catch (Throwable ignored) { }
            Thread.sleep(30_000);
        }
    }

    private static void sendBinder(android.os.IBinder binder) throws Exception {
        android.content.Intent intent = new android.content.Intent();
        intent.setComponent(new android.content.ComponentName(COMPANION, COMPANION + ".Command"));
        intent.putExtra("cmd", "helper-binder");
        android.os.Bundle b = new android.os.Bundle();
        b.putBinder("binder", binder);
        intent.putExtra("link", b);
        Object am = Class.forName("android.app.ActivityManager").getMethod("getService").invoke(null);
        Method m = null;
        for (Method x : am.getClass().getMethods()) {
            if (x.getName().equals("broadcastIntentWithFeature") && (m == null || x.getParameterTypes().length > m.getParameterTypes().length)) m = x;
        }
        if (m == null) throw new IllegalStateException("no broadcastIntentWithFeature");
        Class<?>[] p = m.getParameterTypes();
        Object[] a = new Object[p.length];
        int lastInt = -1;
        for (int i = 0; i < p.length; i++) if (p[i] == int.class) lastInt = i;
        for (int i = 0; i < p.length; i++) {
            if (p[i] == android.content.Intent.class) a[i] = intent;
            else if (p[i] == int.class) a[i] = i == lastInt ? 0 : -1;   // resultCode, appOp = none; userId 0
            else if (p[i] == boolean.class) a[i] = false;
            else a[i] = null;
        }
        m.invoke(am, a);
    }

    /** Saves a network (the phone joins it when in range). Arguments go to `cmd wifi` as an
     *  argument list: no shell, so nothing in a name or password is interpreted. */
    static String addWifi(String[] a) throws Exception {
        if (a.length < 2) return "error usage";
        String ssid = new String(android.util.Base64.decode(a[0], android.util.Base64.DEFAULT), java.nio.charset.StandardCharsets.UTF_8);
        String kind = a[1];
        if (!kind.matches("open|owe|wpa2|wpa3")) return "error unknown security " + kind;
        java.util.List<String> args = new java.util.ArrayList<>(java.util.Arrays.asList("cmd", "wifi", "add-network", ssid, kind));
        if (!kind.equals("open") && !kind.equals("owe")) {
            if (a.length < 3) return "error no password";
            args.add(new String(android.util.Base64.decode(a[2], android.util.Base64.DEFAULT), java.nio.charset.StandardCharsets.UTF_8));
        }
        java.lang.Process p = new ProcessBuilder(args).redirectErrorStream(true).start();
        String out = new String(p.getInputStream().readAllBytes(), java.nio.charset.StandardCharsets.UTF_8).trim();
        int rc = p.waitFor();
        if (rc != 0 || out.toLowerCase().contains("error") || out.toLowerCase().contains("exception"))
            return "error " + out.replace('\n', ' ');
        return "ok saved";
    }

    static String run(String cmd) {
        try {
            switch (cmd) {
                case "ping": return "ok portoid-helper " + VERSION;
                case "hotspot-status": return "ok " + hotspotStatus();
                case "hotspot-on": return startHotspot();
                case "hotspot-off": return stopHotspot();
                default:
                    if (cmd.startsWith("tunnel-open ")) return Tunnel.open(cmd.substring(12).trim());
                    if (cmd.startsWith("wifi-add ")) return addWifi(cmd.substring(9).trim().split(" "));
                    return "error unknown command";
            }
        } catch (Throwable t) {
            Throwable c = t.getCause() != null ? t.getCause() : t;
            return "error " + c.getClass().getSimpleName() + ": " + c.getMessage();
        }
    }

    // MARK: Hotspot

    private static Object tethering() throws Exception {
        Class<?> tm = Class.forName("android.net.TetheringManager");
        Constructor<?> c = tm.getConstructor(Context.class, Supplier.class);
        Class<?> sm = Class.forName("android.os.ServiceManager");
        Method get = sm.getMethod("getService", String.class);
        Supplier<IBinder> binder = () -> {
            try { return (IBinder) get.invoke(null, "tethering"); } catch (Exception e) { return null; }
        };
        return c.newInstance(ctx, binder);
    }

    private static Object wifi() throws Exception {
        Class<?> sm = Class.forName("android.os.ServiceManager");
        IBinder b = (IBinder) sm.getMethod("getService", String.class).invoke(null, "wifi");
        Class<?> stub = Class.forName("android.net.wifi.IWifiManager$Stub");
        Object iface = stub.getMethod("asInterface", IBinder.class).invoke(null, b);
        Class<?> wm = Class.forName("android.net.wifi.WifiManager");
        for (Constructor<?> c : wm.getDeclaredConstructors()) {
            Class<?>[] p = c.getParameterTypes();
            if (p.length >= 2 && p[0] == Context.class && p[1].getName().equals("android.net.wifi.IWifiManager")) {
                c.setAccessible(true);
                Object[] a = new Object[p.length];
                a[0] = ctx; a[1] = iface;
                for (int i = 2; i < p.length; i++) a[i] = p[i] == Looper.class ? Looper.getMainLooper() : null;
                return c.newInstance(a);
            }
        }
        throw new IllegalStateException("no WifiManager constructor");
    }

    /** {"on":bool,"ssid":"...","passphrase":"...","security":N} */
    private static String hotspotStatus() throws Exception {
        Object wm = wifi();
        int state = (int) wm.getClass().getMethod("getWifiApState").invoke(wm);
        boolean on = state == 13;   // WIFI_AP_STATE_ENABLED
        Object cfg = wm.getClass().getMethod("getSoftApConfiguration").invoke(wm);
        String ssid = "", pass = "";
        int security = -1;
        if (cfg != null) {
            Object w = cfg.getClass().getMethod("getWifiSsid").invoke(cfg);
            ssid = w != null ? String.valueOf(w).replaceAll("^\"|\"$", "") : String.valueOf(cfg.getClass().getMethod("getSsid").invoke(cfg));
            Object p = cfg.getClass().getMethod("getPassphrase").invoke(cfg);
            pass = p == null ? "" : String.valueOf(p);
            security = (int) cfg.getClass().getMethod("getSecurityType").invoke(cfg);
        }
        return "{\"on\":" + on + ",\"state\":" + state + ",\"ssid\":" + quote(ssid)
                + ",\"passphrase\":" + quote(pass) + ",\"security\":" + security + "}";
    }

    private static String startHotspot() throws Exception {
        Object tm = tethering();
        Class<?> builder = Class.forName("android.net.TetheringManager$TetheringRequest$Builder");
        Object b = builder.getConstructor(int.class).newInstance(0);   // TETHERING_WIFI
        try { builder.getMethod("setExemptFromEntitlementCheck", boolean.class).invoke(b, true); } catch (Exception ignored) { }
        try { builder.getMethod("setShouldShowEntitlementUi", boolean.class).invoke(b, false); } catch (Exception ignored) { }
        Object request = builder.getMethod("build").invoke(b);
        Class<?> cbClass = Class.forName("android.net.TetheringManager$StartTetheringCallback");
        CountDownLatch done = new CountDownLatch(1);
        final String[] result = { "error no answer from tethering" };
        Object cb = Proxy.newProxyInstance(cbClass.getClassLoader(), new Class<?>[] { cbClass }, (proxy, m, a) -> {
            if (m.getName().equals("onTetheringStarted")) { result[0] = "ok started"; done.countDown(); }
            else if (m.getName().equals("onTetheringFailed")) { result[0] = "error tethering failed: " + (a != null && a.length > 0 ? a[0] : "?"); done.countDown(); }
            else if (m.getName().equals("hashCode")) return System.identityHashCode(proxy);
            else if (m.getName().equals("equals")) return proxy == a[0];
            else if (m.getName().equals("toString")) return "PortoidTetheringCallback";
            return null;
        });
        Method start = tm.getClass().getMethod("startTethering", request.getClass(), java.util.concurrent.Executor.class, cbClass);
        start.invoke(tm, request, (java.util.concurrent.Executor) Runnable::run, cb);
        done.await(15, TimeUnit.SECONDS);
        // 18 = TETHER_ERROR_DUPLICATE_REQUEST: a start is already under way; wait for it.
        if (result[0].startsWith("ok") || result[0].endsWith(": 18") || result[0].startsWith("error no answer")) {
            for (int i = 0; i < 20; i++) {
                if (hotspotStatus().contains("\"on\":true")) return "ok started";
                Thread.sleep(500);
            }
            return result[0].startsWith("ok") ? "error hotspot didn't come up" : result[0];
        }
        return result[0];
    }

    private static String stopHotspot() throws Exception {
        Object tm = tethering();
        tm.getClass().getMethod("stopTethering", int.class).invoke(tm, 0);
        return "ok stopped";
    }

    private static String quote(String s) {
        StringBuilder b = new StringBuilder("\"");
        for (char c : s.toCharArray()) {
            if (c == '"' || c == '\\') b.append('\\').append(c);
            else if (c < 0x20) b.append(String.format("\\u%04x", (int) c));
            else b.append(c);
        }
        return b.append('"').toString();
    }

    /** The system context, but acting as the shell package (whose permissions this process has). */
    static final class ShellContext extends ContextWrapper {
        ShellContext(Context base) { super(base); }
        @Override public String getPackageName() { return "com.android.shell"; }
        @Override public String getOpPackageName() { return "com.android.shell"; }
        @Override public AttributionSource getAttributionSource() {
            return new AttributionSource.Builder(Process.SHELL_UID).setPackageName("com.android.shell").build();
        }
        @Override public Context getApplicationContext() { return this; }
    }
}
