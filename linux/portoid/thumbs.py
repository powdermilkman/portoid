"""Pictures instead of plain icons for photos and videos in the phone's folder in Files.

Files makes thumbnails for local files only, and would have to download each whole photo. So the phone makes them
(for videos it can't from a shell: ffmpeg does here, if installed, reading only the parts it needs), and each is attached to its file as a custom icon (GVfs metadata: kept on this computer, never written to the phone).
Two things follow from that:
- Files reads icons when it lists a folder and not again, so a folder's first listing waits a moment for them, and
  the usual photo folders are done ahead of time.
- GNOME copies a file's icon along with the file. Copies must not keep it, so it's taken off as soon as one gets it."""
import hashlib
import os
import secrets
import shutil
import stat as st
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import quote as urlquote

from gi.repository import Gio, GLib

from .base import CACHE, HELPER, adb, bg, log, run, sh
from .files import IMAGE, VIDEO
from .session import push_helper

ICON = "metadata::custom-icon"
FOLDERS = ("DCIM/Camera", "Pictures/Screenshots", "Pictures", "Download")   # done ahead, the newest of each
AHEAD, MOST, BATCH, HOLD = 300, 2000, 24, 5.0
KEEP_DAYS = 90
FFMPEG = shutil.which("ffmpeg")


def wanted(rows):
    """The photos and videos of a folder's entries (name, mode, size, mtime), in the order to make them. Files may
    sort by name or date, either way round, so: from the newest and from the first name, in turn."""
    pics = [r for r in rows if st.S_ISREG(r[1]) and r[2] and not r[0].startswith(".") and "\n" not in r[0]
            and r[0].rpartition(".")[2].lower() in IMAGE | VIDEO]
    new, named = sorted(pics, key=lambda r: -r[3]), sorted(pics, key=lambda r: r[0].casefold())
    return list(dict.fromkeys(r for pair in zip(new, named) for r in pair))


def is_video(r):
    return r[0].rpartition(".")[2].lower() in VIDEO


def copied_to(tree, path):
    """The local file GVfs' signal is about, from its metadata tree's name; None for one on another mount."""
    tree = os.path.basename(tree)
    if tree in ("home", "root"):
        return (str(Path.home()) if tree == "home" else "") + path
    if tree.startswith("uuid-"):   # another disk
        top = run(["findmnt", "-rnfo", "TARGET", f"UUID={tree[5:]}"]).out.strip()
        return top.rstrip("/") + path if top else None
    return None


