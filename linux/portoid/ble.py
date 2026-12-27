"""Bluetooth: the encrypted link to the phone app when Wi-Fi isn't there, the hotspot, and locking when you walk
away. Ports of BluetoothLink, Hotspot, WindowTunnel and WalkAway.swift, on BlueZ.

The phone app keeps a key for each computer (since version 49; see companion/Keys.java). This one registers under
its own id with "hotspot-ble-add", which older versions refuse. Never send "hotspot-ble" or "hotspot-ble-off" from
here: they replace and remove the Mac's key."""
import base64
import ctypes
import fcntl
import hashlib
import hmac
import json
import os
import socket
import struct
import threading
import time
import uuid

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from gi.repository import Gio, GLib

from .base import COMPANION, HELPER, bg, companion, computer_id, log, main, prefs, run, secret_clear, secret_get, secret_set, sh
from .session import push_helper
from .tunnel import close

BASE = "7b3e000{}-5f2a-4c6d-9b1e-706f72746f69"
SERVICE, NONCE, COMMAND, RESULT, PRESENCE, PSM = (BASE.format(i) for i in range(1, 7))
BLUEZ, PROPS = "org.bluez", "org.freedesktop.DBus.Properties"


def key_tag(secret):
    """Says which computer's key is meant."""
    return hmac.digest(secret, b"portoid key tag v1", hashlib.sha256)[:4]


def presence(secret, challenge):
    return hmac.digest(secret, b"portoid presence v1" + challenge, hashlib.sha256)[:16]


def wifi_request(secret, nonce, iv, ssid, security, password):
    """A Wi-Fi network for the phone to save, sealed with a key made from the shared secret."""
    key = hmac.digest(secret, b"portoid wifi v1", hashlib.sha256)
    return b"W" + iv + AESGCM(key).encrypt(iv, b"\0".join(x.encode() for x in (ssid, security, password)), b"W" + nonce)


class Closed(Exception):
    pass


class Channel:
    """The link's handshake and frames, over any connected socket."""

    def __init__(self, sock, secret):
        self.s, self._secret, self._buf = sock, secret, bytearray()
        self._sent = self._received = 0
        self._lock = threading.Lock()

    def _read(self, n):
        while len(self._buf) < n:
            try:
                d = self.s.recv(65536)   # a whole Bluetooth packet at a time
            except OSError as e:
                raise Closed(str(e)) from None
            if not d:
                raise Closed("the phone closed the channel")
            self._buf += d
        out = bytes(self._buf[:n])
        del self._buf[:n]
        return out

    def handshake(self):
        mine = os.urandom(16)
        self.s.sendall(b"PL2" + key_tag(self._secret) + mine)
        d = self._read(32)
        theirs, proof = d[:16], d[16:]

        def key(label):
            return hmac.digest(self._secret, f"portoid link v1 {label}".encode() + mine + theirs, hashlib.sha256)
        if not hmac.compare_digest(key("phone")[:16], proof):
            raise Closed("the phone failed the handshake")
        self.s.sendall(key("mac")[:16])
        self._out, self._in = AESGCM(key("m2p")), AESGCM(key("p2m"))

    def receive(self):
        n = struct.unpack(">I", self._read(4))[0]
        if not 16 <= n <= 1 << 20:
            raise Closed("bad frame")
        try:
            plain = self._in.decrypt(struct.pack(">IQ", 0, self._received), self._read(n), None)
        except InvalidTag:
            raise Closed("a frame failed to decrypt") from None
        self._received += 1
        return json.loads(plain)

    def send(self, obj):
        with self._lock:
            box = self._out.encrypt(struct.pack(">IQ", 0, self._sent), json.dumps(obj).encode(), None)
            self._sent += 1
            data = struct.pack(">I", len(box)) + box
            for i in range(0, len(data), 512):   # each send is one Bluetooth packet, at most the phone's MTU
                self.s.sendall(data[i:i + 512])


def l2cap(address, random, psm):
    """A connected LE L2CAP socket. Through libc: Python's own addresses only recently learned about LE."""
    s = socket.socket(socket.AF_BLUETOOTH, socket.SOCK_SEQPACKET, socket.BTPROTO_L2CAP)
    libc = ctypes.CDLL(None, use_errno=True)

    def addr(bd, port, kind):
        return struct.pack("<HH6sHBx", socket.AF_BLUETOOTH, port, bytes.fromhex(bd.replace(":", ""))[::-1], 0, kind)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_SNDTIMEO, struct.pack("ll", 15, 0))
    for fn, a in ((libc.bind, addr("00:00:00:00:00:00", 0, 1)), (libc.connect, addr(address, psm, 2 if random else 1))):
        if fn(s.fileno(), a, len(a)):
            e = ctypes.get_errno()
            s.close()
            raise OSError(e, os.strerror(e))
    return s


