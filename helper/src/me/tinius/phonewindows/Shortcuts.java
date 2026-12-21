package me.tinius.phonewindows;

import android.app.ActivityOptions;
import android.content.Context;
import android.content.pm.LauncherApps;
import android.content.pm.ShortcutInfo;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.drawable.Drawable;
import android.os.Process;
import android.os.UserHandle;
import android.util.Base64;

import java.io.ByteArrayOutputStream;
import java.util.ArrayList;
import java.util.List;

/**
 * An app's launcher shortcuts (what a long press on its icon shows), and starting one on a given
 * display. Runs as the shell user, which may use shortcuts (ACCESS_SHORTCUTS).
 *
 *   list PACKAGE...          one line per shortcut: package \t id \t label \t base64 PNG icon
 *   start PACKAGE ID DISPLAY starts it on that display; prints "ok" or the error
 */
public final class Shortcuts {
    public static void main(String[] args) throws Exception {
        android.os.Looper.prepareMainLooper();
        LauncherApps la = launcherApps();
        UserHandle user = Process.myUserHandle();
        if (args.length >= 1 && args[0].equals("list")) {
            StringBuilder out = new StringBuilder();
            for (int i = 1; i < args.length; i++) {
                for (ShortcutInfo s : query(la, args[i], user)) {
                    CharSequence label = s.getShortLabel() != null ? s.getShortLabel() : s.getLongLabel();
                    if (label == null || !s.isEnabled()) continue;
                    out.append(args[i]).append('\t').append(clean(s.getId())).append('\t')
                       .append(clean(label.toString())).append('\t').append(icon(la, s)).append('\n');
                }
            }
            System.out.print(out);
        } else if (args.length == 4 && args[0].equals("start")) {
            try {
                ActivityOptions o = ActivityOptions.makeBasic();
                o.setLaunchDisplayId(Integer.parseInt(args[3]));
                la.startShortcut(args[1], args[2], null, o.toBundle(), user);
                System.out.println("ok");
            } catch (Exception e) {
                System.out.println("error " + e);
            }
        } else {
            System.out.println("usage: list PACKAGE... | start PACKAGE ID DISPLAY");
        }
    }

    /** LauncherApps speaking as the shell (whose uid we run as), built by hand: the usual
     *  getSystemService route needs a full app context, which app_process doesn't have. */
    private static LauncherApps launcherApps() throws Exception {
        Context sys = IconDump.systemContext();
        Context shell = new android.content.ContextWrapper(sys) {
            @Override public String getPackageName() { return "com.android.shell"; }
            @Override public String getOpPackageName() { return "com.android.shell"; }
            @Override public String getAttributionTag() { return null; }
        };
        Class<?> sm = Class.forName("android.os.ServiceManager");
        Object binder = sm.getMethod("getService", String.class).invoke(null, "launcherapps");
        Class<?> stub = Class.forName("android.content.pm.ILauncherApps$Stub");
        Object service = stub.getMethod("asInterface", android.os.IBinder.class).invoke(null, binder);
        Class<?> iface = Class.forName("android.content.pm.ILauncherApps");
        java.lang.reflect.Constructor<LauncherApps> c = LauncherApps.class.getDeclaredConstructor(Context.class, iface);
        c.setAccessible(true);
        return c.newInstance(shell, service);
    }

    /** Manifest and dynamic shortcuts, in the launcher's order (static first, by rank). */
    private static List<ShortcutInfo> query(LauncherApps la, String pkg, UserHandle user) {
        LauncherApps.ShortcutQuery q = new LauncherApps.ShortcutQuery();
        q.setPackage(pkg);
        q.setQueryFlags(LauncherApps.ShortcutQuery.FLAG_MATCH_MANIFEST | LauncherApps.ShortcutQuery.FLAG_MATCH_DYNAMIC);
        List<ShortcutInfo> list;
        try { list = la.getShortcuts(q, user); } catch (Exception e) { list = null; }
        if (list == null) return new ArrayList<>();
        list = new ArrayList<>(list);
        list.sort((a, b) -> a.isDeclaredInManifest() != b.isDeclaredInManifest()
                ? (a.isDeclaredInManifest() ? -1 : 1) : Integer.compare(a.getRank(), b.getRank()));
        return list.size() > 6 ? list.subList(0, 6) : list;
    }

    private static String icon(LauncherApps la, ShortcutInfo s) {
        try {
            Drawable d = la.getShortcutIconDrawable(s, 320);
            if (d == null) return "";
            int px = 64;
            Bitmap b = Bitmap.createBitmap(px, px, Bitmap.Config.ARGB_8888);
            d.setBounds(0, 0, px, px);
            d.draw(new Canvas(b));
            ByteArrayOutputStream png = new ByteArrayOutputStream();
            b.compress(Bitmap.CompressFormat.PNG, 100, png);
            return Base64.encodeToString(png.toByteArray(), Base64.NO_WRAP);
        } catch (Exception e) {
            return "";
        }
    }

    private static String clean(String s) { return s.replace('\t', ' ').replace('\n', ' ').replace('\r', ' '); }
}
