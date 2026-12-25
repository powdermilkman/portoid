package me.tinius.portoid.companion;

import android.app.Notification;
import android.app.RemoteInput;
import android.content.BroadcastReceiver;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.os.Bundle;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import android.util.Base64;

import java.nio.charset.StandardCharsets;

/**
 * Called by the Mac through adb (only the shell may: see the manifest):
 *   am broadcast -n me.tinius.portoid.companion/.Command --es cmd actions --es key KEY
 *       → result data: base64 of lines "index \t reply|action \t title"
 *   ... --es cmd reply  --es key KEY --ei index N --es text64 BASE64   (Quick Reply)
 *   ... --es cmd action --es key KEY --ei index N                      (e.g. "Mark as read")
 *   ... --es cmd call --es op answer|decline|end|mute|unmute|speaker|earpiece|hold|unhold|dtmf [--es digit D]
 *   ... --es cmd share-drop --es pkg PKG --ei display N --es names "a\nb"  (files dropped on a window)
 * Result code 1 = done, 0 = failed (result data says why).
 */
public final class Command extends BroadcastReceiver {
    @Override
    public void onReceive(Context ctx, Intent intent) {
        try {
            String out = run(ctx, intent);
            setResult(1, b64(out), null);
        } catch (Throwable t) {
            setResult(0, b64(String.valueOf(t)), null);
        }
    }