def rssi(address):
    """The signal strength of a connected device, from the Bluetooth controller; None if it can't say."""
    HCIGETCONNLIST, want = 0x800448D4, bytes.fromhex(address.replace(":", ""))[::-1]
    try:
        with socket.socket(socket.AF_BLUETOOTH, socket.SOCK_RAW, socket.BTPROTO_HCI) as s:
            buf = bytearray(struct.pack("<HH", 0, 10) + bytes(160))
            fcntl.ioctl(s.fileno(), HCIGETCONNLIST, buf)
            for i in range(struct.unpack_from("<H", buf, 2)[0]):
                handle, bd = struct.unpack_from("<H6s", buf, 4 + 16 * i)
                if bd == want:
                    break
            else:
                return None
            s.setsockopt(socket.SOL_HCI, socket.HCI_FILTER, struct.pack("<IIIHxx", 1 << 4, 1 << 0x0E, 0, 0x1405))
            s.bind((0,))
            s.settimeout(1)
            s.send(struct.pack("<BHBH", 1, 0x1405, 2, handle))
            d = s.recv(64)   # 04 0e len packets opcode(2) status handle(2) rssi
            return struct.unpack_from("b", d, 9)[0] if len(d) > 9 and d[6] == 0 else None
    except OSError:
        return None


class Unreachable(Closed):
    """Heard, but it doesn't connect. When it does, that takes half a second; else the phone has changed its address."""


class Bluez:
    """The few BlueZ calls needed, blocking (never on the main loop)."""

    def __init__(self):
        self.bus = Gio.bus_get_sync(Gio.BusType.SYSTEM)

    def _ask(self, path, iface, method, args=None, timeout=15):
        try:
            return self.bus.call_sync(BLUEZ, path, iface, method, args, None, Gio.DBusCallFlags.NONE, timeout * 1000, None)
        except GLib.Error as e:
            raise Closed(e.message.split(": ", 1)[-1]) from None

    def call(self, *a, **k):
        return self._ask(*a, **k).unpack()

    def objects(self):
        return self.call("/", "org.freedesktop.DBus.ObjectManager", "GetManagedObjects")[0]

    def adapter(self):
        for p, i in self.objects().items():
            if "org.bluez.Adapter1" in i:
                if not i["org.bluez.Adapter1"].get("Powered"):
                    raise Closed("Bluetooth is off on this computer")
                return p
        raise Closed("this computer has no Bluetooth")

    def discover(self, a, on):
        if on:
            self.call(a, "org.bluez.Adapter1", "SetDiscoveryFilter",
                      GLib.Variant("(a{sv})", ({"Transport": GLib.Variant("s", "le"), "DuplicateData": GLib.Variant("b", True)},)))
        self.call(a, "org.bluez.Adapter1", "StartDiscovery" if on else "StopDiscovery")

    def phones(self):
        """[(path, properties)] of what advertises Portoid's service, strongest first."""
        r = self._ask("/", "org.freedesktop.DBus.ObjectManager", "GetManagedObjects")
        if SERVICE.encode() not in r.get_data_as_bytes().get_data():   # unpacking everything in range is slow, and find() asks all the time
            return []
        d = [(p, i["org.bluez.Device1"]) for p, i in r.unpack()[0].items() if SERVICE in i.get("org.bluez.Device1", {}).get("UUIDs", [])]
        return sorted((x for x in d if "RSSI" in x[1] or x[1].get("Connected")), key=lambda x: -x[1].get("RSSI", -999))

    def find(self, rejected, seconds):
        """Some controllers (Apple's) report most devices as a scan starts and then hardly any, so it's started afresh
        every 2 seconds."""
        a = self.adapter()
        self.discover(a, True)
        try:
            began = time.monotonic()
            end = began + seconds
            while time.monotonic() < end:
                if time.monotonic() - began > 2:
                    self.discover(a, False)
                    self.discover(a, True)
                    began = time.monotonic()
                for p, d in self.phones():
                    if p not in rejected:
                        return p, d
                time.sleep(0.2)
        finally:
            try:
                self.discover(a, False)
            except Closed:
                pass
        return None

    def connect(self, path, secret):
        """Connects and makes sure it's our phone: it must answer a random challenge with the shared secret."""
        try:
            self.call(path, "org.bluez.Device1", "Connect", timeout=6)
        except Closed as e:
            raise Unreachable(str(e)) from None
        for _ in range(100):
            if self.call(path, PROPS, "Get", GLib.Variant("(ss)", ("org.bluez.Device1", "ServicesResolved")))[0]:
                break
            time.sleep(0.1)
        chars = {i["org.bluez.GattCharacteristic1"]["UUID"]: p for p, i in self.objects().items()
                 if p.startswith(path + "/") and "org.bluez.GattCharacteristic1" in i}
        if PRESENCE not in chars:
            raise Closed("no Portoid service there")
        challenge = os.urandom(16)
        self.write(chars[PRESENCE], key_tag(secret) + challenge)   # 20 bytes: the most that fits the smallest packet
        if not hmac.compare_digest(self.read(chars[PRESENCE]), presence(secret, challenge)):
            raise PermissionError("a phone that doesn’t have this computer’s key")
        return chars

    def disconnect(self, path):
        try:
            self.call(path, "org.bluez.Device1", "Disconnect")
        except Closed:
            pass

    def read(self, p):
        return bytes(self.call(p, "org.bluez.GattCharacteristic1", "ReadValue", GLib.Variant("(a{sv})", ({},)))[0])

    def write(self, p, value):
        self.call(p, "org.bluez.GattCharacteristic1", "WriteValue", GLib.Variant("(aya{sv})", (value, {"type": GLib.Variant("s", "request")})))


