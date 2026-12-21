package me.tinius.phonewindows.companion;

import android.app.ActivityOptions;
import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Context;
import android.content.Intent;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.Binder;
import android.os.ParcelFileDescriptor;
import android.os.Process;
import android.provider.OpenableColumns;
import android.webkit.MimeTypeMap;

import java.io.File;
import java.io.FileNotFoundException;

/**
 * Files dropped on a phone window on the Mac, handed to that window's app.
 *
 * The Mac writes the file here over adb (`content write --uri content://<authority>/<name>`,
 * which only the shell may do), then asks Portoid's app to share it with the window's app on the
 * window's display. The shell can't share a file itself, so the link comes from this provider,
 * which lets an app read a file only while Android has granted it that link.
 */
public final class Drops extends ContentProvider {
    static final String AUTHORITY = "me.tinius.phonewindows.companion.drops";
    private static final int SHELL_UID = 2000;

    static File dir(Context ctx) {
        File d = new File(ctx.getCacheDir(), "drops");
        d.mkdirs();
        return d;
    }

    private static String safeName(Uri uri) {
        String n = uri.getLastPathSegment();
        if (n == null || n.isEmpty() || n.startsWith(".") || n.contains("/")) return null;
        return n;
    }

    /** Reading needs the exact name, which carries 128 random bits and lives a few hours:
     *  as good as a grant, and apps that take drops read them in ways a drag's grant doesn't
     *  always cover (Messages copies the file after the drop, without it). */
    private boolean callerMayRead(Uri uri) {
        int uid = Binder.getCallingUid();
        if (uid == SHELL_UID || uid == Process.myUid()) return true;
        if (getContext().checkCallingUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                == android.content.pm.PackageManager.PERMISSION_GRANTED) return true;
        String n = safeName(uri);
        return n != null && n.matches("[0-9a-f]{32}-.+");
    }

    @Override public boolean onCreate() { prune(getContext()); return true; }

    /** Drops are only needed until the app has read them: gone after 6 hours. Run on each
     *  new drop too, since this app's process lives for days. */
    static void prune(Context ctx) {
        long cutoff = System.currentTimeMillis() - 6L * 3600_000;
        File[] old = dir(ctx).listFiles();
        if (old != null) for (File f : old) if (f.lastModified() < cutoff) f.delete();
    }

    @Override
    public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        String name = safeName(uri);
        if (name == null) throw new FileNotFoundException();
        File f = new File(dir(getContext()), name);
        if (mode.contains("w")) {
            if (Binder.getCallingUid() != SHELL_UID) throw new SecurityException("only the Mac writes here");
            prune(getContext());
            return ParcelFileDescriptor.open(f, ParcelFileDescriptor.MODE_WRITE_ONLY
                    | ParcelFileDescriptor.MODE_CREATE | ParcelFileDescriptor.MODE_TRUNCATE);
        }
        if (!callerMayRead(uri)) throw new SecurityException("no access");
        return ParcelFileDescriptor.open(f, ParcelFileDescriptor.MODE_READ_ONLY);
    }

    @Override
    public Cursor query(Uri uri, String[] projection, String sel, String[] args, String sort) {
        String name = safeName(uri);
        if (name == null || !callerMayRead(uri)) return null;
        File f = new File(dir(getContext()), name);
        String[] cols = projection != null ? projection : new String[] { OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE };
        MatrixCursor c = new MatrixCursor(cols);
        Object[] row = new Object[cols.length];
        for (int i = 0; i < cols.length; i++) {
            if (OpenableColumns.DISPLAY_NAME.equals(cols[i])) row[i] = displayName(name);
            else if (OpenableColumns.SIZE.equals(cols[i])) row[i] = f.length();
        }
        c.addRow(row);
        return c;
    }

    /** Stored as "<random>-<name>"; apps see the original name. */
    static String displayName(String stored) {
        int i = stored.indexOf('-');
        return i > 0 ? stored.substring(i + 1) : stored;
    }

    @Override public String getType(Uri uri) {
        String name = safeName(uri);
        return name == null ? null : mimeFor(name);
    }

    static String mimeFor(String name) {
        int dot = name.lastIndexOf('.');
        String ext = dot < 0 ? "" : name.substring(dot + 1).toLowerCase();
        String t = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext);
        return t != null ? t : "application/octet-stream";
    }

    @Override public Uri insert(Uri uri, ContentValues v) { return null; }
    @Override public int delete(Uri uri, String s, String[] a) { return 0; }
    @Override public int update(Uri uri, ContentValues v, String s, String[] a) { return 0; }

    /** From the Mac: share these stored files with `pkg`, opening on `display`. */
    static String share(Context ctx, String pkg, int display, String[] names) {
        java.util.ArrayList<Uri> uris = new java.util.ArrayList<>();
        String type = null;
        for (String n : names) {
            if (n.isEmpty() || n.contains("/") || !new File(dir(ctx), n).exists()) return "missing " + n;
            uris.add(Uri.parse("content://" + AUTHORITY + "/" + n));
            String t = mimeFor(n);
            type = type == null ? t : type.equals(t) ? t
                    : type.split("/")[0].equals(t.split("/")[0]) ? type.split("/")[0] + "/*" : "*/*";
        }
        if (uris.isEmpty()) return "nothing to share";
        Intent i = new Intent(uris.size() == 1 ? Intent.ACTION_SEND : Intent.ACTION_SEND_MULTIPLE);
        i.setType(type);
        if (uris.size() == 1) i.putExtra(Intent.EXTRA_STREAM, uris.get(0));
        else i.putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris);
        i.setClipData(clip(ctx, uris));
        i.setPackage(pkg);
        i.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
        if (i.resolveActivity(ctx.getPackageManager()) == null) return "no-share-target";
        ActivityOptions o = ActivityOptions.makeBasic();
        if (display > 0) o.setLaunchDisplayId(display);
        o.setPendingIntentBackgroundActivityStartMode(ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED);
        ctx.startActivity(i, o.toBundle());
        return "shared";
    }

    /** From the Mac: put these stored files on the clipboard; the window then presses paste,
     *  so they land in the field that has focus (an open conversation, an email). */
    static String copy(Context ctx, String[] names) {
        java.util.ArrayList<Uri> uris = new java.util.ArrayList<>();
        for (String n : names) {
            if (n.isEmpty() || n.contains("/") || !new File(dir(ctx), n).exists()) return "missing " + n;
            uris.add(Uri.parse("content://" + AUTHORITY + "/" + n));
        }
        if (uris.isEmpty()) return "nothing to copy";
        android.content.ClipboardManager cm = ctx.getSystemService(android.content.ClipboardManager.class);
        android.content.ClipData c = clip(ctx, uris);
        cm.setPrimaryClip(c);
        return "copied";
    }

    private static android.content.ClipData clip(Context ctx, java.util.List<Uri> uris) {
        android.content.ClipData c = android.content.ClipData.newUri(ctx.getContentResolver(), "files", uris.get(0));
        for (int k = 1; k < uris.size(); k++) c.addItem(new android.content.ClipData.Item(uris.get(k)));
        return c;
    }
}
