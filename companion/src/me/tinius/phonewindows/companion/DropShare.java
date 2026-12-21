package me.tinius.phonewindows.companion;

import android.app.Activity;
import android.os.Bundle;

/**
 * Opens an app's share screen for files dropped on its window on the Mac. Started by the Mac
 * (am start --display N) and gone at once: Android lets an app open another app's screen only
 * from the foreground, so the share goes through this invisible screen.
 */
public final class DropShare extends Activity {
    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        try {
            String names = getIntent().getStringExtra("names");
            String pkg = getIntent().getStringExtra("pkg");
            int display = getDisplay() != null ? getDisplay().getDisplayId() : 0;
            if (names != null && pkg != null) {
                String r = Drops.share(this, pkg, display, names.split("\n"));
                android.util.Log.i("PortoidDrop", "share: " + r);
            }
        } catch (Exception e) {
            android.util.Log.w("PortoidDrop", "share failed", e);
        }
        finish();
        overridePendingTransition(0, 0);
    }
}
