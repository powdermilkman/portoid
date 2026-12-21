package me.tinius.phonewindows.companion;

import android.content.ComponentName;
import android.content.Context;
import android.graphics.Bitmap;
import android.media.MediaMetadata;
import android.media.session.MediaController;
import android.media.session.MediaSessionManager;
import android.media.session.PlaybackState;
import android.os.Handler;
import android.os.Looper;
import android.util.Base64;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.util.List;

/**
 * Now playing, for the Mac: follows the phone's active media player and pushes
 * {"type":"media", app, title, artist, album, playing, position, duration, art} on the live
 * stream; play/pause/next/previous/seek come back through Command ("media" cmd).
 * Reading other apps' sessions is allowed because the companion is the notification listener.
 */
final class Media {
    private static MediaSessionManager msm;
    private static MediaController current;
    private static ComponentName listener;
    private static final Handler main = new Handler(Looper.getMainLooper());
    private static String lastArtKey = "";
    private static String lastArt = "";
    private static JSONObject last;

    private static final MediaController.Callback callback = new MediaController.Callback() {
        @Override public void onPlaybackStateChanged(PlaybackState s) { push(); }
        @Override public void onMetadataChanged(MediaMetadata m) { push(); }
        @Override public void onSessionDestroyed() { pick(); }
    };

    static void start(Context ctx) {
        main.post(() -> {
            if (msm != null) return;
            msm = ctx.getSystemService(MediaSessionManager.class);
            listener = new ComponentName(ctx, Listener.class);
            try {
                msm.addOnActiveSessionsChangedListener(list -> pick(), listener);
            } catch (SecurityException e) { msm = null; return; }
            pick();
        });
    }

    static void stop() {
        main.post(() -> {
            if (current != null) current.unregisterCallback(callback);
            current = null;
            msm = null;
        });
    }

    /** The session to show: the one playing, else the most recent one with something loaded. */
    private static void pick() {
        if (msm == null) return;
        MediaController best = null;
        try {
            List<MediaController> list = msm.getActiveSessions(listener);
            for (MediaController c : list) {
                if (c.getMetadata() == null) continue;
                PlaybackState s = c.getPlaybackState();
                if (s == null) continue;
                int st = s.getState();
                if (st == PlaybackState.STATE_PLAYING) { best = c; break; }
                // Paused or loading: something you can resume. (A stale session with nothing
                // loaded, state NONE or STOPPED, ignores play, so it isn't shown.)
                boolean resumable = st == PlaybackState.STATE_PAUSED || st == PlaybackState.STATE_BUFFERING
                        || st == PlaybackState.STATE_CONNECTING;
                if (resumable && best == null) best = c;
            }
        } catch (Exception ignored) { }
        if (current != null && best != null && current.getSessionToken().equals(best.getSessionToken())) { push(); return; }
        if (current != null) current.unregisterCallback(callback);
        current = best;
        if (current != null) current.registerCallback(callback, main);
        push();
    }

    private static void push() {
        try {
            JSONObject o = state();
            last = o;
            Listener.send(o);
        } catch (Exception ignored) { }
    }

    /** Sent again to a Mac that connects. */
    static void resend() { main.post(() -> { if (last != null) Listener.send(last); else pick(); }); }

    private static JSONObject state() throws Exception {
        JSONObject o = new JSONObject();
        o.put("type", "media");
        MediaController c = current;
        if (c == null || c.getMetadata() == null) { o.put("active", false); return o; }
        MediaMetadata m = c.getMetadata();
        PlaybackState s = c.getPlaybackState();
        o.put("active", true);
        o.put("app", c.getPackageName());
        o.put("title", str(m.getString(MediaMetadata.METADATA_KEY_TITLE)));
        String artist = m.getString(MediaMetadata.METADATA_KEY_ARTIST);
        if (artist == null) artist = m.getString(MediaMetadata.METADATA_KEY_ALBUM_ARTIST);
        o.put("artist", str(artist));
        o.put("album", str(m.getString(MediaMetadata.METADATA_KEY_ALBUM)));
        o.put("duration", m.getLong(MediaMetadata.METADATA_KEY_DURATION));
        o.put("playing", s != null && s.getState() == PlaybackState.STATE_PLAYING);
        if (s != null) {
            // Position now, worked out from the last update and the speed.
            long pos = s.getPosition();
            if (s.getState() == PlaybackState.STATE_PLAYING && pos >= 0)
                pos += (long) ((android.os.SystemClock.elapsedRealtime() - s.getLastPositionUpdateTime()) * s.getPlaybackSpeed());
            o.put("position", pos);
            o.put("canNext", (s.getActions() & PlaybackState.ACTION_SKIP_TO_NEXT) != 0);
            o.put("canPrevious", (s.getActions() & PlaybackState.ACTION_SKIP_TO_PREVIOUS) != 0);
            o.put("canSeek", (s.getActions() & PlaybackState.ACTION_SEEK_TO) != 0);
        }
        Bitmap art = m.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART);
        if (art == null) art = m.getBitmap(MediaMetadata.METADATA_KEY_ART);
        if (art == null) art = m.getBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON);
        String key = c.getPackageName() + "|" + o.optString("title") + "|" + o.optString("album");
        if (art != null && !key.equals(lastArtKey)) {
            Bitmap small = Bitmap.createScaledBitmap(art, 300, Math.max(1, art.getHeight() * 300 / Math.max(1, art.getWidth())), true);
            ByteArrayOutputStream b = new ByteArrayOutputStream();
            small.compress(Bitmap.CompressFormat.JPEG, 85, b);
            lastArt = Base64.encodeToString(b.toByteArray(), Base64.NO_WRAP);
            lastArtKey = key;
        } else if (art == null) { lastArt = ""; lastArtKey = key; }
        o.put("art", lastArt);
        return o;
    }

    /** play | pause | toggle | next | previous | seek (ms). */
    static String control(String op, long ms) {
        MediaController c = current;
        if (c == null) return "nothing playing";
        MediaController.TransportControls t = c.getTransportControls();
        PlaybackState s = c.getPlaybackState();
        boolean playing = s != null && s.getState() == PlaybackState.STATE_PLAYING;
        switch (op) {
            case "play": t.play(); break;
            case "pause": t.pause(); break;
            case "toggle": if (playing) t.pause(); else t.play(); break;
            case "next": t.skipToNext(); break;
            case "previous": t.skipToPrevious(); break;
            case "seek": t.seekTo(ms); break;
            default: return "unknown: " + op;
        }
        return "ok";
    }

    private static String str(String s) { return s == null ? "" : s; }
}
