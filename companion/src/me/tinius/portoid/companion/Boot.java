package me.tinius.portoid.companion;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.provider.Settings;

/**
 * After the phone restarts: switch wireless debugging back on (allowed by the
 * WRITE_SECURE_SETTINGS permission Portoid grants over adb) so the Mac can reconnect by itself,
 * and bring back the Bluetooth hotspot service if it was set up (also after an update of this app). Android turns wireless debugging
 * off again while Wi-Fi isn't connected, so the hotspot service also re-enables it whenever Wi-Fi
 * connects.
 */
public final class Boot extends BroadcastReceiver {
    @Override
    public void onReceive(Context ctx, Intent intent) {
        String a = intent.getAction();
        if (Intent.ACTION_LOCKED_BOOT_COMPLETED.equals(a)) {
            // Credential-protected storage isn't available yet: only the global setting.
            enableWirelessDebugging(ctx);
            return;
        }
        // An update of this app stops the Bluetooth service too.
        if (!Intent.ACTION_BOOT_COMPLETED.equals(a) && !Intent.ACTION_MY_PACKAGE_REPLACED.equals(a)) return;
        if (Intent.ACTION_BOOT_COMPLETED.equals(a)) enableWirelessDebugging(ctx);
        try {
            if (Hotspot.enabled(ctx)) ctx.startForegroundService(new Intent(ctx, Hotspot.class));
        } catch (Exception ignored) { }
    }

    static void enableWirelessDebugging(Context ctx) {
        try { Settings.Global.putInt(ctx.getContentResolver(), "adb_wifi_enabled", 1); } catch (Exception ignored) { }
    }
}
