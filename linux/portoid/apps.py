"""The phone's apps: their names, icons, shortcuts, how often they're used, and their desktop entries."""
import base64
import json
import math
import re
import shlex
import sys
import threading
import time
from dataclasses import asdict, dataclass
from pathlib import Path

from gi.repository import GLib

from .base import APP_ID, CACHE, SERVER, adb, log, prefs, quote, sh
from .session import ServerSession, Options, push_helper
from .base import HELPER

ICONS = Path(__file__).parent / "icons/hicolor"
ENTRIES = Path(GLib.get_user_data_dir()) / "applications"
VALID = re.compile(r"[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+")


@dataclass(frozen=True)
class App:
    name: str
    package: str
    system: bool = False


SCREEN = App("Phone screen", "portoid.mirror")
CAMERA = App("Phone camera", "portoid.camera")
SPECIAL = {a.package: a for a in (SCREEN, CAMERA)}


def parse_apps(text):
    """Lines look like ` * Settings      com.android.settings` (`*` system, `-` user)."""
    apps = {}
    for line in text.splitlines():
        m = re.match(r"\s*([*-]) (.*?)\s+(\S+)\s*$", line)
        if m and VALID.fullmatch(m[3]):
            apps.setdefault(m[3], App(m[2].strip() or m[3], m[3], m[1] == "*"))
    return sorted(apps.values(), key=lambda a: a.name.casefold())


