package me.tinius.phonewindows.companion;

import android.accessibilityservice.AccessibilityService;
import android.os.Bundle;
import android.util.SparseArray;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;

import java.util.List;

/**
 * Types text that Android's key injection can't (emoji, most non-Latin letters) into the
 * focused text field of a given display: the Mac sends it here through the Command receiver.
 * Inserts at the cursor (replacing any selection) with ACTION_SET_TEXT. Also presses "Use PIN"
 * on Android's fingerprint prompt when the Mac answers one with Touch ID.
 */
public class Typing extends AccessibilityService {
    static volatile Typing instance;

    @Override protected void onServiceConnected() { instance = this; }
    @Override public void onDestroy() { if (instance == this) instance = null; super.onDestroy(); }

    // Nothing to watch: the Mac finds fingerprint prompts in the phone's log, and asks for
    // "Use PIN" (usePin) only when it wants it.
    @Override public void onAccessibilityEvent(AccessibilityEvent e) { }

    // ---- Fingerprint prompts ----

    /** SystemUI's biometric prompt window on the phone's screen, if one is up. */
    private AccessibilityWindowInfo findPrompt() {
        List<AccessibilityWindowInfo> windows = getWindowsOnAllDisplays().get(0);
        if (windows == null) return null;
        for (AccessibilityWindowInfo w : windows) {
            // Only the system's own prompt: any app can title a window "BiometricPrompt".
            AccessibilityNodeInfo root = w.getRoot();
            if (!isSystemUi(root)) continue;
            CharSequence title = w.getTitle();
            String t = title == null ? "" : title.toString().toLowerCase();
            if (t.contains("biometric") || t.startsWith("unlock to use") || t.startsWith("verify it")) return w;
            if (credentialButton(root) != null) return w;
            if (!root.findAccessibilityNodeInfosByViewId("com.android.systemui:id/biometric_icon").isEmpty()) return w;
        }
        return null;
    }

    private static boolean isSystemUi(AccessibilityNodeInfo n) {
        return n != null && n.getPackageName() != null && "com.android.systemui".contentEquals(n.getPackageName());
    }

    /** Whether typing now would go into the system's own PIN entry (the lock screen's, or a
     *  fingerprint prompt's "Use PIN" screen): the focused window belongs to SystemUI.
     *  The Mac checks this in the same shell script that types the PIN. */
    static String pinReady() {
        Typing s = instance;
        if (s == null) return "off";
        List<AccessibilityWindowInfo> windows = s.getWindowsOnAllDisplays().get(0);
        if (windows != null) for (AccessibilityWindowInfo w : windows) {
            if (w.isFocused()) return isSystemUi(w.getRoot()) ? "ok" : "other";
        }
        return isSystemUi(s.getRootInActiveWindow()) ? "ok" : "other";
    }

    private static AccessibilityNodeInfo credentialButton(AccessibilityNodeInfo root) {
        if (root == null) return null;
        for (AccessibilityNodeInfo n : root.findAccessibilityNodeInfosByViewId("com.android.systemui:id/button_use_credential"))
            if (n.isVisibleToUser() || n.isEnabled()) return n;
        // Walk the tree ourselves: the prompt is built with Compose, whose buttons keep their
        // label on a child, where findAccessibilityNodeInfosByText doesn't look.
        return findCredential(root, 0);
    }

    private static AccessibilityNodeInfo findCredential(AccessibilityNodeInfo n, int depth) {
        if (n == null || depth > 30) return null;
        if (n.isClickable() && isCredentialLabel(label(n, 0))) return n;
        for (int i = 0; i < n.getChildCount(); i++) {
            AccessibilityNodeInfo hit = findCredential(n.getChild(i), depth + 1);
            if (hit != null) return hit;
        }
        return null;
    }

    /** A node's own text, or the first text among its children. */
    private static String label(AccessibilityNodeInfo n, int depth) {
        if (n == null || depth > 3) return null;
        CharSequence l = n.getText() != null ? n.getText() : n.getContentDescription();
        if (l != null) return l.toString();
        for (int i = 0; i < n.getChildCount(); i++) {
            String c = label(n.getChild(i), depth + 1);
            if (c != null) return c;
        }
        return null;
    }

    /** "Use PIN", "Use password", "Use pattern": a short button label, not a sentence. */
    private static boolean isCredentialLabel(String l) {
        if (l == null || l.length() > 24) return false;
        String s = l.toLowerCase();
        return s.contains("pin") || s.contains("password") || s.contains("pattern");
    }

