"""The open windows: one viewer process each."""
import os
import re
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

from gi.repository import Gdk

from . import unlock
from .apps import CAMERA, SCREEN
from .base import LOGS, QUALITY, bg, main, prefs, quote, sh
from .device import density


class Window:
    def __init__(self, app, serial, proc, audio):
        self.app, self.serial, self.proc, self.audio = app, serial, proc, audio
        self.display, self.error, self.started = None, "", time.monotonic()

    def tell(self, line):
        """To the window, on its stdin."""
        try:
            self.proc.stdin.write(line.encode() + b"\n")
            self.proc.stdin.flush()
        except (OSError, ValueError):
            pass


def activation_token(hub):
    """Lets another process of ours take the focus this one has (Wayland's rule): from the notification or
    desktop entry that was clicked, or from this process's own focused window."""
    if hub.desk.token:
        return hub.desk.token
    try:
        return Gdk.Display.get_default().get_app_launch_context().get_startup_notify_id(None, []) or ""
    except Exception:   # noqa: BLE001 - without one the window just asks for attention
        return ""


class Windows:
    def __init__(self, hub):
        self.hub, self.sessions, self._opening = hub, [], set()

    def find(self, pkg):
        return next((s for s in self.sessions if s.app.package == pkg), None)

    def open(self, app, restart=False, audio=False, move_task=0, then=None):
        """Opens the app, or brings its window forward. Unlocks first only when apps can't run yet, or for the
        phone's own screen, which would be black."""
        s, t = self.find(app.package), self.hub.phone
        if s and not restart:
            s.tell(f"focus {activation_token(self.hub)}")
            if then:
                self._when_shown(s, then)
            return
        if not t:
            self.hub.say("Your phone isn’t connected.")
            return
        if app.package in self._opening:
            return
        self._opening.add(app.package)
        token = activation_token(self.hub)
        if s:
            self.close(s)

        def prepare():
            if t.is_tunnel:
                line = self.hub.tunnel.request()
                return (density("tunnel"), line, None if line else f"Couldn’t reach the phone to open {app.name}.")
            why = None
            if app is SCREEN:
                if unlock.is_locked(t.serial):
                    why = unlock.unlock(t)
                else:
                    unlock.wake(t.serial)
            elif app is not CAMERA and unlock.needs_first_unlock(t.serial):
                why = unlock.unlock(t)
            return density(t.serial), None, why

        def ready(r):
            self._opening.discard(app.package)
            if not r or r[2] is not None:
                if r and r[2]:
                    self.hub.say(r[2])
                return
            w = self._start(app, t, r[0], r[1], token, restart, audio, move_task)
            if then:
                self._when_shown(w, then)
        bg(prepare, done=ready)

    def _arguments(self, app, t, dpi):
        label, size, rate = QUALITY.get(prefs["quality"], QUALITY["balanced"])
        a = ["--serial", t.serial, "--package", app.package, "--name", app.name, "--dpi", dpi,
             "--bitrate", rate, "--codec", prefs["codec"]]
        if app is SCREEN:
            a += ["--mode", "mirror"]
            if size:
                a += ["--max-size", size]
        elif app is CAMERA:
            a += ["--mode", "camera"]
            a += ["--max-size", min(size or 1920, 1920)]
        else:
            for on, flag in ((prefs["flexDisplay"], "--flex"), (prefs["keepAppOnClose"], "--keep"), (prefs["decorations"], "--decorations"),
                             (prefs["underTitlebar"] and app.package not in prefs["barAbove"], "--under-titlebar"),
                             (not prefs["imeLocal"], "--no-ime-local")):
                if on:
                    a.append(flag)
        # No --max-size for an app: its display is the window's size, and the phone would cut each side to the limit.
        if not prefs["smoothMotion"]:
            a.append("--no-smooth")
        return [str(x) for x in a]

    def _start(self, app, t, dpi, tunnel, token, restart, audio, move_task):
        mode = prefs["audioMode"]
        audio = app not in (SCREEN, CAMERA) and (audio or mode == "all" or (mode == "first" and not any(s.audio for s in self.sessions)))
        args = self._arguments(app, t, dpi) + ["--tunnel" if tunnel else "--can-tunnel"]
        args += (["--restart"] if restart else []) + (["--audio"] if audio else []) + (["--move-task", str(move_task)] if move_task else [])
        self.hub.catalog.write_entry(app)
        env = {**os.environ, "PYTHONPATH": str(Path(__file__).parents[1]), "PYTHONUNBUFFERED": "1"}
        if token:
            env["XDG_ACTIVATION_TOKEN"] = token
        p = subprocess.Popen([sys.executable, "-m", "portoid", "viewer", *args], env=env, start_new_session=True,
                             stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        s = Window(app, t.serial, p, audio)
        if tunnel:
            s.tell(f"tunnel {tunnel}")
        self.sessions.append(s)
        self.hub.catalog.record(app.package)
        threading.Thread(target=self._read, args=(s,), daemon=True).start()
        self.hub.changed("windows")
        return s

    def _read(self, s):
        with open(LOGS / f"{s.app.package}.log", "w") as f:
            for raw in s.proc.stderr:
                line = raw.decode(errors="replace").rstrip()
                f.write(line + "\n")
                f.flush()
                if m := re.search(r"New display: \S+ \(id=(\d+)\)", line):
                    s.display = int(m[1])
                elif m := re.match(r"\[handoff\] (\d+) (\S+)", line):
                    main(self._handoff, s, int(m[1]), m[2])
                elif line == "[tunnel] wanted":
                    s.tell(f"tunnel {self.hub.tunnel.request() or 'none'}")
                elif line.startswith("ERROR: "):
                    s.error = line[7:]
        s.proc.wait()
        main(self._ended, s)

    def _ended(self, s):
        if s in self.sessions:
            self.sessions.remove(s)
        if s.proc.returncode and time.monotonic() - s.started < 20:
            self.hub.say(f"{s.app.name}: {s.error or 'the window closed unexpectedly. Its log is in ' + str(LOGS)}")
        self.hub.changed("windows")

    def _handoff(self, s, task, pkg):
        """An app opened another in its own task (a link, the browser): that app gets a window, and its task
        moves there, keeping the page."""
        other = self.find(pkg)
        if other and other is not s:
            if other.display is not None and s.serial != "tunnel":
                bg(sh, other.serial, f"am display move-stack {task} {other.display}")
            other.tell(f"focus {activation_token(self.hub)}")
        elif not other and (app := self.hub.catalog.by_package(pkg)):
            self.open(app, move_task=task)

    def _when_shown(self, s, then):
        def wait():
            for _ in range(60):
                if s.display is not None:
                    return s.display
                time.sleep(0.2)
        bg(wait, done=lambda d: then(d) if d is not None else self.hub.say(f"Couldn’t open {s.app.name}."))

    def message(self, number=None):
        """The phone's messaging app, at a conversation. Nothing is sent."""
        t = self.hub.phone
        if not t or t.is_tunnel:
            return

        def go(r):
            app = self.hub.catalog.by_package((r.out.split() or [""])[0]) if r else None
            if not app:
                return self.hub.say("No messaging app is set on the phone.")
            digits = "".join(c for c in number or "" if c.isdigit() or c in "+*#")
            uri = "smsto:" + digits.replace("#", "%23")
            self.open(app, then=(lambda d: bg(sh, t.serial, f"am start --display {d} -a android.intent.action.SENDTO -d {quote(uri)}")) if digits else None)
        bg(sh, t.serial, "cmd role get-role-holders android.app.role.SMS", done=go)

    def close(self, s):
        s.tell("close")

        def later():
            if s.proc.poll() is None:
                s.proc.terminate()
        threading.Timer(4, later).start()

    def close_all(self):
        for s in list(self.sessions):
            s.tell("close")
        end = time.monotonic() + 3
        while time.monotonic() < end and any(s.proc.poll() is None for s in self.sessions):
            time.sleep(0.05)
        for s in self.sessions:
            if s.proc.poll() is None:
                s.proc.send_signal(signal.SIGTERM)