class Link:
    def __init__(self, hub):
        self.hub, self.connected, self.battery, self.name = hub, False, None, ""
        self.path = self.address = None
        self._channel, self._pending, self._next, self._running = None, {}, 1, False
        self._wake, self._told = threading.Event(), False
        self._keys = threading.Lock()   # one setup at a time, or two could each make a key

    def wanted(self):
        return prefs["bluetooth"] or prefs["walkAwayLock"]

    def phone_ready(self, t):
        """The phone app answers over adb: give it this computer's key and make sure Portoid's helper runs there,
        or take the key back once Bluetooth is off here."""
        def work():
            with self._keys:
                (self._setup if self.wanted() else self._forget)(t.serial, t.key)
        bg(work)

    def _forget(self, s, phone):
        if secret_get("bluetooth"):
            r = companion(s, ["--es", "cmd", "hotspot-ble-remove", "--es", "computer", computer_id()])
            if r and r[0]:
                secret_clear("bluetooth")
                prefs["bluetoothPhones"] = []
                log("bluetooth", "key removed from the phone")

    def _setup(self, s, phone):
        key = secret_get("bluetooth")
        new = not key
        if new:
            key = base64.b64encode(os.urandom(32)).decode()
            if not secret_set("bluetooth", key, "Bluetooth key"):
                return log("bluetooth", "no keyring to keep the key in")
            prefs["bluetoothPhones"] = []
        sh(s, "; ".join(f"pm grant {COMPANION} android.permission.{p}" for p in ("BLUETOOTH_ADVERTISE", "BLUETOOTH_CONNECT", "WRITE_SECURE_SETTINGS")))
        self.hub.hotspot.start_helper(s)
        self.hub.hotspot.learn(s)
        # Only when it's needed: Android keeps the last commands to apps, key and all, in what `dumpsys` and bug reports show.
        if phone in prefs["bluetoothPhones"] and "ServiceRecord" in sh(s, f"dumpsys activity services {COMPANION}/.Hotspot").out:
            return main(self.update)
        r = companion(s, ["--es", "cmd", "hotspot-ble-add", "--es", "computer", computer_id(), "--es", "secret64", key])
        log("bluetooth", f"listener on the phone: {r[1] if r else 'no answer'}")
        if r and r[0]:
            prefs["bluetoothPhones"] = [*(p for p in prefs["bluetoothPhones"] if p != phone), phone]
        elif r:
            if new:
                secret_clear("bluetooth")
            if not self._told:
                self._told = True
                main(self.hub.say, "Bluetooth needs a newer Portoid app on the phone (1.4 or later)")
        main(self.update)

    def update(self):
        self._wake.set()
        if self.wanted() and not self._running:
            self._running = True
            threading.Thread(target=self._run, daemon=True).start()

    def _run(self):
        skip, said, since = {}, "", time.monotonic()   # skip: addresses not to try, and until when
        while self.wanted():
            key = secret_get("bluetooth")
            if not key:
                break   # needs the phone connected over adb once
            why, bz, found, pause = "", None, None, 10
            try:
                bz = Bluez()
                found = bz.find({p for p, until in skip.items() if time.monotonic() < until}, 20)
                if found:
                    self._session(bz, *found, base64.b64decode(key))
                else:
                    why = "phone not found"
            except PermissionError as e:
                prefs["bluetoothPhones"] = []   # perhaps ours, set up afresh: it gets the key again over adb
                skip[found[0]], why = time.monotonic() + 300, str(e)
            except Unreachable as e:
                skip[found[0]], why, pause = time.monotonic() + 30, f"not reachable: {e}", 0.5
            except (Closed, OSError) as e:
                why = str(e)
            if self.connected:
                since, pause = time.monotonic(), 1
            elif time.monotonic() - since < 120:   # just started, or just lost: it's probably near
                pause = min(pause, 2)
            if why and why != said:
                log("bluetooth", why)
            said = why
            self._down(bz)
            self._wake.clear()
            self._wake.wait(pause)
        self._running = False

    def _session(self, bz, path, dev, secret):
        self.path = path
        chars = bz.connect(path, secret)
        if PSM not in chars:
            raise Closed("the phone app is too old for the link")
        v = bz.read(chars[PSM])
        psm = struct.unpack(">H", v)[0] if len(v) == 2 else 0
        if not psm:
            raise Closed("the phone isn’t listening")
        sock = l2cap(dev["Address"], dev.get("AddressType") == "random", psm)
        ch = Channel(sock, secret)
        sock.settimeout(10)
        ch.handshake()
        sock.settimeout(None)
        self._channel, self.address, self.name = ch, dev["Address"], dev.get("Name", "")
        self.connected = True
        log("bluetooth", "link up")
        main(self.hub.changed, "link")
        while self.wanted():
            self._receive(ch.receive())

    def _receive(self, o):
        kind = o.get("type")
        if kind == "reply":
            w = self._pending.pop(o.get("id"), None)
            if w:
                w[1] = (o.get("ok", False), o.get("text", ""))
                w[0].set()
        elif kind == "battery" and "level" in o:
            self.battery = (o["level"], o.get("charging", False))
            main(self.hub.changed, "battery")
        elif kind != "hello":
            main(self.hub.notes.event, o)

    def _down(self, bz):
        was, self.connected = self.connected, False
        ch, self._channel, self.address = self._channel, None, None
        if ch:
            close(ch.s)
        if bz and self.path:
            bz.disconnect(self.path)
        self.path = None
        for w in list(self._pending.values()):
            w[0].set()
        self._pending.clear()
        if was:
            log("bluetooth", "link down")
            main(self.hub.changed, "link")

    def command(self, fields):
        """Blocking. The same commands as over adb: (ok, text), or None if the link is down or silent."""
        ch = self._channel
        if not self.connected or not ch:
            return None
        i, self._next = self._next, self._next + 1
        w = self._pending[i] = [threading.Event(), None]
        try:
            ch.send({**fields, "id": i})
        except OSError:
            pass
        else:
            w[0].wait(15)
        self._pending.pop(i, None)
        return w[1]

    def request(self, fields, build):
        """Over the link, or else one signed request of its own. Blocking; "ok …" or "error …"."""
        r = self.command(fields)
        if r and (r[0] or "not over Bluetooth" not in r[1]):
            return r[1] if r[0] else f"error {r[1]}"
        key = secret_get("bluetooth")
        if not key:
            return "error Bluetooth isn’t set up. Turn it on in Settings, and connect the phone over Wi-Fi or USB once."
        secret, path = base64.b64decode(key), None
        try:
            bz = Bluez()
            found = bz.find(set(), 30)
            if not found:
                return "error Couldn’t find the phone over Bluetooth. Is it nearby, with Bluetooth on?"
            path = found[0]
            chars = bz.connect(path, secret)
            bz.write(chars[COMMAND], build(bz.read(chars[NONCE]), secret))
            for _ in range(60):
                r = bz.read(chars[RESULT]).decode(errors="replace")
                if r not in ("pending", "idle"):
                    return r
                time.sleep(0.5)
            return "error The phone didn’t finish in time."
        except (Closed, OSError, KeyError) as e:
            return f"error {e}"
        finally:
            if path:
                bz.disconnect(path)


