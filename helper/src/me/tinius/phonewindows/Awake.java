package me.tinius.phonewindows;

import android.content.Context;
import android.os.Looper;
import android.os.PowerManager;

import java.lang.reflect.Method;

/**
 * Keeps one display (a PhoneWindows virtual display) on while this runs:
 *   Awake <displayId>
 * Holds a screen wake lock attributed to that display's power group, waking it if it's asleep.
 * Exits (releasing the lock) when stdin closes, i.e. when the Mac side goes away.
 */
public final class Awake {
    @SuppressWarnings("deprecation")
    public static void main(String[] args) throws Exception {
        int displayId = Integer.parseInt(args[0]);
        Looper.prepareMainLooper();
        Context ctx = IconDump.systemContext();
        PowerManager pm = ctx.getSystemService(PowerManager.class);
        int level = PowerManager.SCREEN_BRIGHT_WAKE_LOCK | PowerManager.ACQUIRE_CAUSES_WAKEUP;
        Method m = PowerManager.class.getMethod("newWakeLock", int.class, String.class, int.class);
        PowerManager.WakeLock lock = (PowerManager.WakeLock) m.invoke(pm, level, "PhoneWindows:display" + displayId, displayId);
        lock.setReferenceCounted(false);
        lock.acquire();
        System.out.println("held " + displayId);
        System.out.flush();
        try { while (System.in.read() != -1) { /* any input: re-acquire (wakes it again) */ lock.acquire(); } }
        finally { lock.release(); }
    }
}