class Thumbs:
    """For one mount. `uri` is its address, ending in "/"."""

    def __init__(self, serial, uri, root, listing, folder="mounted"):
        self.serial, self.uri, self.root, self._list = serial, uri, root, listing
        self.dir = CACHE / folder
        self.dir.mkdir(parents=True, exist_ok=True)
        self._set, self._failed, self._held = {}, set(), {}
        self._looking, self._turn, self._visit = threading.Lock(), threading.Lock(), 0
        self._stopped = False
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION)
        self._sub = self.bus.signal_subscribe(None, "org.gtk.vfs.Metadata", "AttributeChanged", None, None,
                                              Gio.DBusSignalFlags.NONE, lambda *a: self._copied(*a[5].unpack()))

    def stop(self):
        self._stopped = True
        self.bus.signal_unsubscribe(self._sub)

    # ---- Making them

    def _file(self, folder, r):
        return self.dir / (hashlib.sha256(f"{folder}/{r[0]}|{r[2]}|{r[3]}".encode(errors="surrogateescape")).hexdigest()[:32] + ".jpg")

    def _attach(self, folder, r, thumb):
        path = f"{folder}/{r[0]}"
        if self._set.get(path) == thumb.name:
            return
        f = Gio.File.new_for_uri(self._address(path))
        try:
            f.set_attribute_string(ICON, thumb.as_uri(), Gio.FileQueryInfoFlags.NONE, None)
            self._set[path] = thumb.name
            os.utime(thumb)   # in use: see prune
        except (GLib.Error, OSError) as e:
            log("files", f"thumbnail not attached: {getattr(e, 'message', e)}")

    def _detach(self, folder, r):
        path = f"{folder}/{r[0]}"
        self._set.pop(path, None)
        try:
            Gio.File.new_for_uri(self._address(path)).set_attribute(ICON, Gio.FileAttributeType.INVALID, None, Gio.FileQueryInfoFlags.NONE, None)
        except (GLib.Error, TypeError) as e:
            log("files", f"old thumbnail not taken off: {getattr(e, 'message', e)}")

    def _make(self, folder, rows, at_once=1):
        """Blocking. A few KB each cross Wi-Fi."""
        need = [(f.stem, r) for r in rows if (f := self._file(folder, r)).name not in self._failed and not f.exists()]
        if need:
            if self._stopped or not push_helper(self.serial):
                return
            with ThreadPoolExecutor(at_once) as pool:
                photos = [n for n in need if not is_video(n[1])]
                list(pool.map(lambda part: self._fetch(folder, part), [photos[i::at_once] for i in range(min(at_once, len(photos)))]))
                list(pool.map(lambda n: self._frame(folder, *n), [n for n in need if is_video(n[1])]))
        for r in rows:
            if (f := self._file(folder, r)).exists():
                self._attach(folder, r, f)

    def _address(self, path):
        return self.uri + urlquote(path[len(self.root) + 1:], errors="surrogateescape")

    def _frame(self, folder, key, r):
        """A video's first frame. The mount's address goes to ffmpeg's stdin, as arguments are for everyone to see."""
        if self._stopped or not FFMPEG:
            return
        part = self.dir / f"part-{secrets.token_hex(6)}.jpg.tmp"
        url = "http" + self._address(f"{folder}/{r[0]}").removeprefix("dav").replace("'", "%27")
        p = run([FFMPEG, "-v", "error", "-y", "-f", "concat", "-safe", "0", "-protocol_whitelist", "pipe,fd,http,tcp", "-i", "pipe:0",
                 "-frames:v", "1", "-vf", "scale=256:256:force_original_aspect_ratio=decrease", "-f", "mjpeg", part], timeout=30, input=f"file '{url}'\n")
        try:
            if p.ok and part.stat().st_size:
                os.replace(part, self.dir / f"{key}.jpg")
                self._attach(folder, r, self.dir / f"{key}.jpg")
            elif not self._stopped:
                self._failed.add(f"{key}.jpg")
        except OSError:
            pass
        finally:
            part.unlink(missing_ok=True)

    def _fetch(self, folder, need):
        name = f"part-{secrets.token_hex(6)}"
        # Both ends use a folder of its own: a half-copied picture must never be taken for a whole one.
        remote, part = f"/data/local/tmp/portoid-linux-{name}", self.dir / name
        try:
            said = sh(self.serial, f"CLASSPATH={HELPER} app_process / me.tinius.portoid.Thumbs {remote} 256", timeout=60,
                      input="".join(f"{k}|{folder}/{r[0]}\n" for k, r in need)).out
            adb(self.serial, "pull", remote, part, timeout=60)
            for k, r in need:
                try:
                    os.replace(part / f"{k}.jpg", self.dir / f"{k}.jpg")
                    self._attach(folder, r, self.dir / f"{k}.jpg")
                except OSError:
                    if f"fail {k} " in said:   # not a picture the phone can read; anything else is worth another try
                        self._failed.add(f"{k}.jpg")
        finally:
            sh(self.serial, f"rm -rf {remote}", timeout=5)
            shutil.rmtree(part, ignore_errors=True)

    def listed(self, folder, rows):
        """Someone is looking at this folder. Returns once its first thumbnails are attached, or after HOLD seconds."""
        rows = wanted(rows)[:MOST]
        ready = {r for r in rows if self._file(folder, r).exists()}
        for r in ready:
            self._attach(folder, r, self._file(folder, r))
        rest = sorted((r for r in rows if r not in ready and self._file(folder, r).name not in self._failed), key=is_video)   # videos last
        if not rest:
            return
        for r in rest:   # one left from before (the cache was cleared, the photo edited) would show as a blank page
            self._detach(folder, r)
        with self._turn:
            self._visit += 1
            mine, wait = self._visit, time.monotonic() - self._held.get(folder, -99) > 60
            self._held[folder] = time.monotonic()
        first = threading.Event()

        def work():
            with self._looking:   # one folder at a time: the last one opened, as the others stop
                try:
                    for i in range(0, len(rest), BATCH):
                        if self._stopped or self._visit != mine:
                            break
                        self._make(folder, rest[i:i + BATCH], at_once=3)
                        first.set()
                except OSError as e:
                    log("files", f"thumbnails: {e}")
            first.set()
        threading.Thread(target=work, daemon=True).start()
        if wait:
            first.wait(HOLD)

    def ahead(self):
        """Blocking. The usual folders, a few at a time, whenever no folder being looked at needs the phone."""
        self.prune()
        for name in FOLDERS:
            folder = f"{self.root}/{name}"
            try:
                rows = wanted(sorted(self._list(self.serial, folder), key=lambda r: -r[3])[:AHEAD])
                for i in range(0, len(rows), 8):
                    with self._looking:
                        pass
                    if self._stopped:
                        return
                    self._make(folder, rows[i:i + 8])
            except OSError:   # no such folder, or the phone went
                continue

    def prune(self):
        for f in self.dir.glob("*.jpg"):
            if time.time() - f.stat().st_mtime > KEEP_DAYS * 86400:
                f.unlink(missing_ok=True)

    # ---- Taking them off copies

    def _copied(self, tree, path):
        if not os.path.basename(tree).startswith(("home", "root", "uuid-")):
            return   # our own, on the phone's mount

        def clean():
            p = copied_to(tree, path)
            if not p:
                return
            f = Gio.File.new_for_path(p)
            try:
                icon = f.query_info(ICON, Gio.FileQueryInfoFlags.NONE, None).get_attribute_string(ICON)
                if icon and icon.startswith(self.dir.as_uri() + "/"):
                    f.set_attribute(ICON, Gio.FileAttributeType.INVALID, None, Gio.FileQueryInfoFlags.NONE, None)
            except (GLib.Error, TypeError) as e:
                if isinstance(e, GLib.Error) and e.matches(Gio.io_error_quark(), Gio.IOErrorEnum.NOT_FOUND):
                    return   # a temporary file, already gone
                log("files", f"icon left on a copy: {getattr(e, 'message', e)}")
        bg(clean)
