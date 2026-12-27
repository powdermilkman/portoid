"""python3 -m unittest discover -s linux/tests   (no phone needed)"""
import hashlib
import hmac
import io
import json
import os
import socket
import struct
import sys
import tempfile
import threading
import unittest
from pathlib import Path

for _d in ("CONFIG", "STATE", "CACHE"):   # never the real settings and logs
    os.environ[f"XDG_{_d}_HOME"] = tempfile.mkdtemp()
sys.path.insert(0, str(Path(__file__).parents[1]))

from cryptography.hazmat.primitives.ciphers.aead import AESGCM  # noqa: E402

from portoid import apps, base, ble, codes, dav, device, files, notify, session, thumbs, tunnel, unlock, windows  # noqa: E402
from portoid.calls import Contacts, dialable, pretty  # noqa: E402


class Parsing(unittest.TestCase):
    def test_devices(self):
        out = ("List of devices attached\n10.0.0.2:5555 device product:x model:Pixel_9 device:tokay\n"
               "adb-ABC-x._adb-tls-connect._tcp device model:Pixel_9 device:tokay\nXYZ123 unauthorized usb:1-1\n")
        d = device.parse_devices(out)
        self.assertEqual([t.kind for t in d], [2, 1, 0])
        self.assertEqual((d[1].title, d[2].state), ("Pixel 9", "unauthorized"))

    def test_battery(self):
        b = device.parse_battery("  AC powered: true\n  status: 2\n  level: 71\npw-sysfs 2500000\npw-sysfs 4000000\n")
        self.assertEqual((b.level, b.charging, round(b.watts), b.text), (71, True, 10, "71% · 10 W"))
        self.assertFalse(device.parse_battery("AC powered: false\nstatus: 5\nlevel: 100").charging)
        self.assertIsNone(device.parse_battery("nope"))

    def test_stats(self):
        s = device.parse_stats("c1 cpu 100 0 100 800 0\np1 10\nc2 cpu 150 0 150 900 0\np2 30\nMemTotal: 1000 kB\nMemAvailable: 250 kB\n"
                               "df /dev/x 1000 400 600 40% /data")
        self.assertEqual((s["cpu"], s["mine"], s["ram"], s["disk"]), (.5, .1, .75, .4))
        self.assertIsNone(device.parse_stats("c1 cpu"))

    def test_apps(self):
        a = apps.parse_apps("[server] List of apps:\n * Settings      com.android.settings\n - My App 2   org.x.my_app\n - bad   $(reboot).x\n")
        self.assertEqual([(x.name, x.package, x.system) for x in a], [("My App 2", "org.x.my_app", False), ("Settings", "com.android.settings", True)])

    def test_notifications(self):
        n = notify.parse_dump("""  Notification List:
    NotificationRecord(0x01: pkg=com.chat user=UserHandle{0} id=1 importance=4 key=0|com.chat|1|null|10: Notification(x))
      flags=AUTO_CANCEL
      mInterruptionTimeMs=500
            extras={
                android.title=String (Ann (work))
                android.text=String (first
second)
                android.subText=null
            }
    NotificationRecord(0x02: pkg=com.music importance=2 key=k2: x)
      flags=ONGOING_EVENT|NO_CLEAR
  Notification attention state:
""")
        self.assertEqual((n[0].title, n[0].text, n[0].subText, n[0].key), ("Ann (work)", "first\nsecond", None, "0|com.chat|1|null|10"))
        self.assertEqual([x.wanted() for x in n], [True, False])

    def test_codes(self):
        for text, want in (("Your verification code is 482913", "482913"), ("G-482913 is your Google code", "482913"), ("Code: 123-456", "123456"),
                           ("Login at 10:30, $2500 due", None), ("See you in 2026", None), ("Login policy since 2026", None), ("Your PIN: 2024", "2024")):
            self.assertEqual(codes.find(text), want, text)

    def test_codes_among_other_numbers(self):
        for title, body, want in (
                ("22395", "Your verification code is 482913", "482913"), ("(855) 555-0134", "482913 is your code", "482913"),
                ("Verify your login", "739 201", "739201"), ("Bank", "Your code for card ending in 4821 is 739201", "739201"),
                ("Bank", "739201 is your code for account 4821", "739201"), ("Bank", "Call 800-555-0134 if this was not you. Code: 739201", "739201"),
                ("22395", "Use 5521 to sign in. Order 88321 is on its way", "5521"), ("22395", "Your order 88321 shipped", None),
                ("Bank", "Your one-time passcode: 004512\nExpires 10:30 am", "004512"), ("Mom", "call me at 555-0134", None),
                ("Bank", "Do not share this code: 482913. We will never call you. Ref 5512345", "482913")):
            self.assertEqual(codes.find(body, title), want, body)

    def test_contacts(self):
        c = Contacts.parse("Row: 0 data2=2, data1=+1 555-010-0199, display_name=Smith, Ann\nRow: 1 data2=1, data1=5, display_name=NULL\n")
        self.assertEqual([(p.name, p.label) for p in c], [("Smith, Ann", "mobile")])
        self.assertEqual((dialable("+1 (555) x'; reboot #"), pretty("5550100199")), ("+1555#", "(555) 010-0199"))

    def test_links(self):
        self.assertEqual(files.web_url("look: https://example.com/a?b=1."), "https://example.com/a?b=1")
        for t in ("javascript:alert(1)", "file:///etc/passwd", "just text"):
            self.assertIsNone(files.web_url(t))

    def test_quoting_and_names(self):
        self.assertEqual(base.quote("it's; $(x)"), "'it'\\''s; $(x)'")
        with tempfile.TemporaryDirectory() as d:
            Path(d, "a.txt").touch()
            self.assertEqual(base.unique_path(d, "a.txt").name, "a 2.txt")
            self.assertEqual(base.unique_path(d, "../../.bashrc").parent, Path(d))