class Hotspot:
    """The phone's hotspot, and joining it. Its name and password are kept in the keyring, so it also works when
    this computer has no network to reach the phone by."""

    def __init__(self, hub):
        self.hub, self.busy, self.joined, self.status = hub, False, False, ""

    @staticmethod
    def helper(serial, cmd):
        push_helper(serial)
        out = sh(serial, f"CLASSPATH={HELPER} app_process / me.tinius.portoid.Daemon {cmd}", timeout=30).out.strip().splitlines()
        if out and out[-1].startswith("ok"):
            return out[-1][3:]
        log("bluetooth", f"helper {cmd}: {out[-1] if out else 'no answer'}")
        return None

    @staticmethod
    def start_helper(serial):
        """Only the shell may switch tethering on, so a helper stays running there. One is enough: a Mac's will do."""
        push_helper(serial)
        # The name is split so this command line doesn't match itself.
        find = 'C=me.tinius.portoid.Daem; pgrep -f "${C}on serve" >/dev/null'
        r = sh(serial, f"{find} && echo running || (CLASSPATH={HELPER} setsid app_process / ${{C}}on serve </dev/null >/dev/null 2>&1 & sleep 1; "
                       f"{find} && echo started || echo failed)", timeout=20)
        log("bluetooth", f"helper: {r.out.strip()}")

    def learn(self, serial):
        try:
            o = json.loads(self.helper(serial, "hotspot-status") or "{}")
        except ValueError:
            return
        if o.get("ssid") and o.get("passphrase"):
            secret_set("hotspot", json.dumps({"ssid": o["ssid"], "passphrase": o["passphrase"]}), "phone hotspot")

    def toggle(self):
        if self.busy:
            return
        self.busy = True
        self._say("Turning off the hotspot…" if self.joined else "Turning on the hotspot…")

        def done(r):
            self.busy = False
            self._say(r if r is not None else "Something went wrong with the hotspot. The log has details.")
        bg(self._off if self.joined else self._on, done=done)

    def _say(self, text):
        self.status = text
        self.hub.changed("hotspot")

    def _switch(self, on):
        t = self.hub.phone
        if t and not t.is_tunnel and self.helper(t.serial, f"hotspot-{'on' if on else 'off'}") is not None:
            return "ok"
        byte = b"1" if on else b"0"
        return self.hub.link.request({"cmd": f"hotspot-{'on' if on else 'off'}"},
                                     lambda nonce, secret: byte + hmac.digest(secret, nonce + byte, hashlib.sha256))

    def _on(self):
        t = self.hub.phone
        if t and not t.is_tunnel:
            self.learn(t.serial)
        saved = secret_get("hotspot")
        if not saved:
            return "Connect the phone over Wi-Fi or USB once first."
        o = json.loads(saved)
        r = self._switch(True)
        if not r.startswith("ok"):
            return r.removeprefix("error ")
        main(self._say, f"Joining {o['ssid']}…")
        if join(o["ssid"], o["passphrase"]):
            self.joined = True
            return ""
        return f"The hotspot is on, but this computer couldn’t join {o['ssid']}. Choose it in the Wi-Fi menu."

    def _off(self):
        r = self._switch(False)
        self.joined = False
        return "" if r.startswith("ok") else "Couldn’t reach the phone to turn its hotspot off."


