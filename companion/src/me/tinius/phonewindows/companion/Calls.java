package me.tinius.phonewindows.companion;

import android.content.ContentResolver;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.net.Uri;
import android.provider.ContactsContract;
import android.util.Base64;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.util.HashMap;
import java.util.Map;
import android.telecom.Call;
import android.telecom.CallAudioState;
import android.telecom.InCallService;

import org.json.JSONObject;

/**
 * Call companion: Telecom binds this (no UI of its own) for every call once Portoid has run
 * `cmd telecom add-or-remove-call-companion-app me.tinius.phonewindows.companion 1`.
 * Each change is sent to the Mac on the notification stream as {"type":"call",...};
 * the Mac controls calls through Command (cmd=call, op=answer|decline|end|mute|unmute|speaker|earpiece|hold|unhold|dtmf).
 */
public final class Calls extends InCallService {
    static volatile Calls instance;

    @Override public void onCreate() { super.onCreate(); instance = this; Listener.startServer(); }
    @Override public void onDestroy() { if (instance == this) instance = null; super.onDestroy(); }

    private final Call.Callback cb = new Call.Callback() {
        @Override public void onStateChanged(Call c, int s) { report(c); }
        @Override public void onDetailsChanged(Call c, Call.Details d) { report(c); }
    };

    @Override public void onCallAdded(Call c) { c.registerCallback(cb); report(c); }
    @Override public void onCallRemoved(Call c) {
        c.unregisterCallback(cb);
        send(c, "ended");
    }
    @Override public void onCallAudioStateChanged(CallAudioState a) { for (Call c : getCalls()) report(c); }

    /** Every current call again, for a Mac that just connected. */
    static void resend() {
        Calls s = instance;
        if (s != null) for (Call c : s.getCalls()) s.report(c);
    }

    private void report(Call c) { send(c, stateName(c.getState())); }

    private void send(Call c, String state) {
        try {
            Call.Details d = c.getDetails();
            JSONObject o = new JSONObject();
            o.put("type", "call");
            o.put("id", Integer.toHexString(System.identityHashCode(c)));
            o.put("state", state);
            Uri h = d.getHandle();
            if (h != null) o.put("number", h.getSchemeSpecificPart());
            CharSequence name = d.getContactDisplayName();
            if (name == null || name.length() == 0) name = d.getCallerDisplayName();
            if (name != null && name.length() > 0) o.put("name", name.toString());
            o.put("incoming", d.getCallDirection() == Call.Details.DIRECTION_INCOMING);
            if (d.getConnectTimeMillis() > 0) o.put("since", d.getConnectTimeMillis());
            if (h != null) addContact(o, h.getSchemeSpecificPart());
            CallAudioState a = getCallAudioState();
            if (a != null) {
                o.put("muted", a.isMuted());
                o.put("route", routeName(a.getRoute()));
            }
            Listener.send(o);
        } catch (Exception ignored) { }
    }

    // Contact details per number for this call (photo, label, company), looked up once.
    private final Map<String, JSONObject> contactCache = new HashMap<>();

    private void addContact(JSONObject o, String number) {
        if (number == null || number.isEmpty()) return;
        JSONObject c = contactCache.get(number);
        if (c == null) {
            c = lookup(this, number);
            if (contactCache.size() > 20) contactCache.clear();
            contactCache.put(number, c);
        }
        try {
            for (java.util.Iterator<String> it = c.keys(); it.hasNext(); ) { String k = it.next(); if (!o.has(k)) o.put(k, c.get(k)); }
        } catch (Exception ignored) { }
    }

