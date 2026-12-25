package me.tinius.portoid.companion;

import android.content.Context;
import android.content.SharedPreferences;
import android.util.Base64;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

/**
 * The Bluetooth secrets, one per computer, each handed over adb by the computer that made it.
 * A computer registers under an id of its own ("hotspot-ble-add"), so its new key replaces only its
 * old one. The Mac app gives no id ("hotspot-ble"): its key is the one without a name.
 *
 * Over Bluetooth a computer says which key it means with that key's tag, 4 bytes made from the
 * secret: HMAC-SHA256(secret, "portoid key tag v1")[0..4]. Without a tag, the nameless key is meant.
 */
final class Keys {
    private static final String PREFS = "hotspot", NAMELESS = "secret", NAMED = "secret.";
    static final int TAG = 4;

    static final class Key {
        /** The computer's id; "" for the nameless key. */
        final String computer;
        final byte[] secret;
        Key(String computer, byte[] secret) { this.computer = computer; this.secret = secret; }

        byte[] hmac(byte[]... parts) {
            try {
                Mac m = Mac.getInstance("HmacSHA256");
                m.init(new SecretKeySpec(secret, "HmacSHA256"));
                for (byte[] p : parts) m.update(p);
                return m.doFinal();
            } catch (java.security.GeneralSecurityException e) {
                throw new IllegalStateException(e);
            }
        }

        byte[] hmac(String label, byte[]... parts) {
            byte[][] all = new byte[parts.length + 1][];
            all[0] = label.getBytes(StandardCharsets.UTF_8);
            System.arraycopy(parts, 0, all, 1, parts.length);
            return hmac(all);
        }

        byte[] tag() { return Arrays.copyOf(hmac("portoid key tag v1"), TAG); }
    }

    private static SharedPreferences prefs(Context ctx) { return ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE); }

    private static String slot(String computer) { return computer.isEmpty() ? NAMELESS : NAMED + computer; }

    static boolean validId(String computer) { return computer != null && computer.matches("[A-Za-z0-9-]{8,64}"); }

    static void put(Context ctx, String computer, byte[] secret) {
        prefs(ctx).edit().putString(slot(computer), Base64.encodeToString(secret, Base64.NO_WRAP)).commit();
    }

    static void remove(Context ctx, String computer) { prefs(ctx).edit().remove(slot(computer)).commit(); }

    static List<Key> all(Context ctx) {
        List<Key> keys = new ArrayList<>();
        for (java.util.Map.Entry<String, ?> e : prefs(ctx).getAll().entrySet()) {
            String k = e.getKey();
            if (!(e.getValue() instanceof String) || !(k.equals(NAMELESS) || k.startsWith(NAMED))) continue;
            keys.add(new Key(k.equals(NAMELESS) ? "" : k.substring(NAMED.length()),
                    Base64.decode((String) e.getValue(), Base64.DEFAULT)));
        }
        return keys;
    }

    /** The key with this tag, or the nameless one for null; null if there is none. */
    static Key find(Context ctx, byte[] tag) {
        for (Key k : all(ctx))
            if (tag == null ? k.computer.isEmpty() : Arrays.equals(tag, k.tag())) return k;
        return null;
    }

    private Keys() { }
}