def join(ssid, password):
    """Through NetworkManager. The password goes over D-Bus, not on a command line."""
    import gi
    gi.require_version("NM", "1.0")
    from gi.repository import NM
    ctx = GLib.MainContext.new()   # libnm wants a main loop; this thread gets its own
    ctx.push_thread_default()
    try:
        c = NM.Client.new(None)
        dev = next((d for d in c.get_devices() if d.get_device_type() == NM.DeviceType.WIFI), None)
        if not dev:
            return False
        raw = ssid.encode()
        for _ in range(8):
            ap = next((a for a in dev.get_access_points() if a.get_ssid() and a.get_ssid().get_data() == raw), None)
            if ap:
                break
            dev.request_scan_async(None, None)
            end = time.monotonic() + 3
            while time.monotonic() < end:
                ctx.iteration(False) or time.sleep(0.05)
        else:
            return False
        con = next((x for x in c.get_connections() if x.get_id() == "Portoid hotspot"), None)
        state = {"done": None}

        def finish(ok):
            state["done"] = ok
        if con:
            con.delete(None)   # made here earlier; the password may have changed
        con = NM.SimpleConnection.new()
        s = NM.SettingConnection.new()
        s.props.id, s.props.type, s.props.uuid = "Portoid hotspot", "802-11-wireless", str(uuid.uuid4())
        s.props.autoconnect = False
        w, k = NM.SettingWireless.new(), NM.SettingWirelessSecurity.new()
        w.props.ssid = GLib.Bytes.new(raw)
        sae = ap.get_rsn_flags() & getattr(NM, "80211ApSecurityFlags").KEY_MGMT_SAE and not ap.get_rsn_flags() & getattr(NM, "80211ApSecurityFlags").KEY_MGMT_PSK
        k.props.key_mgmt, k.props.psk = "sae" if sae else "wpa-psk", password
        for x in (s, w, k):
            con.add_setting(x)

        def added(cl, res):
            try:
                ac = cl.add_and_activate_connection_finish(res)
            except GLib.Error as e:
                log("bluetooth", f"join: {e.message}")
                return finish(False)

            def moved(*_):
                if ac.get_state() == NM.ActiveConnectionState.ACTIVATED:
                    finish(True)
                elif ac.get_state() == NM.ActiveConnectionState.DEACTIVATED:
                    finish(False)
            state["ac"] = ac
            ac.connect("notify::state", moved)
            moved()
        c.add_and_activate_connection_async(con, dev, ap.get_path(), None, added)
        end = time.monotonic() + 45
        while state["done"] is None and time.monotonic() < end:
            ctx.iteration(False) or time.sleep(0.05)
        return bool(state["done"])
    finally:
        ctx.pop_thread_default()


