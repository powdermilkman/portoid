"""Paths, settings, logs, secrets and running commands: what everything else stands on."""
import json
import os
import re
import shutil
import subprocess
import threading
import time
from pathlib import Path

import gi

gi.require_version("GLib", "2.0")
from gi.repository import GLib

APP_ID = "me.tinius.portoid"
COMPANION = "me.tinius.portoid.companion"
HELPER = "/data/local/tmp/portoid-linux-helper.jar"   # not the Mac's name: each keeps its own build

CONFIG = Path(GLib.get_user_config_dir()) / "portoid"
CACHE = Path(GLib.get_user_cache_dir()) / "portoid"
DATA = Path(GLib.get_user_data_dir()) / "portoid"
LOGS = Path(GLib.get_user_state_dir()) / "portoid"
PHONE = Path(os.environ.get("PORTOID_PHONE_DIR", DATA / "phone"))   # what's pushed to the phone
SERVER = PHONE / "scrcpy-server"
HELPER_JAR = PHONE / "icon-helper.jar"
APK = PHONE / "companion.apk"

for _d in (CONFIG, CACHE, DATA, LOGS):
    _d.mkdir(parents=True, exist_ok=True)


def log(name, msg):
    """One line in ~/.local/state/portoid/<name>.log; trimmed when it passes 2 MB."""
    f = LOGS / f"{name}.log"
    try:
        if f.exists() and f.stat().st_size > 2_000_000:
            f.write_bytes(f.read_bytes()[-500_000:])
        with open(f, "a") as h:
            h.write(f"{time.strftime('%F %T')} {msg}\n")
    except OSError:
        pass


# ---- Settings ---------------------------------------------------------------------------

DEFAULTS = {
    "preferredDevice": "", "lastAddress": "", "lastDeviceKey": "", "lastPhoneName": "", "lastDensity": 0,
    "pinned": [], "launches": {}, "barAbove": [], "showSystemApps": False,
    "flexDisplay": True, "underTitlebar": False, "decorations": False, "imeLocal": True, "keepAppOnClose": False,
    "smoothMotion": True, "quality": "balanced", "codec": "h264", "audioMode": "off",
    "forwardNotifications": True, "includeSilent": False, "copyCodes": False, "batteryAlerts": True,
    "shareClipboard": True, "showRecent": True, "phoneMediaKeys": True, "callsHere": True, "callAudioHere": True,
    "companion": True, "startAtLogin": False, "hotkey": False, "unlockOnRequest": True, "filesInSidebar": True, "appsInGrid": False,
    "barBattery": True, "mounts": {},
    "bluetoothPhones": [],   # phones that have this computer's key
    "bluetooth": False, "walkAwayLock": False, "walkAwayThreshold": -75, "walkAwayDelay": 8,
    "cameraFollow": "turn", "cameraRotation": {}, "windowSizes": {},
}

QUALITY = {   # label, longest side of the video, bit rate
    "low": ("Light on the phone", 960, 2_000_000),
    "balanced": ("Balanced", 1600, 6_000_000),
    "high": ("Sharp", 0, 12_000_000),
}


class Prefs:
    """settings.json. Several processes (launcher, windows) write it: each save merges its own keys."""

    def __init__(self):
        self.path = CONFIG / "settings.json"
        self._lock = threading.Lock()
        self.changed = []   # callbacks(key)
        self.data = self._read()

    def _read(self):
        try:
            return json.loads(self.path.read_text())
        except (OSError, ValueError):
            return {}

    def __getitem__(self, k):
        v = self.data.get(k, DEFAULTS[k])
        return type(v)(v) if isinstance(v, (list, dict)) else v

    def __setitem__(self, k, v):
        with self._lock:
            if self.data.get(k, DEFAULTS[k]) == v:
                return
            fresh = self._read()
            fresh[k] = v
            tmp = self.path.with_name(f".settings.{os.getpid()}")
            tmp.touch(0o600)   # it holds the address of the phone's mount (see dav.py)
            tmp.write_text(json.dumps(fresh, indent=1, sort_keys=True))
            os.replace(tmp, self.path)
            self.data = fresh
        for f in list(self.changed):
            f(k)


prefs = Prefs()


# ---- Threads ----------------------------------------------------------------------------

def main(fn, *args):
    """Run on the GTK main loop."""
    def once():
        fn(*args)
        return GLib.SOURCE_REMOVE
    GLib.idle_add(once)


def bg(fn, *args, done=None):
    """Run off the main loop; `done(result)` back on it. Errors go to the log, with None for `done`."""
    def work():
        r = None
        try:
            r = fn(*args)
        except Exception as e:   # noqa: BLE001 - a background job must not die silently
            log("errors", f"{getattr(fn, '__qualname__', fn)}: {type(e).__name__}: {e}")
        if done:
            main(done, r)
    t = threading.Thread(target=work, daemon=True)
    t.start()
    return t