class Messages(unittest.TestCase):
    """Byte for byte what scrcpy 5.1's server reads."""

    def test_touch(self):
        m = session.m_touch(session.DOWN, 100, 200, 1080, 2400)
        self.assertEqual(m.hex(), "0200fffffffffffffffe00000064000000c804380960ffff0000000000000000")

    def test_others(self):
        self.assertEqual(session.m_text("hé").hex(), "010000000368c3a9")
        self.assertEqual(session.m_resize(800, 600).hex(), "1503200258")
        self.assertEqual(session.m_set_clipboard(1, "a", True).hex(), "09" + "00" * 7 + "01" + "01" + "00000001" + "61")
        self.assertLessEqual(len(session.m_text("é" * 400)), 305)


class Crypto(unittest.TestCase):
    def test_bluetooth_link(self):
        """The handshake and frames, against a phone written from companion/BleLink.java's side."""
        secret, (a, b) = os.urandom(32), socket.socketpair()
        got = {}

        def phone():
            hello = tunnel.read_exact(b, 23)
            got["tag"] = hello[:7] == b"PL2" + hmac.new(secret, b"portoid key tag v1", hashlib.sha256).digest()[:4]
            mc, pc = hello[7:], os.urandom(16)

            def key(l):
                return hmac.new(secret, b"portoid link v1 " + l + mc + pc, hashlib.sha256).digest()
            b.sendall(pc + key(b"phone")[:16])
            got["mac"] = tunnel.read_exact(b, 16) == key(b"mac")[:16]
            box = AESGCM(key(b"p2m")).encrypt(bytes(12), b'{"type":"battery","level":50}', None)
            b.sendall(struct.pack(">I", len(box)) + box)
            n = struct.unpack(">I", tunnel.read_exact(b, 4))[0]
            got["msg"] = json.loads(AESGCM(key(b"m2p")).decrypt(bytes(12), tunnel.read_exact(b, n), None))
        t = threading.Thread(target=phone)
        t.start()
        ch = ble.Channel(a, secret)
        ch.handshake()
        self.assertEqual(ch.receive()["level"], 50)
        ch.send({"cmd": "clip", "text64": "x" * 3000})
        t.join(5)
        self.assertTrue(got["mac"] and got["tag"])
        self.assertEqual(len(got["msg"]["text64"]), 3000)

    def test_wrong_phone(self):
        a, b = socket.socketpair()
        b.sendall(os.urandom(32))
        with self.assertRaises(ble.Closed):
            ble.Channel(a, os.urandom(32)).handshake()

    def test_tunnel(self):
        key, srv = os.urandom(32), socket.create_server(("127.0.0.1", 0))

        def phone():
            c, _ = srv.accept()
            hello = tunnel.read_exact(c, 20)
            mine = os.urandom(16)
            c.sendall(mine)

            def k(way):
                return hmac.new(key, b"portoid tunnel v1 " + way + hello[4:] + mine, hashlib.sha256).digest()
            st = tunnel.Stream(c, k(b"p2m"), k(b"m2p"))
            st.write(b"ok" if st.read() == b"awake 5" else b"no")
            st.write(st.read()[::-1])
        threading.Thread(target=phone, daemon=True).start()
        import base64
        st = tunnel.Tunnel(f"{srv.getsockname()[1]} 127.0.0.1 {base64.b64encode(key).decode()}").open("awake 5")
        st.write(b"abc")
        self.assertEqual(st.read(), b"cba")

    def test_wifi(self):
        s, n, iv = os.urandom(32), os.urandom(16), os.urandom(12)
        r = ble.wifi_request(s, n, iv, "Café", "wpa2", "secret!")
        k = hmac.new(s, b"portoid wifi v1", hashlib.sha256).digest()
        self.assertEqual(AESGCM(k).decrypt(r[1:13], r[13:], b"W" + n), "Café\0wpa2\0secret!".encode())


