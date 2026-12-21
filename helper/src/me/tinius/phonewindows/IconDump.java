package me.tinius.phonewindows;

import android.content.Context;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.drawable.Drawable;
import android.os.Looper;

import java.io.File;
import java.io.FileOutputStream;
import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.util.ArrayList;
import java.util.List;

/**
 * Run on the phone as the shell user, like scrcpy's server:
 *   CLASSPATH=/data/local/tmp/phonewindows-icons.jar app_process / me.tinius.phonewindows.IconDump <outDir> <size> [pkg...]
 * Writes <outDir>/<pkg>.png with each app's launcher icon (adaptive icons drawn with the
 * phone's own mask). Prints "ok <pkg>" or "fail <pkg> <reason>" per app. Nothing stays installed.
 */
public final class IconDump {
    public static void main(String[] args) throws Exception {
        if (args.length < 2) {
            System.err.println("usage: IconDump <outDir> <size> [pkg...]");
            System.exit(2);
        }
        Looper.prepareMainLooper();
        Context ctx = systemContext();
        PackageManager pm = ctx.getPackageManager();

        File out = new File(args[0]);
        out.mkdirs();
        int size = Integer.parseInt(args[1]);

        List<String> pkgs = new ArrayList<>();
        for (int i = 2; i < args.length; i++) pkgs.add(args[i]);
        if (pkgs.isEmpty()) {
            for (ApplicationInfo ai : pm.getInstalledApplications(0)) pkgs.add(ai.packageName);
        }

        for (String pkg : pkgs) {
            try {
                Drawable d = null;
                Intent launch = pm.getLaunchIntentForPackage(pkg);
                if (launch != null) {
                    ResolveInfo ri = pm.resolveActivity(launch, 0);
                    if (ri != null) d = ri.loadIcon(pm);
                }
                if (d == null) d = pm.getApplicationIcon(pkg);

                Bitmap bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888);
                Canvas canvas = new Canvas(bmp);
                d.setBounds(0, 0, size, size);
                d.draw(canvas);
                try (FileOutputStream fos = new FileOutputStream(new File(out, pkg + ".png"))) {
                    bmp.compress(Bitmap.CompressFormat.PNG, 100, fos);
                }
                bmp.recycle();
                System.out.println("ok " + pkg);
            } catch (Throwable t) {
                System.out.println("fail " + pkg + " " + t);
            }
        }
        System.exit(0);
    }

    /** Same trick scrcpy uses: make an ActivityThread and borrow its system context. */
    static Context systemContext() throws Exception {
        Class<?> at = Class.forName("android.app.ActivityThread");
        Constructor<?> c = at.getDeclaredConstructor();
        c.setAccessible(true);
        Object thread = c.newInstance();
        Field current = at.getDeclaredField("sCurrentActivityThread");
        current.setAccessible(true);
        current.set(null, thread);
        return (Context) at.getDeclaredMethod("getSystemContext").invoke(thread);
    }
}