def share_wifi(hub):
    """The network this computer is on, for the phone to save and join. Blocking; returns what to tell you."""
    name = next((l.split(":", 1)[1] for l in run(["nmcli", "-t", "-f", "ACTIVE,NAME,TYPE", "connection", "show", "--active"]).out.splitlines()
                 if l.startswith("yes:") and l.endswith(":802-11-wireless")), None)
    if not name:
        return "This computer isn’t on a Wi-Fi network."
    name = name.rsplit(":", 1)[0].replace("\\:", ":")
    r = run(["nmcli", "-s", "-t", "-e", "no", "-f", "802-11-wireless.ssid,802-11-wireless-security.key-mgmt,802-11-wireless-security.psk",
             "connection", "show", "id", name], timeout=60)
    f = dict(l.split(":", 1) for l in r.out.splitlines() if ":" in l)
    ssid, mgmt, psk = (f.get(k, "") for k in ("802-11-wireless.ssid", "802-11-wireless-security.key-mgmt", "802-11-wireless-security.psk"))
    kind = {"": "open", "none": None, "owe": "owe", "sae": "wpa3", "wpa-psk": "wpa2"}.get(mgmt)
    if not kind:
        return f"“{ssid}” needs a sign-in the phone has to set up itself."
    if kind in ("wpa2", "wpa3") and not psk:
        return f"Couldn’t read the password of “{ssid}”."
    t = hub.phone
    if t and not t.is_tunnel:
        from .base import adb, quote
        cmd = f"cmd wifi add-network {quote(ssid)} {kind}" + ("" if kind in ("open", "owe") else f" {quote(psk)}")
        r = adb(t.serial, "shell", input=cmd + "\nexit\n", timeout=20)   # on stdin: not in `ps`
        ok = r.ok and "error" not in r.all.lower() and "exception" not in r.all.lower()
        why = "The phone didn’t accept it."
    else:
        r = hub.link.request({"cmd": "wifi-add", "security": kind, "ssid64": base64.b64encode(ssid.encode()).decode(),
                              "pass64": base64.b64encode(psk.encode()).decode()},
                             lambda nonce, secret: wifi_request(secret, nonce, os.urandom(12), ssid, kind, psk))
        ok, why = r.startswith("ok"), r.removeprefix("error ")
    return f"Shared “{ssid}”: the phone joins it whenever it’s in range." if ok else f"Couldn’t share “{ssid}”. {why}"


