package me.tinius.phonewindows.companion;

import android.app.Activity;
import android.content.ClipData;
import android.graphics.Canvas;
import android.graphics.Point;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.DragEvent;
import android.view.MotionEvent;
import android.view.View;
import android.view.WindowManager;

import java.io.File;

/**
 * Files dropped on a window on the Mac, dropped into the app the same way on the phone: with
 * Android's own drag and drop, so they land where they were dropped (an open conversation, an
 * email). Started by the Mac over the app (am start -W --display N), invisible. The Mac then
 * presses at the drop point; this screen starts a drag carrying the files and closes, and the
 * Mac's finger lifts over the app, which gets an ordinary drop.
 */
public final class DropDrag extends Activity {
    /** For the Mac to ask: "dropped"/"refused" (the app's answer), "started" if the drag ended
     *  after this screen was gone, or why it didn't start. */
    static volatile String lastResult = "none";

    private final Handler handler = new Handler(Looper.getMainLooper());
    private boolean started;

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        lastResult = "pending";
        String names = getIntent().getStringExtra("names");
        View v = new View(this);
        setContentView(v);
        v.setOnTouchListener((view, e) -> {
            if (e.getActionMasked() != MotionEvent.ACTION_DOWN || started || names == null) return true;
            started = true;
            ClipData clip = null;
            for (String n : names.split("\n")) {
                if (n.isEmpty() || n.contains("/") || !new File(Drops.dir(this), n).exists()) continue;
                Uri u = Uri.parse("content://" + Drops.AUTHORITY + "/" + n);
                if (clip == null) clip = ClipData.newUri(getContentResolver(), Drops.displayName(n), u);
                else clip.addItem(new ClipData.Item(u));
            }
            if (clip == null) { lastResult = "missing"; finish(); return true; }
            boolean ok = view.startDragAndDrop(clip, new TinyShadow(view), null,
                    View.DRAG_FLAG_GLOBAL | View.DRAG_FLAG_GLOBAL_URI_READ);
            if (!ok) { lastResult = "no-drag"; finish(); return true; }
            // Out of the way, entirely: even an untouchable window here keeps the drop from
            // reaching the app underneath. The drag goes on; the closing window usually still
            // hears how it ended (DRAG_ENDED).
            getWindow().addFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE);
            lastResult = "started";
            finish();
            overridePendingTransition(0, 0);
            return true;
        });
        v.setOnDragListener((view, e) -> {
            if (e.getAction() == DragEvent.ACTION_DRAG_ENDED) {
                lastResult = e.getResult() ? "dropped" : "refused";
                finish();
                overridePendingTransition(0, 0);
            }
            return e.getAction() == DragEvent.ACTION_DRAG_STARTED;
        });
        android.util.Log.i("PortoidDrop", "drag screen up on display " + (getDisplay() != null ? getDisplay().getDisplayId() : -1));
        // Never linger.
        handler.postDelayed(() -> {
            if (!isFinishing()) {
                if ("pending".equals(lastResult)) lastResult = started ? "refused" : "no-touch";
                finish();
            }
        }, 8000);
    }

    private static final class TinyShadow extends View.DragShadowBuilder {
        TinyShadow(View v) { super(v); }
        @Override public void onProvideShadowMetrics(Point size, Point touch) { size.set(1, 1); touch.set(0, 0); }
        @Override public void onDrawShadow(Canvas c) { }
    }
}