class BluetoothKey(unittest.TestCase):
    def test_sent_once_and_never_on_a_command_line(self):
        from unittest import mock
        kept, lines, inputs, running = {}, [], [], [True]

        def adb(serial, *args, input=None, **kw):
            lines.append(" ".join(args))
            if input:
                inputs.append(input)
                return base.Result(0, 'Broadcast completed: result=1, data="ZW5hYmxlZA=="', "")
            return base.Result(0, "ServiceRecord{1}" if running[0] and "dumpsys" in args[-1] else "", "")

        def keep(account, value, label):
            kept[account] = value
            return True
        link = ble.Link(mock.MagicMock())
        with mock.patch.object(base, "adb", adb), mock.patch.object(ble, "main"), mock.patch.object(ble, "secret_get", kept.get), \
                mock.patch.object(ble, "secret_set", keep), mock.patch.object(ble, "secret_clear", lambda a: kept.pop(a, None)):
            base.prefs["bluetoothPhones"] = []
            link._setup("s", "phone")
            self.assertEqual(len(inputs), 1)
            self.assertIn(kept["bluetooth"], inputs[0])
            link._setup("s", "phone")
            self.assertEqual(len(inputs), 1)   # it has the key
            running[0] = False
            link._setup("s", "phone")
            self.assertEqual(len(inputs), 2)   # the phone app was set up afresh
            link._setup("s", "another")
            self.assertEqual(len(inputs), 3)
            self.assertNotIn(kept["bluetooth"], "".join(lines))
            link._forget("s", "phone")
            self.assertEqual((kept, base.prefs["bluetoothPhones"]), ({}, []))


class WalkAway(unittest.TestCase):
    def setUp(self):
        self.now, self.slept, self.locks = 1000.0, 0.0, []
        base.prefs.data = {"walkAwayThreshold": -75, "walkAwayDelay": 8}
        self.w = ble.WalkAway(None, lock=lambda: self.locks.append(self.now), clock=lambda: self.now, slept=lambda: self.slept)

    def run_for(self, secs, signal=None):
        for _ in range(secs):
            self.now += 1
            if signal:
                self.w.heard(signal)
            self.w.evaluate()

    def test_locks_once_when_it_leaves(self):
        self.run_for(10, -50)
        self.run_for(40, -90)
        self.assertEqual(len(self.locks), 1)

    def test_locks_when_it_goes_quiet(self):
        self.run_for(10, -50)
        self.run_for(40)
        self.assertEqual(self.locks, [])
        self.run_for(10)
        self.assertEqual(len(self.locks), 1)

    def test_fading_then_quiet_does_not_wait_longer(self):
        self.run_for(10, -50)
        self.run_for(7, -90)
        self.run_for(15)
        self.assertEqual(len(self.locks), 1)

    def test_a_dropped_link_that_comes_back_does_not_lock(self):
        self.run_for(10, -50)
        self.run_for(35)
        self.run_for(60, -50)
        self.assertEqual(self.locks, [])

    def test_waking_up_does_not_lock(self):
        self.run_for(10, -50)
        self.slept += 75
        self.run_for(120)
        self.assertEqual(self.locks, [])
        self.run_for(10, -50)   # near again: ready again
        self.run_for(20, -90)
        self.assertEqual(len(self.locks), 1)

    def test_never_before_it_was_near(self):
        self.run_for(60)
        self.run_for(60, -90)
        self.assertEqual(self.locks, [])

    def test_a_dip_does_not_lock(self):
        self.run_for(10, -50)
        self.run_for(3, -95)
        self.run_for(20, -50)
        self.assertEqual(self.locks, [])

    def test_unlocking_without_the_phone_stays_unlocked(self):
        self.run_for(10, -50)
        self.w.screen(True)
        self.run_for(30)
        self.w.screen(False)
        self.run_for(60)
        self.assertEqual(self.locks, [])


