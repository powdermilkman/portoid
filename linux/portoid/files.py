"""Files and links both ways: the phone's recent photos and downloads, what's shared from the phone, and sending
to the phone."""
import hashlib
import re
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import quote as urlquote
from urllib.parse import urlsplit

from gi.repository import Gio, GLib

from .base import CACHE, HELPER, adb, bg, downloads, log, main, prefs, quote, sh, unique_path
from .session import push_helper
from .unlock import is_locked

IMAGE = {"jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "dng"}
VIDEO = {"mp4", "mov", "mkv", "webm", "3gp"}
FOLDERS = " ".join("/sdcard/" + d for d in ("DCIM", "Pictures", "Download", "Movies", "Documents"))
AHEAD = 25_000_000   # photos and small files are fetched ahead, so they can be dragged out as real files


@dataclass(frozen=True)
class PhoneFile:
    path: str
    modified: int
    size: int

    @property
    def name(self):
        return self.path.rsplit("/", 1)[1]

    @property
    def ext(self):
        return self.name.rsplit(".", 1)[-1].lower()

    @property
    def key(self):
        return hashlib.sha256(f"{self.path}|{self.modified}|{self.size}".encode()).hexdigest()[:20]


def web_url(text):
    """A web link, if the text is or contains one."""
    m = re.search(r"https?://[^\s<>\"]+", text, re.I)
    if m and urlsplit(m[0]).hostname:
        return m[0].rstrip(".,;:!?)]}'")
    return None


def reveal(path):
    """Shows the file in the file manager."""
    try:
        Gio.bus_get_sync(Gio.BusType.SESSION).call(
            "org.freedesktop.FileManager1", "/org/freedesktop/FileManager1", "org.freedesktop.FileManager1", "ShowItems",
            GLib.Variant("(ass)", ([Path(path).as_uri()], "")), None, Gio.DBusCallFlags.NONE, -1, None, None)
    except GLib.Error as e:
        log("errors", f"reveal: {e.message}")


class Files:
    def __init__(self, hub):
        self.hub, self.items, self.local = hub, [], {}
        self.root = CACHE / "recent"
        for d in ("thumbs", "files"):
            (self.root / d).mkdir(parents=True, exist_ok=True)
        self._at, self._lock, self._shared = -99.0, threading.Lock(), -99.0

    # ---- Recent on the phone

    def refresh(self, force=False):
        t = self.hub.phone
        if t and not t.is_tunnel and prefs["showRecent"] and (force or time.monotonic() - self._at > 15):
            self._at = time.monotonic()
            bg(self._refresh, t.serial)

    def _refresh(self, s):
        if not self._lock.acquire(blocking=False):
            return
        try:
            # The last 60 days, skipping hidden files and folders (.thumbnails, .pending-…).
            r = sh(s, f"find {FOLDERS} -name '.*' -prune -o -type f -mtime -60 -exec stat -c '%Y|%s|%n' {{}} + 2>/dev/null "
                      "| sort -rn | head -12", timeout=30)
            rows = [l.split("|", 2) for l in r.out.splitlines()]
            found = [PhoneFile(p[2], int(p[0]), int(p[1])) for p in rows if len(p) == 3 and p[0].isdigit()]
            if not found and not r.ok:
                return
            if found != self.items:
                self.items = found
                main(self.hub.changed, "files")
            self._thumbs(s, [f for f in found if f.ext in IMAGE | VIDEO and not self.thumb(f)])
            keep = {f.key for f in found}
            for d in ("thumbs", "files"):
                for p in (self.root / d).iterdir():
                    if p.stem not in keep:
                        if p.is_dir():
                            for x in p.iterdir():
                                x.unlink()
                            p.rmdir()
                        else:
                            p.unlink()
            for f in found:
                if f.size <= AHEAD:
                    self.fetch(s, f)
        finally:
            self._lock.release()

    def _thumbs(self, s, need):
        """Made on the phone, so only a few KB each cross Wi-Fi."""
        if not need or not push_helper(s):
            return
        remote = "/data/local/tmp/portoid-linux-thumbs"
        sh(s, f"rm -rf {remote}; CLASSPATH={HELPER} app_process / me.tinius.portoid.Thumbs {remote} 240", timeout=90,
           input="".join(f"{f.key}|{f.path}\n" for f in need))
        adb(s, "pull", f"{remote}/.", self.root / "thumbs", timeout=60)
        sh(s, f"rm -rf {remote}")
        main(self.hub.changed, "files")

    def thumb(self, f):
        p = self.root / "thumbs" / f"{f.key}.jpg"
        return p if p.exists() else None

    def fetch(self, s, f):
        """Blocking. The file's copy here, fetched once."""
        p = self.root / "files" / f.key / f.name.replace("/", "_")
        if not p.exists():
            p.parent.mkdir(exist_ok=True)
            part = p.with_name(".part")
            if not adb(s, "pull", "-a", f.path, part, timeout=600).ok or not part.exists():
                return None
            part.rename(p)
        self.local[f.key] = p
        return p

    def save(self, f, then_open=False):
        t = self.hub.phone
        if not t or t.is_tunnel:
            return

        def work():
            p = self.fetch(t.serial, f)
            if not p or then_open:
                return p
            dest = unique_path(downloads(), f.name)
            dest.write_bytes(p.read_bytes()) if f.size < 50_000_000 else __import__("shutil").copy2(p, dest)
            return dest

        def done(p):
            if not p:
                self.hub.say(f"Couldn’t copy {f.name} from the phone.")
            elif then_open:
                Gio.AppInfo.launch_default_for_uri(p.as_uri(), None)
            else:
                reveal(p)
        bg(work, done=done)

    # ---- Shared from the phone ("Open on computer" in its Share menu)

    def shared(self, e):
        kind = e.get("type")
        if kind in ("link", "text"):   # any app there can do this: one every few seconds at most
            if time.monotonic() - self._shared < 3:
                return
            self._shared = time.monotonic()
        if kind == "link" and urlsplit(e.get("url", "")).scheme.lower() in ("http", "https"):
            Gio.AppInfo.launch_default_for_uri(e["url"], None)
        elif kind == "text" and e.get("text"):
            self.hub.clipboard.set(e["text"])
            self.hub.desk.send("Copied from your phone", e["text"][:120])
        elif kind == "file":
            path, t = e.get("path", ""), self.hub.phone
            if path.startswith("/storage/emulated/0/Download/Portoid/") and ".." not in path and e.get("name") and t and not t.is_tunnel:
                bg(self._pull, t.serial, path, e["name"])

    def _pull(self, s, path, name):
        dest = unique_path(downloads(), name)
        r = adb(s, "pull", path, dest, timeout=600)
        if not r.ok or not dest.exists():
            return main(self.hub.desk.send, f"Couldn’t copy {name} from your phone", r.all[-200:])
        sh(s, f"rm -f {quote(path)}")   # the phone app's temporary copy, made for this
        main(self.hub.desk.send, "From your phone", dest.name, None, (), lambda _a: reveal(dest))

    # ---- To the phone

    def send(self, items):
        """Paths go to the phone's Download folder; a link opens there; other text goes on its clipboard."""
        paths = [Path(i) for i in items if Path(i).exists()]
        text = "" if paths else "\n".join(items).strip()
        bg(self._send_files if paths else self._send_text, paths or text)

    def _send_text(self, text):
        hub, t = self.hub, self.hub.phone
        if not text:
            return
        url = web_url(text)
        if url and t and not t.is_tunnel and "Awake" in sh(t.serial, "dumpsys power | grep -m1 mWakefulness=").out and not is_locked(t.serial):
            ok = sh(t.serial, f"am start -a android.intent.action.VIEW -d {quote(url)}").ok
        elif url:   # locked or asleep: a silent notification to tap
            r = hub.command("link", url=url)
            ok = bool(r and r[0])
        else:
            import base64
            r = hub.command("clip", text64=base64.b64encode(text.encode()).decode())
            ok = bool(r and r[0])
        if not ok:
            main(hub.desk.send, "Couldn’t send it", "Your phone isn’t connected, or didn’t answer.")
        elif not url:
            main(hub.desk.send, "Copied to your phone", text[:120])

    def _send_files(self, paths):
        t = self.hub.phone
        if not t or t.is_tunnel:
            return main(self.hub.desk.send, "Your phone isn’t connected", "Sending files needs Wireless debugging or USB.")
        taken = set(sh(t.serial, "ls -1a /sdcard/Download").out.splitlines())
        sent, failed, why = [], [], ""
        for p in paths:
            name, i = p.name if not p.name.startswith(".") else "shared" + p.name, 2
            while name in taken:
                name = f"{p.stem} {i}{p.suffix}"
                i += 1
            taken.add(name)
            r = adb(t.serial, "push", p, "/sdcard/Download/" + name, timeout=1800)
            if not r.ok:
                failed.append(p.name)
                why = why or r.all[-200:]
                continue
            sent.append(name)
            if p.is_file():
                sh(t.serial, "am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d "
                   + quote("file:///sdcard/Download/" + urlquote(name)))
        if sent:
            main(self.hub.desk.send, f"Sent {sent[0] if len(sent) == 1 else f'{len(sent)} files'} to {t.title}", "In Downloads on your phone.")
        if failed:
            main(self.hub.desk.send, f"Couldn’t send {failed[0] if len(failed) == 1 else f'{len(failed)} files'}", why)
