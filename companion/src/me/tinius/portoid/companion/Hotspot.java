package me.tinius.portoid.companion;



import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.bluetooth.BluetoothGattCharacteristic;
import android.bluetooth.BluetoothGattServer;
import android.bluetooth.BluetoothGattServerCallback;
import android.bluetooth.BluetoothGattService;
import android.bluetooth.BluetoothManager;
import android.bluetooth.le.AdvertiseCallback;
import android.bluetooth.le.AdvertiseData;
import android.bluetooth.le.AdvertiseSettings;
import android.bluetooth.le.BluetoothLeAdvertiser;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.ServiceInfo;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothProfile;
import android.content.BroadcastReceiver;
import android.content.IntentFilter;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.provider.Settings;
import android.os.IBinder;
import android.os.Handler;
import android.os.Looper;
import android.database.ContentObserver;
import android.os.ParcelUuid;
import android.util.Base64;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Arrays;
import java.util.UUID;

import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

/**
 * "Turn on the hotspot" from the Mac over Bluetooth LE, for when the Mac has no network (so no
 * adb). A GATT service with three characteristics:
 *   nonce   (read)  16 random bytes, new after every command
 *   command (write) 1 byte ('1' on, '0' off) + HMAC-SHA256(secret, nonce + that byte), or
 *                   'W' + iv (12 random bytes from the Mac) + AES-256-GCM(key, iv, aad = 'W' + nonce) of
 *                   "name \0 security \0 password": save a Wi-Fi network shared from the Mac.
 *                   key = HMAC-SHA256(secret, "portoid wifi v1"); the tag authenticates it.
 *   result  (read)  UTF-8 text of the last command's outcome ("pending", "ok ...", "error ...")
 * The secret is handed over adb when the Mac sets this up. Switching tethering needs the shell's
 * permission, so commands go to Portoid's helper on the phone (started over adb; it lives until
 * the phone restarts) through its local socket.
 */
public final class Hotspot extends Service {
    static final UUID SERVICE = UUID.fromString("7b3e0001-5f2a-4c6d-9b1e-706f72746f69");
    static final UUID NONCE = UUID.fromString("7b3e0002-5f2a-4c6d-9b1e-706f72746f69");
    static final UUID COMMAND = UUID.fromString("7b3e0003-5f2a-4c6d-9b1e-706f72746f69");
    static final UUID RESULT = UUID.fromString("7b3e0004-5f2a-4c6d-9b1e-706f72746f69");
    /** Walk-away lock: the Mac writes a 16-byte challenge, then reads
     *  HMAC-SHA256(secret, "portoid presence v1" + challenge)[0..16]: proof it's this phone. */
    static final UUID PRESENCE = UUID.fromString("7b3e0005-5f2a-4c6d-9b1e-706f72746f69");
    /** The Bluetooth link's L2CAP PSM, 2 bytes big-endian (see BleLink). */
    static final UUID PSM = UUID.fromString("7b3e0006-5f2a-4c6d-9b1e-706f72746f69");
    private final java.util.Map<String, byte[]> challenges = new java.util.concurrent.ConcurrentHashMap<>();
    private static final String PREFS = "hotspot";
    private static final String CHANNEL = "hotspot-ble";

    private BluetoothGattServer gatt;
    private BluetoothLeAdvertiser advertiser;
    private final SecureRandom random = new SecureRandom();
    private byte[] nonce = new byte[16];
    private long nonceAt;
    private static final long NONCE_LIFETIME_MS = 30_000;
    private BroadcastReceiver btState;
    private ConnectivityManager.NetworkCallback wifiCallback;
    private ContentObserver adbObserver;
    private volatile boolean wifiUp;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final java.util.ArrayDeque<Long> reEnables = new java.util.ArrayDeque<>();
    private volatile String result = "idle";
    private final AdvertiseCallback advertiseCallback = new AdvertiseCallback() { };

    // MARK: Setup (from the Mac, over adb)

    static String enable(Context ctx, String secret64) {
        byte[] secret = Base64.decode(secret64 == null ? "" : secret64, Base64.DEFAULT);
        if (secret.length < 16) return "secret too short";
        ctx.getSharedPreferences(PREFS, MODE_PRIVATE).edit()
                .putString("secret", Base64.encodeToString(secret, Base64.NO_WRAP)).commit();
        ctx.startForegroundService(new Intent(ctx, Hotspot.class));
        return "enabled";
    }