class TunnelBroker:
    """Windows without Wireless debugging: asks the phone over Bluetooth for an encrypted port, a new key each time."""

    def __init__(self, hub):
        self.hub, self.available, self._probe, self._at = hub, False, None, -99.0

    def request(self):
        """Blocking. One line for a window's stdin, or None."""
        key = base64.b64encode(os.urandom(32)).decode()
        r = self.hub.link.command({"cmd": "tunnel-open", "key": key})
        f = r[1].split() if r and r[0] else []
        return f"{f[1]} {f[2]} {key}" if len(f) == 3 and f[0] == "ok" and f[1].isdigit() else None

    def check(self):
        """Blocking. Whether the phone can be reached this way now."""
        from .tunnel import Tunnel, TunnelError
        if not self.hub.link.connected:
            self.available = False
            return False
        if time.monotonic() - self._at < 45:
            return self.available
        self._at = time.monotonic()
        line = self.request()
        try:
            Tunnel(line).find_phone()
            self.available = True
        except (TunnelError, AttributeError):
            self.available = False
        return self.available


class WalkAway:
    """Locks the screen when the phone's signal stays weak or goes quiet. Arms only once the phone has been near
    since you unlocked, or the computer woke, so working without the phone doesn't lock you out again and again.
    Someone leaving fades first. A strong signal that just stops is more likely the link: it gets time to come back."""
    QUIET, SUDDEN = 12, 25

    def __init__(self, hub, lock=None, clock=time.monotonic, slept=lambda: time.clock_gettime(time.CLOCK_BOOTTIME) - time.monotonic()):
        self.hub, self.clock, self.slept = hub, clock, slept
        self._slept, self._extra = slept(), 0
        self.lock = lock or (lambda: run(["loginctl", "lock-session"]))
        self.samples, self.last, self.far, self.armed, self.locked = [], None, None, False, False
        self.state, self._timer = "Off", 0

    def update(self):
        on = prefs["walkAwayLock"]
        if on and not self._timer:
            self.hub.desk.bus.signal_subscribe("org.gnome.ScreenSaver", "org.gnome.ScreenSaver", "ActiveChanged", None, None,
                                               Gio.DBusSignalFlags.NONE, lambda *a: self.screen(a[5].unpack()[0]))
            threading.Thread(target=self._measure, daemon=True).start()
            self._timer = GLib.timeout_add_seconds(1, self._tick)
        elif not on:
            self.state = "Off"

    def _tick(self):
        if not prefs["walkAwayLock"]:
            self._timer = 0
            return False
        self.evaluate()
        return True

    def _measure(self):
        while prefs["walkAwayLock"]:
            a = self.hub.link.address if self.hub.link.connected else None
            v = rssi(a) if a else None
            if v is not None and -127 < v < 0:
                main(self.heard, v)
            time.sleep(1)

    def screen(self, locked):
        self.locked, self.far = locked, None
        if locked:
            self.armed = False

    def heard(self, v):
        now = self.last = self.clock()
        self.samples = [(t, x) for t, x in self.samples if now - t <= 10] + [(now, v)]

    @property
    def signal(self):
        """The median of the last few seconds: a hand over the phone doesn't count."""
        v = sorted(x for _, x in self.samples)
        return v[len(v) // 2] if v else None

    def evaluate(self):
        now, slept = self.clock(), self.slept()
        if slept - self._slept > 2:   # the link doesn't outlive sleep, and that's not you leaving
            self.samples, self.armed, self.far, self.last = [], False, None, None
        self._slept = slept
        quiet = self.last is None or now - self.last > self.QUIET
        if quiet:
            self.samples = []
        s = self.signal
        if self.locked:
            self.state = "Screen locked"
        elif s is not None and s >= prefs["walkAwayThreshold"]:
            self.far, self.armed, self.state = None, True, f"Phone nearby · {s} dBm"
        elif not self.armed:
            self.state = "Phone not heard; locks once it’s been near" if quiet else "Phone too far; locks once it’s been near"
        else:
            if self.far is None:
                self.far, self._extra = now, self.SUDDEN if quiet else 0
            self.state = "Phone not heard" if quiet else f"Phone moving away · {s} dBm"
            if now - self.far >= prefs["walkAwayDelay"] + self._extra:
                log("bluetooth", f"locking: {self.state}")
                self.armed, self.far = False, None
                self.lock()
