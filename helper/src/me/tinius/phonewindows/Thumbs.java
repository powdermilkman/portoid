package me.tinius.phonewindows;

import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Matrix;
import android.media.ExifInterface;
import android.media.ThumbnailUtils;
import android.util.Size;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStreamReader;

/**
 * Small JPEG previews of phone files, made on the phone so only a few KB cross Wi-Fi:
 *   CLASSPATH=... app_process / me.tinius.phonewindows.Thumbs <outDir> <size>
 * Reads "name|path" lines on stdin; writes <outDir>/<name>.jpg; prints "ok <name>" or "fail <name>".
 */
public final class Thumbs {
    public static void main(String[] args) throws Exception {
        File out = new File(args[0]);
        out.mkdirs();
        int size = Integer.parseInt(args[1]);
        BufferedReader in = new BufferedReader(new InputStreamReader(System.in));
        String line;
        while ((line = in.readLine()) != null) {
            int bar = line.indexOf('|');
            if (bar < 0) continue;
            String name = line.substring(0, bar), path = line.substring(bar + 1);
            try {
                Bitmap b = thumbnail(new File(path), size);
                if (b == null) throw new Exception("unsupported");
                try (FileOutputStream fos = new FileOutputStream(new File(out, name + ".jpg"))) {
                    b.compress(Bitmap.CompressFormat.JPEG, 80, fos);
                }
                System.out.println("ok " + name);
            } catch (Throwable t) {
                System.out.println("fail " + name + " " + t);
            }
            System.out.flush();
        }
    }

    private static Bitmap thumbnail(File f, int size) throws Exception {
        String n = f.getName().toLowerCase();
        if (n.endsWith(".mp4") || n.endsWith(".mov") || n.endsWith(".mkv") || n.endsWith(".webm") || n.endsWith(".3gp")) {
            return ThumbnailUtils.createVideoThumbnail(f, new Size(size, size), null);
        }
        BitmapFactory.Options o = new BitmapFactory.Options();
        o.inJustDecodeBounds = true;
        BitmapFactory.decodeFile(f.getPath(), o);
        if (o.outWidth <= 0) return null;
        int sample = 1;
        while (Math.max(o.outWidth, o.outHeight) / (sample * 2) >= size) sample *= 2;
        o = new BitmapFactory.Options();
        o.inSampleSize = sample;
        Bitmap b = BitmapFactory.decodeFile(f.getPath(), o);
        if (b == null) return null;
        float k = (float) size / Math.max(b.getWidth(), b.getHeight());
        Matrix m = new Matrix();
        if (k < 1) m.postScale(k, k);
        int rot = 0;
        try {
            switch (new ExifInterface(f.getPath()).getAttributeInt(ExifInterface.TAG_ORIENTATION, 1)) {
                case ExifInterface.ORIENTATION_ROTATE_90: rot = 90; break;
                case ExifInterface.ORIENTATION_ROTATE_180: rot = 180; break;
                case ExifInterface.ORIENTATION_ROTATE_270: rot = 270; break;
            }
        } catch (Throwable ignored) {}
        if (rot != 0) m.postRotate(rot);
        return Bitmap.createBitmap(b, 0, 0, b.getWidth(), b.getHeight(), m, true);
    }
}
