package me.tinius.phonewindows.companion;

import android.Manifest;
import android.app.Activity;
import android.app.NotificationManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.graphics.Typeface;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.PowerManager;
import android.provider.Settings;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Switch;
import android.widget.TextView;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Set;

/**
 * Portoid's screen on the phone: whether everything the Mac needs is allowed, with a button to fix
 * each thing that isn't, and the phone-side notification settings (forwarding on or off, and which
 * apps are kept off the Mac). Built in code: the companion has no layout resources.
 */
public final class MainActivity extends Activity {
    static final String PREFS = "mullion";
    static final String FORWARD = "forward";
    static final String MUTED = "muted";        // packages whose notifications stay on the phone
    static final String SEEN = "seen";          // packages that have posted, to list them here

    private LinearLayout root;

    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        requestWindowFeature(android.view.Window.FEATURE_NO_TITLE);
        ScrollView scroll = new ScrollView(this);
        root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        int p = dp(20);
        root.setPadding(p, p, p, p);
        scroll.addView(root);
        // Edge to edge (Android 15): keep content clear of the status and navigation bars.
        scroll.setOnApplyWindowInsetsListener((v, insets) -> {
            android.graphics.Insets i = insets.getInsets(android.view.WindowInsets.Type.systemBars());
            v.setPadding(i.left, i.top, i.right, i.bottom);
            return insets;
        });
        setContentView(scroll);
    }

    @Override protected void onResume() {
        super.onResume();
        build();
    }

    private void build() {
        root.removeAllViews();
        SharedPreferences prefs = getSharedPreferences(PREFS, MODE_PRIVATE);

        TextView title = text("Portoid", 30, true);
        root.addView(title);
        boolean connected = Listener.macConnected();
        TextView sub = text(connected ? "Connected to your Mac" : "Not connected to a Mac right now", 15, false);
        sub.setAlpha(0.7f);
        root.addView(sub);
        TextView about = text("Portoid on your Mac opens this phone's apps in Mac windows and shows its "
                + "notifications. This app lets you reply to notifications from the Mac.", 14, false);
        about.setAlpha(0.7f);
        about.setPadding(0, dp(8), 0, 0);
        root.addView(about);

        // Checks
        root.addView(header("Checks"));
        LinearLayout checks = card();
        boolean listener = getSystemService(NotificationManager.class)
                .isNotificationListenerAccessGranted(new ComponentName(this, Listener.class));
        check(checks, "Notification access", listener,
                listener ? "The Mac gets notifications and can reply to them."
                         : "Needed to send notifications to the Mac and reply from it.",
                "Open", () -> open(new Intent(Settings.ACTION_NOTIFICATION_LISTENER_DETAIL_SETTINGS)
                        .putExtra(Settings.EXTRA_NOTIFICATION_LISTENER_COMPONENT_NAME,
                                new ComponentName(this, Listener.class).flattenToString())));
        boolean battery = getSystemService(PowerManager.class).isIgnoringBatteryOptimizations(getPackageName());
        check(checks, "Battery optimisation off", battery,
                battery ? "Android won't stop Portoid in the background."
                        : "Android may stop Portoid in the background, delaying notifications on the Mac.",
                "Open", () -> open(new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                        Uri.parse("package:" + getPackageName()))));
        boolean typing = Typing.instance != null;
        check(checks, "Typing emoji from the Mac", typing,
                typing ? "On. Emoji and accented letters typed on the Mac reach phone apps."
                       : "Optional. Turn on \"Portoid typing\" in Accessibility to type emoji and accented letters from the Mac.",
                "Open", () -> open(new Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)));
        boolean post = checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED;
        check(checks, "Notifications from Portoid", post,
                post ? "Allowed (only used for the test notification)."
                     : "Only needed for the test notification below.",
                "Allow", () -> requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, 1));
        // Android hides the wireless debugging setting from apps, so a live link from the Mac is the proof.
        boolean usbAdb = Settings.Global.getInt(getContentResolver(), Settings.Global.ADB_ENABLED, 0) == 1;
        check(checks, "Connection to the Mac", connected,
                connected ? "Working."
                          : usbAdb ? "Not connected. Check Wireless debugging is on and the Mac is on the same Wi-Fi, "
                                     + "or plug in a USB cable."
                                   : "USB debugging is off, so the Mac can't connect. Turn it on in Developer options.",
                "Open", () -> open(new Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS)));
        long timeout = Settings.Global.getLong(getContentResolver(), "adb_allowed_connection_time", 604800000L);
        boolean noTimeout = timeout == 0;
        check(checks, "Pairing doesn't expire", noTimeout,
                noTimeout ? "\"Disable adb authorization timeout\" is on."
                          : "Android forgets the Mac after 7 days without a connection. Turn on "
                            + "\"Disable adb authorization timeout\" in Developer options.",
                "Open", () -> open(new Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS)));
        root.addView(checks);

        // Notifications
        root.addView(header("Notifications"));
        LinearLayout notif = card();
        boolean forward = prefs.getBoolean(FORWARD, true);
        Switch fw = new Switch(this);
        fw.setText("Send notifications to the Mac");
        fw.setTextSize(16);
        fw.setChecked(forward);
        fw.setPadding(0, dp(6), 0, dp(6));
        fw.setOnCheckedChangeListener((v, on) -> {
            prefs.edit().putBoolean(FORWARD, on).apply();
            build();
        });
        notif.addView(fw);
        if (forward) {
            Set<String> seen = prefs.getStringSet(SEEN, Collections.emptySet());
            Set<String> muted = prefs.getStringSet(MUTED, Collections.emptySet());
            List<String[]> apps = new ArrayList<>();   // {label, package}
            PackageManager pm = getPackageManager();
            for (String pkg : seen) {
                try {
                    ApplicationInfo ai = pm.getApplicationInfo(pkg, 0);
                    apps.add(new String[]{pm.getApplicationLabel(ai).toString(), pkg});
                } catch (PackageManager.NameNotFoundException ignored) { }
            }
            apps.sort((x, y) -> x[0].compareToIgnoreCase(y[0]));
            TextView hint = text(apps.isEmpty()
                    ? "Apps appear here once they've shown a notification."
                    : "Apps that have shown notifications. Turn one off to keep its notifications on the phone.", 13, false);
            hint.setAlpha(0.7f);
            hint.setPadding(0, dp(6), 0, dp(6));
            notif.addView(hint);
            for (String[] a : apps) notif.addView(appRow(a[0], a[1], !muted.contains(a[1]), prefs));
        }
        root.addView(notif);

        Button test = new Button(this);
        test.setText("Send a test notification");
        test.setOnClickListener(v -> {
            if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, 1);
                return;
            }
            TestReply.post(this, "Reply to this from the Mac");
        });
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(12);
        root.addView(test, lp);

        TextView foot = text("Version " + versionName() + ". Everything else is set in Portoid on your Mac.", 12, false);
        foot.setAlpha(0.5f);
        foot.setPadding(0, dp(16), 0, 0);
        root.addView(foot);
    }

    @Override public void onRequestPermissionsResult(int code, String[] perms, int[] results) { build(); }

    // ---- views ----

    private View appRow(String label, String pkg, boolean on, SharedPreferences prefs) {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(0, dp(4), 0, dp(4));
        ImageView icon = new ImageView(this);
        try {
            Drawable d = getPackageManager().getApplicationIcon(pkg);
            icon.setImageDrawable(d);
        } catch (PackageManager.NameNotFoundException ignored) { }
        row.addView(icon, new LinearLayout.LayoutParams(dp(32), dp(32)));
        Switch s = new Switch(this);
        s.setText(label);
        s.setTextSize(15);
        s.setChecked(on);
        s.setOnCheckedChangeListener((v, checked) -> {
            Set<String> muted = new java.util.HashSet<>(prefs.getStringSet(MUTED, Collections.emptySet()));
            if (checked) muted.remove(pkg); else muted.add(pkg);
            prefs.edit().putStringSet(MUTED, muted).apply();
        });
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1);
        lp.leftMargin = dp(12);
        row.addView(s, lp);
        return row;
    }

    private void check(LinearLayout parent, String name, boolean ok, String detail, String action, Runnable fix) {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(0, dp(8), 0, dp(8));
        TextView mark = text(ok ? "✓" : "!", 18, true);
        mark.setTextColor(ok ? 0xff2ea86b : 0xffe08a00);
        mark.setGravity(Gravity.CENTER);
        row.addView(mark, new LinearLayout.LayoutParams(dp(28), ViewGroup.LayoutParams.WRAP_CONTENT));
        LinearLayout col = new LinearLayout(this);
        col.setOrientation(LinearLayout.VERTICAL);
        col.addView(text(name, 16, false));
        TextView d = text(detail, 13, false);
        d.setAlpha(0.7f);
        col.addView(d);
        row.addView(col, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1));
        if (!ok) {
            Button b = new Button(this);
            b.setText(action);
            b.setOnClickListener(v -> fix.run());
            row.addView(b);
        }
        parent.addView(row);
    }

    private LinearLayout card() {
        LinearLayout c = new LinearLayout(this);
        c.setOrientation(LinearLayout.VERTICAL);
        int p = dp(14);
        c.setPadding(p, dp(6), p, dp(6));
        GradientDrawable bg = new GradientDrawable();
        bg.setCornerRadius(dp(18));
        TypedValue tv = new TypedValue();
        getTheme().resolveAttribute(android.R.attr.colorBackground, tv, true);
        boolean dark = (getResources().getConfiguration().uiMode
                & android.content.res.Configuration.UI_MODE_NIGHT_MASK) == android.content.res.Configuration.UI_MODE_NIGHT_YES;
        bg.setColor(dark ? 0x14ffffff : 0x0a000000);
        c.setBackground(bg);
        return c;
    }

    private TextView header(String s) {
        TextView t = text(s, 14, true);
        t.setAlpha(0.6f);
        t.setPadding(dp(4), dp(22), 0, dp(8));
        return t;
    }

    private TextView text(String s, float size, boolean bold) {
        TextView t = new TextView(this);
        t.setText(s);
        t.setTextSize(size);
        if (bold) t.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        return t;
    }

    private void open(Intent i) {
        try { startActivity(i); }
        catch (Exception e) { startActivity(new Intent(Settings.ACTION_SETTINGS)); }
    }

    private String versionName() {
        try { return getPackageManager().getPackageInfo(getPackageName(), 0).versionName; }
        catch (PackageManager.NameNotFoundException e) { return "?"; }
    }

    private int dp(int v) { return Math.round(v * getResources().getDisplayMetrics().density); }

    static boolean muted(Context c, String pkg) {
        SharedPreferences p = c.getSharedPreferences(PREFS, MODE_PRIVATE);
        return !p.getBoolean(FORWARD, true) || p.getStringSet(MUTED, Collections.emptySet()).contains(pkg);
    }

    static void noteSeen(Context c, String pkg) {
        SharedPreferences p = c.getSharedPreferences(PREFS, MODE_PRIVATE);
        Set<String> seen = p.getStringSet(SEEN, Collections.emptySet());
        if (seen.contains(pkg)) return;
        Set<String> next = new java.util.HashSet<>(seen);
        next.add(pkg);
        p.edit().putStringSet(SEEN, next).apply();
    }
}