class Catalog:
    def __init__(self):
        self.apps, self.key, self.minutes, self.home = [], "", {}, set()
        self.shortcuts = {}
        self._usage_at = self._short_at = 0
        self._icon_lock = threading.Lock()

    def by_package(self, pkg):
        return SPECIAL.get(pkg) or next((a for a in self.apps if a.package == pkg), None)

    def name(self, pkg):
        a = self.by_package(pkg)
        return a.name if a else pkg

    def _file(self, key):
        return CACHE / f"apps-{re.sub(r'[^A-Za-z0-9]+', '_', key)}.json"

    def use(self, key):
        """The list saved for this phone, at once."""
        if key == self.key:
            return
        self.key, self.apps = key, []
        try:
            self.apps = [App(**a) for a in json.loads(self._file(key).read_text())]
        except (OSError, ValueError, TypeError):
            pass

    def refresh(self, serial):
        """Blocking: the phone's list, fresh."""
        jar = ServerSession(Options()).jar
        cmd = f"CLASSPATH={jar} app_process / com.genymobile.scrcpy.Server 5.1 list_apps=true log_level=info"
        apps = parse_apps(sh(serial, cmd, timeout=60).out)
        if not apps:
            adb(serial, "push", SERVER, jar, timeout=60)
            apps = parse_apps(sh(serial, cmd, timeout=60).out)
        if apps:
            self.apps = apps
            self._file(self.key).write_text(json.dumps([asdict(a) for a in apps]))
        return bool(apps)

    # ---- Frequent

    def refresh_usage(self, serial):
        """This week's minutes on the phone itself; at most every 15 minutes."""
        if self._usage_at and time.monotonic() - self._usage_at < 900:
            return
        self._usage_at = time.monotonic()
        out = sh(serial, "dumpsys usagestats | sed -n '/In-memory weekly stats/,/In-memory monthly stats/p' "
                         "| grep -o 'package=[^ ]* totalTimeUsed=\"[0-9:]*\"' | sort -u", timeout=20).out
        minutes = {}
        for pkg, t in re.findall(r'package=(\S+) totalTimeUsed="([\d:]+)"', out):
            secs = 0
            for part in t.split(":"):
                secs = secs * 60 + int(part or 0)
            minutes[pkg] = max(minutes.get(pkg, 0), secs / 60)
        self.minutes = minutes or self.minutes
        home = sh(serial, "cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.HOME").out
        self.home = {l.strip().split("/")[0] for l in home.splitlines() if "/" in l}

    def score(self, pkg):
        """Each opening here counts like 10 minutes on the phone, halving in weight every week."""
        now = time.time()
        return 10 * sum(math.pow(.5, (now - t) / 604800) for t in prefs["launches"].get(pkg, [])) + self.minutes.get(pkg, 0)

    def record(self, pkg):
        l = prefs["launches"]
        l[pkg] = [*l.get(pkg, []), time.time()][-30:]
        prefs["launches"] = l

    def frequent(self, n=8):
        pinned = prefs["pinned"]
        a = [(self.score(a.package), a) for a in self.apps if a.package not in pinned and a.package not in self.home]
        return [x for s, x in sorted(a, key=lambda p: -p[0]) if s >= 1][:n]

    def visible(self):
        return [a for a in self.apps if prefs["showSystemApps"] or not a.system or a.package in prefs["pinned"] or self.score(a.package) >= 1]

    # ---- Icons

    def icon(self, pkg):
        """A PNG file, or None if it isn't here yet."""
        p = self._icons() / f"{pkg}.png"
        return p if p.exists() else None

    def _icons(self):
        d = CACHE / "icons" / re.sub(r"[^A-Za-z0-9]+", "_", self.key or "none")
        d.mkdir(parents=True, exist_ok=True)
        return d

    def fetch_icons(self, serial, on_some, force=False):
        """Blocking. In batches, so they appear as they arrive."""
        if not self._icon_lock.acquire(blocking=False):
            return
        try:
            d = self._icons()
            want = [a.package for a in self.apps if force or not (d / f"{a.package}.png").exists()]
            if not want or not push_helper(serial):
                return
            remote = "/data/local/tmp/portoid-linux-icons"
            for i in range(0, len(want), 40):
                r = sh(serial, f"rm -rf {remote}; CLASSPATH={HELPER} app_process / me.tinius.portoid.IconDump {remote} 256 "
                       + " ".join(want[i:i + 40]), timeout=120)
                if "ok " not in r.out:
                    log("errors", f"icons: {r.all[-200:]}")
                    return
                adb(serial, "pull", f"{remote}/.", d, timeout=120)
                on_some()
            sh(serial, f"rm -rf {remote}")
        finally:
            self._icon_lock.release()

    # ---- Shortcuts: what a long press on the icon shows on the phone

    def refresh_shortcuts(self, serial):
        if self._short_at and time.monotonic() - self._short_at < 300:
            return
        self._short_at = time.monotonic()
        if not push_helper(serial):
            return
        found, pk = {}, [a.package for a in self.apps]
        for i in range(0, len(pk), 50):
            out = sh(serial, f"CLASSPATH={HELPER} app_process / me.tinius.portoid.Shortcuts list " + " ".join(pk[i:i + 50]), timeout=60).out
            for l in out.splitlines():
                f = l.split("\t")
                if len(f) >= 3:
                    found.setdefault(f[0], []).append((f[1], f[2]))
        self.shortcuts = found

    def start_shortcut(self, serial, pkg, sid, display):
        push_helper(serial)
        r = sh(serial, f"CLASSPATH={HELPER} app_process / me.tinius.portoid.Shortcuts start {quote(pkg)} {quote(sid)} {int(display)}", timeout=20)
        return "ok" in r.out

    # ---- Desktop entries: a window's name and icon in the dock come from the entry named after its app id

    def write_entry(self, app):
        icon = self.icon(app.package) or {SCREEN.package: ICONS / "symbolic/apps/portoid-phone-symbolic.svg", CAMERA.package: "camera-photo-symbolic"}.get(app.package, APP_ID)
        show = prefs["appsInGrid"] and app.package not in SPECIAL
        name = app.name.replace("\\", "").replace("\n", " ")
        text = (f"[Desktop Entry]\nType=Application\nName={name}\nComment=On your phone\nIcon={icon}\n"
                f"Exec={launcher_command()} open {app.package}\nStartupNotify=true\nCategories=X-Portoid;\n"
                f"Keywords=phone;android;\nNoDisplay={'false' if show else 'true'}\nX-Portoid=true\n")
        f = ENTRIES / f"{APP_ID}.app.{app.package}.desktop"
        try:
            if f.exists() and f.read_text() == text:
                return
            ENTRIES.mkdir(parents=True, exist_ok=True)
            f.write_text(text)
        except OSError as e:
            log("errors", f"desktop entry: {e}")

    def write_entries(self):
        keep = {f"{APP_ID}.app.{a.package}.desktop" for a in (*self.apps, *SPECIAL.values())}
        for a in (*self.visible(), *SPECIAL.values()):
            self.write_entry(a)
        for f in ENTRIES.glob(f"{APP_ID}.app.*.desktop"):   # uninstalled on the phone
            if self.apps and f.name not in keep:
                f.unlink(missing_ok=True)


def launcher_command():
    own = Path.home() / ".local/bin/portoid"
    if own.exists():
        return str(own)
    return f"env PYTHONPATH={shlex.quote(str(Path(__file__).parents[1]))} {sys.executable} -m portoid"