    static String disable(Context ctx) {
        ctx.getSharedPreferences(PREFS, MODE_PRIVATE).edit().remove("secret").apply();
        ctx.stopService(new Intent(ctx, Hotspot.class));
        return "disabled";
    }

    static boolean enabled(Context ctx) {
        return ctx.getSharedPreferences(PREFS, MODE_PRIVATE).contains("secret");
    }

    // MARK: Service

    @Override public IBinder onBind(Intent i) { return null; }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        NotificationManager nm = getSystemService(NotificationManager.class);
        NotificationChannel ch = new NotificationChannel(CHANNEL, "Connected to your Mac", NotificationManager.IMPORTANCE_MIN);
        ch.setSound(null, null);
        ch.enableVibration(false);
        ch.setShowBadge(false);
        nm.createNotificationChannel(ch);
        Notification n = new Notification.Builder(this, CHANNEL)
                .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
                .setContentTitle("Portoid is connected to your Mac")
                .setContentText("Running in the background")
                .setOngoing(true)
                .build();
        try {
            startForeground(0x4854, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
        } catch (Exception e) {
            stopSelf();
            return START_NOT_STICKY;
        }
        if (!enabled(this)) { stopSelf(); return START_NOT_STICKY; }
        if (btState == null) {
            btState = new BroadcastReceiver() {
                @Override public void onReceive(Context c, Intent i) {
                    int st = i.getIntExtra(BluetoothAdapter.EXTRA_STATE, -1);
                    if (st == BluetoothAdapter.STATE_ON) { stopGatt(); startGatt(); }
                    else if (st == BluetoothAdapter.STATE_TURNING_OFF || st == BluetoothAdapter.STATE_OFF) stopGatt();
                }
            };
            registerReceiver(btState, new IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED));
        }
        if (wifiCallback == null) watchWifi();
        if (gatt == null) startGatt();
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        stopGatt();
        try { if (btState != null) unregisterReceiver(btState); } catch (Exception ignored) { }
        try { if (wifiCallback != null) getSystemService(ConnectivityManager.class).unregisterNetworkCallback(wifiCallback); } catch (Exception ignored) { }
        try { if (adbObserver != null) getContentResolver().unregisterContentObserver(adbObserver); } catch (Exception ignored) { }
        super.onDestroy();
    }

    private byte[] presenceProof(byte[] challenge) {
        if (challenge == null) return new byte[0];
        try {
            String s = getSharedPreferences(PREFS, MODE_PRIVATE).getString("secret", null);
            if (s == null) return new byte[0];
            javax.crypto.Mac mac = javax.crypto.Mac.getInstance("HmacSHA256");
            mac.init(new javax.crypto.spec.SecretKeySpec(Base64.decode(s, Base64.DEFAULT), "HmacSHA256"));
            mac.update("portoid presence v1".getBytes(StandardCharsets.UTF_8));
            mac.update(challenge);
            return Arrays.copyOf(mac.doFinal(), 16);
        } catch (Exception e) {
            return new byte[0];
        }
    }

    private void stopGatt() {
        try { if (advertiser != null) advertiser.stopAdvertising(advertiseCallback); } catch (Exception ignored) { }
        try { if (gatt != null) gatt.close(); } catch (Exception ignored) { }
        advertiser = null;
        gatt = null;
        BleLink.stop();
    }

    /**
     * Wireless debugging back on whenever Wi-Fi connects (Android turns it off without Wi-Fi), and
     * whenever Android switches it off while Wi-Fi stays connected (it does on a move to another
     * access point of the same network). At most 3 times in 10 minutes, so a "Don't allow" on the
     * phone's own prompt is respected rather than asked again and again.
     */
    private void watchWifi() {
        ConnectivityManager cm = getSystemService(ConnectivityManager.class);
        wifiCallback = new ConnectivityManager.NetworkCallback() {
            @Override public void onAvailable(Network n) { wifiUp = true; reEnable(); }
            @Override public void onLost(Network n) { wifiUp = false; }
        };
        try {
            cm.registerNetworkCallback(new NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(), wifiCallback);
        } catch (Exception e) { wifiCallback = null; }
        adbObserver = new ContentObserver(main) {
            @Override public void onChange(boolean self) {
                if (!wifiUp) return;
                if (Settings.Global.getInt(getContentResolver(), "adb_wifi_enabled", 1) != 0) return;
                main.postDelayed(Hotspot.this::reEnable, 3000);
            }
        };
        try {
            getContentResolver().registerContentObserver(Settings.Global.getUriFor("adb_wifi_enabled"), false, adbObserver);
        } catch (Exception e) { adbObserver = null; }
    }

    private void reEnable() {
        long now = System.currentTimeMillis();
        while (!reEnables.isEmpty() && now - reEnables.peekFirst() > 10 * 60_000) reEnables.pollFirst();
        if (reEnables.size() >= 3) return;
        if (Settings.Global.getInt(getContentResolver(), "adb_wifi_enabled", 0) == 1) return;
        reEnables.addLast(now);
        Boot.enableWirelessDebugging(this);
    }

    private void newNonce() {
        random.nextBytes(nonce);
        nonceAt = System.currentTimeMillis();
    }

    private void startGatt() {
        BluetoothManager bm = getSystemService(BluetoothManager.class);
        if (bm == null || bm.getAdapter() == null || !bm.getAdapter().isEnabled()) return;
        newNonce();
        try {
            gatt = bm.openGattServer(this, callback);
            if (gatt == null) return;
            BluetoothGattService s = new BluetoothGattService(SERVICE, BluetoothGattService.SERVICE_TYPE_PRIMARY);
            s.addCharacteristic(new BluetoothGattCharacteristic(NONCE,
                    BluetoothGattCharacteristic.PROPERTY_READ, BluetoothGattCharacteristic.PERMISSION_READ));
            s.addCharacteristic(new BluetoothGattCharacteristic(COMMAND,
                    BluetoothGattCharacteristic.PROPERTY_WRITE, BluetoothGattCharacteristic.PERMISSION_WRITE));
            s.addCharacteristic(new BluetoothGattCharacteristic(RESULT,
                    BluetoothGattCharacteristic.PROPERTY_READ, BluetoothGattCharacteristic.PERMISSION_READ));
            s.addCharacteristic(new BluetoothGattCharacteristic(PRESENCE,
                    BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_WRITE,
                    BluetoothGattCharacteristic.PERMISSION_READ | BluetoothGattCharacteristic.PERMISSION_WRITE));
            s.addCharacteristic(new BluetoothGattCharacteristic(PSM,
                    BluetoothGattCharacteristic.PROPERTY_READ, BluetoothGattCharacteristic.PERMISSION_READ));
            BleLink.start(this, bm.getAdapter());
            gatt.addService(s);
            advertiser = bm.getAdapter().getBluetoothLeAdvertiser();
            if (advertiser != null) {
                advertiser.startAdvertising(new AdvertiseSettings.Builder()
                                .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_POWER)
                                .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
                                .setConnectable(true).build(),
                        new AdvertiseData.Builder().addServiceUuid(new ParcelUuid(SERVICE)).build(),
                        advertiseCallback);
            }
        } catch (Exception e) {
            stopGatt();
        }
    }

    private final BluetoothGattServerCallback callback = new BluetoothGattServerCallback() {
        @Override
        public void onConnectionStateChange(BluetoothDevice d, int status, int state) {
            if (state == BluetoothProfile.STATE_CONNECTED) newNonce();   // a fresh nonce per connection
        }

        @Override
        public void onCharacteristicReadRequest(BluetoothDevice d, int requestId, int offset, BluetoothGattCharacteristic c) {
            byte[] v;
            if (NONCE.equals(c.getUuid())) {
                if (System.currentTimeMillis() - nonceAt > NONCE_LIFETIME_MS) newNonce();
                v = nonce;
            }
            else if (RESULT.equals(c.getUuid())) v = result.getBytes(StandardCharsets.UTF_8);
            else if (PRESENCE.equals(c.getUuid())) v = presenceProof(challenges.get(d.getAddress()));
            else if (PSM.equals(c.getUuid())) { int p = BleLink.psm(); v = new byte[] { (byte) (p >> 8), (byte) p }; }
            else v = new byte[0];
            byte[] part = offset >= v.length ? new byte[0] : Arrays.copyOfRange(v, offset, v.length);
            try { gatt.sendResponse(d, requestId, BluetoothGatt.GATT_SUCCESS, offset, part); } catch (SecurityException ignored) { }
        }

        @Override
        public void onCharacteristicWriteRequest(BluetoothDevice d, int requestId, BluetoothGattCharacteristic c,
                                                 boolean prepared, boolean needResponse, int offset, byte[] value) {
            if (PRESENCE.equals(c.getUuid())) {
                if (!prepared && offset == 0 && value != null && value.length == 16) challenges.put(d.getAddress(), value.clone());
                if (needResponse) {
                    try { gatt.sendResponse(d, requestId, BluetoothGatt.GATT_SUCCESS, 0, null); } catch (SecurityException ignored) { }
                }
                return;
            }
            int status = BluetoothGatt.GATT_SUCCESS;
            boolean fresh = System.currentTimeMillis() - nonceAt <= NONCE_LIFETIME_MS;
            String wifi = null;
            boolean wifiOk = !prepared && offset == 0 && COMMAND.equals(c.getUuid()) && value != null
                    && value.length > 29 && value[0] == 'W' && fresh && (wifi = openWifi(value)) != null;
            if (wifiOk) {
                final String cmd = wifi;
                newNonce();
                result = "pending";
                new Thread(() -> result = askHelper(cmd)).start();
            } else if (prepared || offset != 0 || !COMMAND.equals(c.getUuid()) || value == null || value.length != 33
                    || !fresh || !verify(value)) {
                status = BluetoothGatt.GATT_WRITE_NOT_PERMITTED;
                newNonce();   // a failed attempt burns the nonce too
            } else {
                final String cmd = value[0] == '1' ? "hotspot-on" : "hotspot-off";
                newNonce();   // one command per nonce
                result = "pending";
                new Thread(() -> result = askHelper(cmd)).start();
            }
            if (needResponse) {
                try { gatt.sendResponse(d, requestId, status, offset, null); } catch (SecurityException ignored) { }
            }
        }
    };

    /** A Wi-Fi network from the Mac, decrypted and checked; the helper command that saves it, or null. */
    private String openWifi(byte[] value) {
        try {
            String s = getSharedPreferences(PREFS, MODE_PRIVATE).getString("secret", null);
            if (s == null) return null;
            Mac mac = Mac.getInstance("HmacSHA256");
            mac.init(new SecretKeySpec(Base64.decode(s, Base64.DEFAULT), "HmacSHA256"));
            byte[] key = mac.doFinal("portoid wifi v1".getBytes(StandardCharsets.UTF_8));
            javax.crypto.Cipher gcm = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding");
            gcm.init(javax.crypto.Cipher.DECRYPT_MODE, new SecretKeySpec(key, "AES"),
                     new javax.crypto.spec.GCMParameterSpec(128, Arrays.copyOfRange(value, 1, 13)));
            gcm.updateAAD(new byte[] { 'W' });
            gcm.updateAAD(nonce);   // this connection's one-use nonce: a replayed message fails
            byte[] plain = gcm.doFinal(value, 13, value.length - 13);
            String[] f = new String(plain, StandardCharsets.UTF_8).split("\0", -1);
            if (f.length != 3 || f[0].isEmpty() || !f[1].matches("open|owe|wpa2|wpa3")) return null;
            String cmd = "wifi-add " + Base64.encodeToString(f[0].getBytes(StandardCharsets.UTF_8), Base64.NO_WRAP) + " " + f[1];
            if (!f[2].isEmpty()) cmd += " " + Base64.encodeToString(f[2].getBytes(StandardCharsets.UTF_8), Base64.NO_WRAP);
            return cmd;
        } catch (Exception e) {
            return null;
        }
    }

    private boolean verify(byte[] value) {
        try {
            String s = getSharedPreferences(PREFS, MODE_PRIVATE).getString("secret", null);
            if (s == null) return false;
            Mac mac = Mac.getInstance("HmacSHA256");
            mac.init(new SecretKeySpec(Base64.decode(s, Base64.DEFAULT), "HmacSHA256"));
            mac.update(nonce);
            mac.update(value, 0, 1);
            byte[] want = mac.doFinal();
            return MessageDigest.isEqual(want, Arrays.copyOfRange(value, 1, 33));
        } catch (Exception e) {
            return false;
        }
    }

    /** One command to Portoid's helper (shell user) on the phone, over localhost with its token. */
    String askHelper(String cmd) { return askHelper(this, cmd); }

    static String askHelper(Context ctx, String cmd) { return HelperLink.ask(cmd); }
}