    /** Needs READ_CONTACTS (granted by Portoid over adb); without it, just the Telecom name. */
    static JSONObject lookup(android.content.Context ctx, String number) {
        JSONObject c = new JSONObject();
        ContentResolver cr = ctx.getContentResolver();
        try (Cursor k = cr.query(Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number)),
                new String[] { ContactsContract.PhoneLookup._ID, ContactsContract.PhoneLookup.DISPLAY_NAME,
                               ContactsContract.PhoneLookup.TYPE, ContactsContract.PhoneLookup.LABEL }, null, null, null)) {
            if (k == null || !k.moveToFirst()) return c;
            long id = k.getLong(0);
            c.put("name", k.getString(1));
            CharSequence label = ContactsContract.CommonDataKinds.Phone.getTypeLabel(ctx.getResources(), k.getInt(2), k.getString(3));
            if (label != null) c.put("label", label.toString().toLowerCase());
            try (Cursor org = cr.query(ContactsContract.Data.CONTENT_URI,
                    new String[] { ContactsContract.CommonDataKinds.Organization.COMPANY, ContactsContract.CommonDataKinds.Organization.TITLE },
                    ContactsContract.Data.CONTACT_ID + "=? AND " + ContactsContract.Data.MIMETYPE + "=?",
                    new String[] { String.valueOf(id), ContactsContract.CommonDataKinds.Organization.CONTENT_ITEM_TYPE }, null)) {
                if (org != null && org.moveToFirst()) {
                    String company = org.getString(0), title = org.getString(1);
                    String line = company == null || company.isEmpty() ? title
                            : (title == null || title.isEmpty() ? company : title + ", " + company);
                    if (line != null && !line.isEmpty()) c.put("company", line);
                }
            }
            Uri contact = android.content.ContentUris.withAppendedId(ContactsContract.Contacts.CONTENT_URI, id);
            try (InputStream in = ContactsContract.Contacts.openContactPhotoInputStream(cr, contact, true)) {
                if (in != null) {
                    Bitmap b = BitmapFactory.decodeStream(in);
                    if (b != null) {
                        int size = Math.min(256, Math.min(b.getWidth(), b.getHeight()));
                        Bitmap sq = Bitmap.createScaledBitmap(b, size, size * b.getHeight() / Math.max(1, b.getWidth()), true);
                        ByteArrayOutputStream out = new ByteArrayOutputStream();
                        sq.compress(Bitmap.CompressFormat.JPEG, 85, out);
                        c.put("photo", Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP));
                    }
                }
            }
        } catch (Exception ignored) { }
        return c;
    }

    static String stateName(int s) {
        switch (s) {
            case Call.STATE_RINGING: return "ringing";
            case Call.STATE_DIALING: case Call.STATE_CONNECTING: case Call.STATE_PULLING_CALL: return "dialing";
            case Call.STATE_ACTIVE: return "active";
            case Call.STATE_HOLDING: return "holding";
            case Call.STATE_DISCONNECTING: case Call.STATE_DISCONNECTED: return "ended";
            default: return "other";
        }
    }

    static String routeName(int r) {
        switch (r) {
            case CallAudioState.ROUTE_SPEAKER: return "speaker";
            case CallAudioState.ROUTE_BLUETOOTH: return "bluetooth";
            case CallAudioState.ROUTE_WIRED_HEADSET: return "wired";
            case CallAudioState.ROUTE_STREAMING: return "streaming";
            default: return "earpiece";
        }
    }

    /** Runs a Mac command on the newest relevant call. */
    static String control(String op, String digit) {
        Calls s = instance;
        if (s == null) throw new IllegalStateException("not bound for calls");
        Call target = null;
        for (Call c : s.getCalls()) {
            int st = c.getState();
            if (op.equals("answer") || op.equals("decline")) { if (st == Call.STATE_RINGING) target = c; }
            else if (st != Call.STATE_DISCONNECTED) target = c;
        }
        switch (op) {
            case "mute": s.setMuted(true); return "ok";
            case "unmute": s.setMuted(false); return "ok";
            case "speaker": s.setAudioRoute(CallAudioState.ROUTE_SPEAKER); return "ok";
            case "earpiece": s.setAudioRoute(CallAudioState.ROUTE_WIRED_OR_EARPIECE); return "ok";
        }
        if (target == null) throw new IllegalStateException("no call");
        switch (op) {
            case "answer": target.answer(0); break;   // VideoProfile.STATE_AUDIO_ONLY
            case "decline": target.reject(false, null); break;
            case "end": target.disconnect(); break;
            case "hold": target.hold(); break;
            case "unhold": target.unhold(); break;
            case "dtmf":
                if (digit == null || digit.length() != 1) throw new IllegalArgumentException("one digit");
                target.playDtmfTone(digit.charAt(0)); target.stopDtmfTone(); break;
            default: throw new IllegalArgumentException("unknown op " + op);
        }
        return "ok";
    }
}
