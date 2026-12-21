package com.genymobile.scrcpy.video;

import com.genymobile.scrcpy.util.Ln;

import android.os.IBinder;
import android.os.IInterface;

import java.lang.reflect.Method;
import java.util.List;

/**
 * PhoneWindows/Portoid: tells the Mac when the app has left its virtual display (Back from its
 * first screen, finished, crashed), so the window can close like a Mac app's.
 * Logs "Display empty" once; the Mac viewer watches the server's output for it.
 */
public final class EmptyDisplayWatcher {

    private final int displayId;
    private Thread thread;

    public EmptyDisplayWatcher(int displayId) {
        this.displayId = displayId;
    }

    public void start() {
        thread = new Thread(this::run, "empty-display-watcher");
        thread.setDaemon(true);
        thread.start();
    }

    private static final java.util.Set<String> STAY = new java.util.HashSet<>(java.util.Arrays.asList(
            "android", "com.android.intentresolver", "com.android.systemui",
            "com.android.permissioncontroller", "com.google.android.permissioncontroller",
            "com.android.packageinstaller", "com.google.android.packageinstaller",
            "me.tinius.phonewindows.companion"));   // Portoid's own drop screens, over the window's app

    private static String packageOf(Object taskInfo) {
        try {
            for (String field : new String[]{"baseActivity", "topActivity"}) {
                Object c = taskInfo.getClass().getField(field).get(taskInfo);
                if (c instanceof android.content.ComponentName) {
                    return ((android.content.ComponentName) c).getPackageName();
                }
            }
        } catch (ReflectiveOperationException e) {
            // unknown shape
        }
        return null;
    }

    public void stop() {
        if (thread != null) {
            thread.interrupt();
        }
    }

    private void run() {
        try {
            IBinder binder = (IBinder) Class.forName("android.os.ServiceManager").getDeclaredMethod("getService", String.class)
                    .invoke(null, "activity_task");
            IInterface atm = (IInterface) Class.forName("android.app.IActivityTaskManager$Stub").getMethod("asInterface", IBinder.class)
                    .invoke(null, binder);
            Method tasksOnDisplay = atm.getClass().getMethod("getAllRootTaskInfosOnDisplay", int.class);
            boolean seen = false;
            int emptyChecks = 0;
            String homePackage = null;
            java.util.Set<Integer> reported = new java.util.HashSet<>();
            while (!Thread.currentThread().isInterrupted()) {
                Thread.sleep(500);
                List<?> tasks = (List<?>) tasksOnDisplay.invoke(atm, displayId);
                if (tasks != null && !tasks.isEmpty()) {
                    seen = true;
                    emptyChecks = 0;
                    // Another app opened in its own task here (a link opening the browser, say):
                    // report it so the Mac can give it a window of its own. The first app seen is
                    // the window's; system dialogs and pickers stay where they are.
                    for (Object t : tasks) {
                        String pkg = packageOf(t);
                        if (pkg == null) {
                            continue;
                        }
                        if (homePackage == null) {
                            homePackage = pkg;
                            continue;
                        }
                        int id = t.getClass().getField("taskId").getInt(t);
                        if (pkg.equals(homePackage) || STAY.contains(pkg) || !reported.add(id)) {
                            continue;
                        }
                        Ln.i("Other app task: " + id + " " + pkg);
                    }
                } else if (seen && ++emptyChecks >= 2) {
                    Ln.i("Display empty");
                    return;
                }
            }
        } catch (InterruptedException e) {
            // stopped
        } catch (Throwable t) {
            Ln.w("Can't watch the display for the app leaving: " + t);
        }
    }
}