# ---- Commands ---------------------------------------------------------------------------

def _find_adb():
    own = DATA / "bin" / "adb"
    return os.environ.get("ADB") or shutil.which("adb") or (str(own) if own.exists() else None)


ADB = _find_adb()


class Result:
    def __init__(self, status, out, err=""):
        self.status, self.out, self.err = status, out, err
        self.ok = status == 0
        self.all = (out + err).strip()


def run(args, timeout=15, input=None, stdin=None):
    """A finished command's Result (never raises). `input` goes to its stdin: secrets go there, not in args."""
    try:
        kw = {"stdin": stdin} if stdin else ({"input": input.encode()} if input is not None else {"stdin": subprocess.DEVNULL})
        p = subprocess.run([str(a) for a in args], capture_output=True, timeout=timeout, **kw)
        return Result(p.returncode, p.stdout.decode(errors="replace"), p.stderr.decode(errors="replace"))
    except subprocess.TimeoutExpired as e:
        return Result(-2, (e.stdout or b"").decode(errors="replace"), "timed out")
    except OSError as e:
        return Result(-1, "", str(e))


def adb(serial, *args, timeout=15, **kw):
    if not ADB:
        return Result(-1, "", "adb not found")
    return run([ADB, *(["-s", serial] if serial else []), *args], timeout, **kw)


def sh(serial, cmd, timeout=15, **kw):
    """One shell command line on the phone."""
    return adb(serial, "shell", cmd, timeout=timeout, **kw)


def quote(s):
    """One word for the phone's shell, whatever it contains."""
    return "'" + s.replace("'", "'\\''") + "'"


def companion(serial, extras, timeout=15):
    """A command to the phone app over adb: (ok, text), or None if it didn't answer. It goes to the shell's stdin:
    adbd writes command lines to the phone's log, and these hold keys, copied text and replies."""
    import base64
    words = ["am", "broadcast", "-n", f"{COMPANION}/.Command", *extras]
    r = sh(serial, 'eval "$(cat)"', timeout=timeout, input=" ".join(quote(str(w)) for w in words))
    line = next((l for l in reversed(r.out.splitlines()) if "Broadcast completed" in l), None)
    if line is None:
        return None
    m = re.search(r'data="([^"]*)"', line)
    try:
        text = base64.b64decode(m[1]).decode(errors="replace") if m else ""
    except ValueError:
        text = ""
    return "result=1" in line, text


# ---- Secrets (GNOME Keyring / KWallet, over the Secret Service) --------------------------

def _schema():
    gi.require_version("Secret", "1")
    from gi.repository import Secret
    return Secret, Secret.Schema.new(APP_ID, Secret.SchemaFlags.NONE, {"account": Secret.SchemaAttributeType.STRING})


def computer_id():
    """This user on this computer, to the phone app. Made from the machine's id, which itself stays here."""
    import hashlib
    import hmac
    key = Path("/etc/machine-id").read_text().strip().encode()
    return hmac.digest(key, f"portoid computer v1 {os.getuid()}".encode(), hashlib.sha256).hex()[:32]


def secret_get(account):
    try:
        S, schema = _schema()
        return S.password_lookup_sync(schema, {"account": account}, None)
    except GLib.Error as e:
        log("errors", f"keyring: {e.message}")
        return None


def secret_set(account, value, label):
    try:
        S, schema = _schema()
        return S.password_store_sync(schema, {"account": account}, S.COLLECTION_DEFAULT, f"Portoid: {label}", value, None)
    except GLib.Error as e:
        log("errors", f"keyring: {e.message}")
        return False


def secret_clear(account):
    try:
        S, schema = _schema()
        S.password_clear_sync(schema, {"account": account}, None)
    except GLib.Error:
        pass


def unique_path(folder, name):
    """folder/name, or "name 2", "name 3"… if it's taken. Names from the phone can't leave the folder."""
    name = name.replace("/", "_").replace("\0", "")
    if not name or name.startswith("."):
        name = "shared" + name
    p = Path(folder) / name
    i = 2
    while p.exists():
        p = Path(folder) / f"{Path(name).stem} {i}{Path(name).suffix}"
        i += 1
    return p


def downloads():
    d = GLib.get_user_special_dir(GLib.UserDirectory.DIRECTORY_DOWNLOAD) or str(Path.home() / "Downloads")
    Path(d).mkdir(parents=True, exist_ok=True)
    return Path(d)


def snapshot(window, path):
    """Testing: what a window shows, as a PNG."""
    gi.require_version("Gtk", "4.0")
    from gi.repository import Graphene, Gtk
    w, h = window.get_width(), window.get_height()
    snap = Gtk.Snapshot()
    Gtk.WidgetPaintable.new(window).snapshot(snap, w, h)
    window.get_native().get_renderer().render_texture(snap.to_node(), Graphene.Rect().init(0, 0, w, h)).save_to_png(path)
