"""The two clipboards kept in step (text). Wayland only shows the clipboard to the focused window, so this runs
as a small X11 process of its own: XWayland's clipboard mirrors the desktop's, without needing a window.

Commands on stdin: "set <base64>", "set-private <base64>" (not sent to the phone)."""
import argparse
import base64
import os
import subprocess
import sys
import threading
import time
from pathlib import Path

from .base import LOGS, bg, prefs

# What password managers and Portoid put there marked secret, or not meant to be kept.
SECRET = "x-kde-passwordManagerHint"


class Clipboard:
    """The launcher's side: keeps the process running."""

    def __init__(self, hub):
        self.hub, self._p, self._serial, self._started, self._fails, self._retry = hub, None, None, 0.0, 0, 0.0

    def update(self):
        t = self.hub.phone
        want = t.serial if t and not t.is_tunnel and prefs["shareClipboard"] else ""
        now = time.monotonic()
        if self._p and self._p.poll() is None and self._serial == want:
            return
        if self._p and self._p.poll() is not None and self._serial == want:
            self._fails = self._fails + 1 if now - self._started < 10 else 0
            self._retry, self._p = now + min(300, 20 * self._fails), None
        if now < self._retry:
            return
        self.stop()
        self._start(want)

    def _start(self, serial):
        env = {**os.environ, "GDK_BACKEND": "x11", "PYTHONPATH": str(Path(__file__).parents[1])}
        with open(LOGS / "clipboard.log", "w") as f:
            self._p = subprocess.Popen([sys.executable, "-m", "portoid", "clipboard", "--serial", serial], env=env,
                                       stdin=subprocess.PIPE, stdout=f, stderr=f)
        self._serial, self._started = serial, time.monotonic()

    def set(self, text, private=False):
        if not self._p or self._p.poll() is not None:
            self._start("")
        try:
            self._p.stdin.write(f"set{'-private' if private else ''} {base64.b64encode(text.encode()).decode()}\n".encode())
            self._p.stdin.flush()
        except OSError:
            pass

    def stop(self):
        if self._p and self._p.poll() is None:
            self._p.terminate()
            bg(self._p.wait)
        self._p = None


def run(argv):
    a = argparse.ArgumentParser(prog="portoid clipboard")
    a.add_argument("--serial", default="")
    serial = a.parse_args(argv).serial
    import gi
    gi.require_version("Gtk", "3.0")
    gi.require_version("Gdk", "3.0")
    from gi.repository import Gdk, GLib, Gtk

    from . import session as S
    note = S.note
    clip = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
    last, seq, sess = [None], [1], [None]

    def put(text):
        last[0] = text
        clip.set_text(text, -1)
        clip.store()
        return False

    def changed(*_):
        def targets(c, atoms, _n=None):
            names = [x.name() for x in atoms or []]
            if SECRET in names:
                return note("[clipboard] skipped a password")
            if any(n in names for n in ("UTF8_STRING", "text/plain;charset=utf-8", "STRING", "text/plain")):
                c.request_text(got)
        clip.request_targets(targets)

    def got(_c, text, *_):
        if not text or text == last[0]:
            return
        last[0] = text
        if sess[0]:
            seq[0] += 1
            sess[0].send(S.m_set_clipboard(seq[0], text, False))
            note(f"[clipboard] computer → phone ({len(text)} chars)")

    def commands():
        for line in sys.stdin:
            word, _, b = line.strip().partition(" ")
            text = base64.b64decode(b).decode()
            if word == "set-private":
                GLib.idle_add(put, text)
            elif word == "set":
                GLib.idle_add(clip.set_text, text, -1)
        GLib.idle_add(Gtk.main_quit)

    def phone():
        s = S.ServerSession(S.Options(serial=serial, video=False))
        try:
            s.start()
        except S.SessionError as e:
            note(f"ERROR: {e}")
            os._exit(1)
        sess[0] = s
        note("[clipboard] ready")

        def arrived(text):
            if text != last[0]:
                GLib.idle_add(put, text)
                note(f"[clipboard] phone → computer ({len(text)} chars)")
        S.read_messages(s.control, arrived)
        note("[clipboard] phone closed the connection")
        s.stop()
        os._exit(0)

    def stop(*_):
        if sess[0]:
            sess[0].stop()
        Gtk.main_quit()
        return False

    import signal
    # What's there already isn't news: only what's copied from now on goes to the phone.
    last[0] = clip.wait_for_text()
    clip.connect("owner-change", changed)
    for sig in (signal.SIGTERM, signal.SIGINT):
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, sig, stop)
    threading.Thread(target=commands, daemon=True).start()
    if serial:
        threading.Thread(target=phone, daemon=True).start()
    Gtk.main()
    return 0
