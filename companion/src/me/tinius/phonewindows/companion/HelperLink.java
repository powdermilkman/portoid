package me.tinius.phonewindows.companion;

import android.os.Bundle;
import android.os.IBinder;
import android.os.Parcel;

/**
 * The link to Portoid's helper on the phone (shell user, started over adb). SELinux keeps apps
 * and the shell off each other's sockets, so the helper sends a Binder here every 30 s (through
 * the DUMP-protected Command receiver) and requests are Binder calls into it.
 */
final class HelperLink {
    private static IBinder binder;

    static synchronized void received(Bundle link) {
        IBinder b = link == null ? null : link.getBinder("binder");
        if (b != null && b.isBinderAlive()) binder = b;
    }

    static boolean connected() {
        IBinder b;
        synchronized (HelperLink.class) { b = binder; }
        return b != null && b.isBinderAlive();
    }

    /** One command to the helper; "error ..." if it isn't reachable. Blocks: not on the main thread. */
    static String ask(String cmd) {
        IBinder b;
        synchronized (HelperLink.class) { b = binder; }
        if (b == null || !b.isBinderAlive()) {
            return "error helper not running (connect the Mac over Wi-Fi or USB once after a restart)";
        }
        Parcel data = Parcel.obtain(), reply = Parcel.obtain();
        try {
            data.writeString(cmd);
            b.transact(1, data, reply, 0);
            String r = reply.readString();
            return r == null ? "error no answer" : r;
        } catch (Exception e) {
            return "error helper not running (connect the Mac over Wi-Fi or USB once after a restart)";
        } finally {
            data.recycle();
            reply.recycle();
        }
    }
}