    /** Taps the prompt's "Use PIN" so the Mac can type the PIN: "ok", "no-prompt",
     *  "no-pin-option", "refused", "off". */
    static String usePin() {
        Typing s = instance;
        if (s == null) return "off";
        AccessibilityWindowInfo w = s.findPrompt();
        if (w == null) return "no-prompt";
        AccessibilityNodeInfo b = credentialButton(w.getRoot());
        if (b != null) return b.performAction(AccessibilityNodeInfo.ACTION_CLICK) ? "ok" : "refused";
        return "no-pin-option";   // e.g. a fingerprint-only prompt
    }

    /** Diagnostics: the prompt's control ids (no text). */
    static String promptIds() {
        Typing s = instance;
        if (s == null) return "off";
        List<AccessibilityWindowInfo> windows = s.getWindowsOnAllDisplays().get(0);
        StringBuilder out = new StringBuilder();
        if (windows != null) for (AccessibilityWindowInfo w : windows) {
            android.graphics.Rect r = new android.graphics.Rect();
            w.getBoundsInScreen(r);
            AccessibilityNodeInfo root = w.getRoot();
            out.append("window title=").append(w.getTitle()).append(" type=").append(w.getType())
               .append(" bounds=").append(r.toShortString()).append(" root=").append(root == null ? "null" : root.getChildCount() + " children").append("\n");
            if (root != null) collectIds(root, out, 0);
        }
        return out.toString();
    }

    private static void collectIds(AccessibilityNodeInfo n, StringBuilder out, int depth) {
        if (depth > 25 || out.length() > 6000) return;
        if (n.getViewIdResourceName() != null || n.isClickable()) {
            out.append("  ").append(n.getViewIdResourceName() == null ? "-" : n.getViewIdResourceName())
               .append(n.isClickable() ? " (clickable)" : "");
            // Labels only for SystemUI (the prompt's own buttons), never an app's content.
            if ("com.android.systemui".contentEquals(n.getPackageName() == null ? "" : n.getPackageName())) {
                CharSequence l = n.getText() != null ? n.getText() : n.getContentDescription();
                if (l == null && n.getChildCount() > 0 && n.getChild(0) != null) l = n.getChild(0).getText();
                if (l != null) out.append(" \"").append(l).append("\"");
            }
            out.append("\n");
        }
        for (int i = 0; i < n.getChildCount(); i++) {
            AccessibilityNodeInfo c = n.getChild(i);
            if (c != null) collectIds(c, out, depth + 1);
        }
    }

    @Override public void onInterrupt() { }

    /** "ok", or why it couldn't. */
    static String type(String text, int display) {
        Typing s = instance;
        if (s == null) return "off";
        AccessibilityNodeInfo field = s.focusedField(display);
        if (field == null) return "no-field";
        CharSequence cur = field.isShowingHintText() ? "" : field.getText();
        String old = cur == null ? "" : cur.toString();
        int a = field.getTextSelectionStart(), b = field.getTextSelectionEnd();
        if (a < 0 || b < 0 || a > old.length() || b > old.length()) { a = old.length(); b = a; }
        if (a > b) { int t = a; a = b; b = t; }
        String now = old.substring(0, a) + text + old.substring(b);
        Bundle args = new Bundle();
        args.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, now);
        if (!field.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)) return "refused";
        int at = a + text.length();
        Bundle sel = new Bundle();
        sel.putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, at);
        sel.putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, at);
        field.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, sel);
        return "ok";
    }

    /** Paste the clipboard into the focused field on `display` (as long-press › Paste). */
    static String paste(int display) {
        Typing t = instance;
        if (t == null) return "off";
        AccessibilityNodeInfo field = t.focusedField(display);
        if (field == null) return "no-field";
        return field.performAction(AccessibilityNodeInfo.ACTION_PASTE) ? "pasted" : "refused";
    }

    private AccessibilityNodeInfo focusedField(int display) {
        SparseArray<List<AccessibilityWindowInfo>> all = getWindowsOnAllDisplays();
        List<AccessibilityWindowInfo> windows = all.get(display);
        if (windows == null) return null;
        // The focused window first, then any other window on that display.
        for (int pass = 0; pass < 2; pass++) {
            for (AccessibilityWindowInfo w : windows) {
                if ((pass == 0) != w.isFocused()) continue;
                AccessibilityNodeInfo root = w.getRoot();
                if (root == null) continue;
                AccessibilityNodeInfo f = root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT);
                if (f != null && f.isEditable()) return f;
            }
        }
        return null;
    }
}