class Files(unittest.TestCase):
    def path(self, url):
        h = dav.Handler.__new__(dav.Handler)
        h.server = type("S", (), {"token": "tok"})
        return h._path(url)

    def test_paths_stay_inside(self):
        self.assertEqual(self.path("/tok/DCIM/a%20b.jpg"), "/sdcard/DCIM/a b.jpg")
        self.assertEqual(self.path("http://x.localhost:1/tok/"), "/sdcard")
        for bad in ("/", "/nope/DCIM", "/tok/../data", "/tok/%2e%2e/data", "/tok/a/..%2f..", "/tok/a%00b"):
            self.assertIsNone(self.path(bad), bad)


class Thumbnails(unittest.TestCase):
    def test_what_gets_one_and_in_which_order(self):
        f, d = 0o100660, 0o40770
        rows = [("b.jpg", f, 9, 3), ("a.JPG", f, 9, 1), ("c.mp4", f, 9, 2), ("d.pdf", f, 9, 9), (".e.jpg", f, 9, 9), ("g.jpg", d, 9, 9), ("h.jpg", f, 0, 9)]
        self.assertEqual([r[0] for r in thumbs.wanted(rows)], ["b.jpg", "a.JPG", "c.mp4"])

    def test_where_a_copy_went(self):
        self.assertEqual(thumbs.copied_to("/x/gvfs-metadata/home", "/Pictures/a.jpg"), str(Path.home()) + "/Pictures/a.jpg")
        self.assertEqual(thumbs.copied_to("/x/gvfs-metadata/root", "/tmp/a.jpg"), "/tmp/a.jpg")
        self.assertIsNone(thumbs.copied_to("/x/gvfs-metadata/dav:host=a", "/a.jpg"))


class Resizing(unittest.TestCase):
    def test_an_app_display_is_never_capped(self):
        class App: package, name = "a.b", "A"
        class T: serial = "x"
        w = windows.Windows.__new__(windows.Windows)
        self.assertNotIn("--max-size", w._arguments(App, T, 330))
        self.assertIn("--max-size", w._arguments(windows.SCREEN, T, 330))
        self.assertIn("--max-size", w._arguments(windows.CAMERA, T, 330))

    def test_shape(self):
        self.assertTrue(session.same_shape(1984, 1752, 962, 850))
        self.assertFalse(session.same_shape(1600, 1600, 962, 850))


class Finding(unittest.TestCase):
    def test_a_dead_connection_is_dropped(self):
        """After a sleep adb still lists the phone, by name or address, but nothing answers there."""
        from unittest import mock
        for serial, dropped in (("adb-X-y._adb-tls-connect._tcp", True), ("10.0.0.2:5555", True), ("USB123", False)):
            calls = []

            def adb(_s, *a, **_k):
                calls.append(a)
                return base.Result(0, f"List\n{serial} device model:M device:d\n" if a[0] == "devices" else "", "")
            with mock.patch.object(device, "adb", adb), mock.patch.object(device, "sh", lambda *a, **k: base.Result(-2, "", "")), \
                    mock.patch.object(base, "ADB", "adb"), self.assertRaises(device.Problem):
                device.find()
            self.assertEqual(("disconnect", serial) in calls, dropped, serial)


class Pin(unittest.TestCase):
    def test_only_into_the_phones_own_prompt(self):
        """Run the phone script in sh with a fake phone: the PIN is typed only when the phone app says it may."""
        import subprocess
        for answer, needs, locked, typed in (("b2s=", True, 0, 1), ("b2Zm", True, 1, 0), ("b2Zm", False, 1, 1), ("b2Zm", False, 0, 0),
                                             ("bm8=", False, 1, 0), (None, True, 1, 0), (None, False, 1, 1)):
            fake = (f"am() {{ echo 'Broadcast completed: result=1{f', data=\"{answer}\"' if answer else ''}'; }}\n"
                    "input() { echo \"input $*\"; }\n" f"dumpsys() {{ echo isKeyguardShowing={'true' if locked else 'false'}; }}\n")
            out = subprocess.run(["sh"], input=fake + unlock.guarded("1234", needs), capture_output=True, text=True).stdout
            self.assertEqual("text 1234" in out, bool(typed), (answer, needs, locked, out))


if __name__ == "__main__":
    unittest.main()
