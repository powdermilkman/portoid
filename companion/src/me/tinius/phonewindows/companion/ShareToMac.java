package me.tinius.phonewindows.companion;

import android.app.Activity;
import android.content.ContentResolver;
import android.content.ContentValues;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Bundle;
import android.provider.MediaStore;
import android.provider.OpenableColumns;
import android.widget.Toast;

import org.json.JSONObject;

import java.io.InputStream;
import java.io.OutputStream;
import java.util.ArrayList;

/**
 * "Open on Mac" in Android's Share sheet. Links open in the Mac's browser, other text goes on
 * the Mac's clipboard, and files are put in Download/Portoid for the Mac to copy into its
 * Downloads folder (it removes the phone's copy afterwards). Invisible: it finishes at once.
 */
public final class ShareToMac extends Activity {
    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        String msg;
        try { msg = handle(getIntent()); } catch (Exception e) {
            msg = "Couldn't send: " + e.getMessage();
            android.util.Log.w("PortoidShare", "share failed", e);
        }
        Toast.makeText(this, msg, Toast.LENGTH_SHORT).show();
        finish();
    }

    private String handle(Intent in) throws Exception {
        if (!Listener.macConnected()) return "Your Mac isn't connected";
        ArrayList<Uri> files = new ArrayList<>();
        if (Intent.ACTION_SEND_MULTIPLE.equals(in.getAction())) {
            ArrayList<Uri> list = in.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri.class);
            if (list != null) files.addAll(list);
        } else {
            Uri u = in.getParcelableExtra(Intent.EXTRA_STREAM, Uri.class);
            if (u != null) files.add(u);
        }
        if (!files.isEmpty()) {
            int n = 0;
            for (Uri u : files) if (sendFile(u)) n++;
            return n == 1 ? "Sent to your Mac" : "Sent " + n + " files to your Mac";
        }
        CharSequence text = in.getCharSequenceExtra(Intent.EXTRA_TEXT);
        if (text == null) return "Nothing to send";
        String t = text.toString().trim();
        JSONObject o = new JSONObject();
        String url = firstUrl(t);
        if (url != null) { o.put("type", "link"); o.put("url", url); }
        else { o.put("type", "text"); o.put("text", t); }
        Listener.send(o);
        return url != null ? "Opening on your Mac" : "Copied to your Mac";
    }

    /** Copies the shared file into Download/Portoid and tells the Mac where it is. */
    private boolean sendFile(Uri src) throws Exception {
        ContentResolver cr = getContentResolver();
        String name = "shared";
        try (Cursor c = cr.query(src, new String[] { OpenableColumns.DISPLAY_NAME }, null, null, null)) {
            if (c != null && c.moveToFirst() && c.getString(0) != null) name = c.getString(0);
        }
        name = name.replaceAll("[/\\\\]", "_");
        String unique = System.currentTimeMillis() + "-" + name;
        ContentValues v = new ContentValues();
        v.put(MediaStore.Downloads.DISPLAY_NAME, unique);
        v.put(MediaStore.Downloads.RELATIVE_PATH, "Download/Portoid/");
        String type = cr.getType(src);
        if (type != null) v.put(MediaStore.Downloads.MIME_TYPE, type);
        Uri dst = cr.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, v);
        if (dst == null) return false;
        long size = 0;
        try (InputStream is = cr.openInputStream(src); OutputStream os = cr.openOutputStream(dst)) {
            byte[] buf = new byte[1 << 16];
            int r;
            while ((r = is.read(buf)) > 0) { os.write(buf, 0, r); size += r; }
        }
        JSONObject o = new JSONObject();
        o.put("type", "file");
        o.put("path", "/storage/emulated/0/Download/Portoid/" + unique);
        o.put("name", name);
        o.put("size", size);
        Listener.send(o);
        return true;
    }

    private static String firstUrl(String t) {
        java.util.regex.Matcher m = android.util.Patterns.WEB_URL.matcher(t);
        while (m.find()) {
            String u = m.group();
            if (u.startsWith("http://") || u.startsWith("https://")) return u;
        }
        return null;
    }
}