    static String run(Context ctx, Intent intent) throws Exception {
        String cmd = intent.getStringExtra("cmd");
        if ("drop-result".equals(cmd)) return DropDrag.lastResult;
        if ("paste-drop".equals(cmd)) {
            String r = Drops.copy(ctx, intent.getStringExtra("names").split("\n"));
            return "copied".equals(r) ? Typing.paste(intent.getIntExtra("display", 0)) : r;
        }
        if ("share-drop".equals(cmd)) {
            return Drops.share(ctx, intent.getStringExtra("pkg"), intent.getIntExtra("display", 0),
                    intent.getStringExtra("names").split("\n"));
        }
        if ("pin-ready".equals(cmd)) return Typing.pinReady();
        if ("ping".equals(cmd)) return Listener.instance != null ? "connected" : "not connected";
        if ("test-picture".equals(cmd)) { TestReply.postPicture(ctx); return "posted"; }
        if ("test".equals(cmd)) { TestReply.post(ctx, "Reply to this from the Mac"); return "posted"; }
        if ("hotspot-ble".equals(cmd)) return Hotspot.enable(ctx.getApplicationContext(), "", intent.getStringExtra("secret64"));
        // A computer with an id of its own, which keeps its key beside the others' (see Keys).
        if ("hotspot-ble-add".equals(cmd) || "hotspot-ble-remove".equals(cmd)) {
            String computer = intent.getStringExtra("computer");
            if (!Keys.validId(computer)) throw new IllegalArgumentException("bad computer id");
            return "hotspot-ble-add".equals(cmd)
                    ? Hotspot.enable(ctx.getApplicationContext(), computer, intent.getStringExtra("secret64"))
                    : Hotspot.disable(ctx.getApplicationContext(), computer);
        }
        if ("helper-binder".equals(cmd)) { HelperLink.received(intent.getBundleExtra("link")); return "ok"; }
        if ("helper-ping".equals(cmd)) {
            final Context app = ctx.getApplicationContext();
            final String[] r = { "error timeout" };
            Thread th = new Thread(() -> r[0] = Hotspot.askHelper(app, "ping"));
            th.start();
            try { th.join(5000); } catch (InterruptedException ignored) { }
            return r[0];
        }
        if ("hotspot-ble-off".equals(cmd)) return Hotspot.disable(ctx.getApplicationContext(), "");
        if ("clip".equals(cmd)) {
            String b64 = intent.getStringExtra("text64");
            return FromMac.clip(ctx, new String(Base64.decode(b64 == null ? "" : b64, Base64.DEFAULT), StandardCharsets.UTF_8));
        }
        if ("link".equals(cmd)) return FromMac.link(ctx, intent.getStringExtra("url"), intent.getStringExtra("title"));
        if ("type".equals(cmd)) {
            String text = new String(Base64.decode(intent.getStringExtra("text64"), Base64.DEFAULT), StandardCharsets.UTF_8);
            return Typing.type(text, intent.getIntExtra("display", 0));
        }
        if ("typing-status".equals(cmd)) return Typing.instance != null ? "on" : "off";
        if ("prompt-use-pin".equals(cmd)) return Typing.usePin();
        if ("prompt-ids".equals(cmd)) return Typing.promptIds();
        if ("media".equals(cmd)) return Media.control(intent.getStringExtra("op"), intent.getLongExtra("ms", 0));
        if ("ring".equals(cmd)) return Ring.start(ctx.getApplicationContext());
        if ("ring-stop".equals(cmd)) return Ring.stop(ctx.getApplicationContext());
        if ("ringing".equals(cmd)) return Ring.ringing() ? "yes" : "no";
        if ("call".equals(cmd)) return Calls.control(intent.getStringExtra("op"), intent.getStringExtra("digit"));
        if ("caller".equals(cmd)) {   // test: what a call from this number would show (photo as its size)
            org.json.JSONObject c = Calls.lookup(ctx, intent.getStringExtra("number"));
            if (c.has("photo")) c.put("photo", c.getString("photo").length() + " base64 chars");
            return c.toString();
        }
        if ("photo".equals(cmd)) {   // contact photo for a number: base64 JPEG, or empty
            org.json.JSONObject c = Calls.lookup(ctx, intent.getStringExtra("number"));
            return c.optString("photo", "");
        }
        if ("calls".equals(cmd)) return Calls.instance != null ? "bound" : "not bound";
        Listener l = Listener.instance;
        if (l == null) {
            NotificationListenerService.requestRebind(new ComponentName(ctx, Listener.class));
            throw new IllegalStateException("notification access not connected");
        }
        String key = intent.getStringExtra("key");
        StatusBarNotification[] found = l.getActiveNotifications(new String[] { key });
        if (found == null || found.length == 0) throw new IllegalStateException("notification gone");
        Notification n = found[0].getNotification();
        Notification.Action[] actions = n.actions == null ? new Notification.Action[0] : n.actions;

        if ("actions".equals(cmd)) {
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < actions.length; i++) {
                Notification.Action a = actions[i];
                if (a == null || a.actionIntent == null || a.title == null) continue;
                boolean reply = a.getRemoteInputs() != null && a.getRemoteInputs().length > 0;
                sb.append(i).append('\t').append(reply ? "reply" : "action").append('\t')
                  .append(a.title.toString().replace('\t', ' ').replace('\n', ' ')).append('\n');
            }
            return sb.toString();
        }

        int index = intent.getIntExtra("index", -1);
        if (index < 0 || index >= actions.length) throw new IllegalArgumentException("no such action");
        Notification.Action a = actions[index];
        Intent fill = new Intent();
        if ("reply".equals(cmd)) {
            RemoteInput[] inputs = a.getRemoteInputs();
            if (inputs == null || inputs.length == 0) throw new IllegalArgumentException("not a reply action");
            String text = new String(Base64.decode(intent.getStringExtra("text64"), Base64.DEFAULT), StandardCharsets.UTF_8);
            Bundle results = new Bundle();
            for (RemoteInput ri : inputs) results.putCharSequence(ri.getResultKey(), text);
            RemoteInput.addResultsToIntent(inputs, fill, results);
            RemoteInput.setResultsSource(fill, RemoteInput.SOURCE_FREE_FORM_INPUT);
        }
        a.actionIntent.send(ctx, 0, fill);
        return "ok";
    }

    private static String b64(String s) {
        return Base64.encodeToString(s.getBytes(StandardCharsets.UTF_8), Base64.NO_WRAP);
    }
}
