"""What the launcher knows and runs, without its windows: the phone, and every service that talks to it."""
import time

from gi.repository import GLib

from . import ble, calls, clipboard, dav, desk, device, files, media, notify, unlock, windows
from .apps import CAMERA, SCREEN, Catalog
from .base import bg, companion, log, prefs


class Hub:
    def __init__(self, app):
        self.app = app
        self.phone, self.phones, self.problem, self.can_pair = None, [], "Looking for your phone…", False
        self.battery, self.stats, self.locked, self.ringing = None, None, False, False
        self._watchers, self._finding, self._at = [], False, 0.0
        self._battery_at = self._warned = -9999.0
        self.desk = desk.Desk()
        self.catalog = Catalog()
        self.clipboard = clipboard.Clipboard(self)
        self.media = media.Media(self)
        self.files = files.Files(self)
        self.calls = calls.Calls(self)
        self.link, self.hotspot = ble.Link(self), ble.Hotspot(self)
        self.tunnel, self.walk = ble.TunnelBroker(self), ble.WalkAway(self)
        self.notes = notify.Notifications(self)
        self.windows = windows.Windows(self)
        self.prompts = unlock.PromptWatcher(self)
        self.sidebar = dav.Sidebar(self)
        if prefs["lastDeviceKey"]:
            self.catalog.use(prefs["lastDeviceKey"])
        prefs.changed.append(self._pref)

    def start(self):
        self.link.update()
        self.walk.update()
        self.refresh()
        GLib.timeout_add_seconds(5, self._tick)

    # ---- Telling the windows

    def watch(self, fn):
        self._watchers.append(fn)

    def changed(self, what):
        for f in list(self._watchers):
            f(what)
        if what == "windows":
            self.prompts.update()
        if what == "link":
            self._at = 0
            self.refresh()

    def say(self, text):
        self.app.say(text)

    def ask_reply(self, app, title, body, send):
        self.app.ask_reply(app, title, body, send)

    def show(self):
        self.app.show()

    def _pref(self, key):
        if key in ("bluetooth", "walkAwayLock"):
            self.walk.update()
            if self.phone and not self.phone.is_tunnel:
                self.link.phone_ready(self.phone)
            self.link.update()
        elif key in ("shareClipboard", "filesInSidebar"):
            self._services()
        elif key in ("showSystemApps", "pinned", "showRecent"):
            self.changed("apps")

    # ---- The phone

    def _tick(self):
        # With no phone, looking for one means asking the network: less often.
        if time.monotonic() - self._at > (4 if self.phone else 9):
            self.refresh()
        self._services()
        return True

    def refresh(self, force=False):
        if self._finding:
            return
        self._finding, self._at = True, time.monotonic()
        if force:
            self.catalog._usage_at = self.catalog._short_at = 0

        def look():
            try:
                return device.find(), "", False
            except device.Problem as e:
                if self.tunnel.check():
                    model, _, dev = prefs["lastDeviceKey"].partition("/")
                    return [device.Transport("tunnel", "device", model, dev, prefs["lastPhoneName"])], "", False
                return [], str(e), e.pair

        def found(r):
            self._finding = False
            phones, self.problem, self.can_pair = r or ([], "Something went wrong while looking for the phone. The log has details.", False)
            old, self.phones = self.phone, phones
            self.phone = phones[0] if phones else None
            if (old and old.serial) != (self.phone and self.phone.serial) or force:
                self._arrived(force)
            self.changed("phone")
        bg(look, done=found)

    def choose(self, t):
        prefs["preferredDevice"] = t.key
        self.refresh(True)

    def _arrived(self, force=False):
        t = self.phone
        log("connection", f"phone: {t.label if t else 'gone'}")
        if not t:
            self.battery = self.stats = None
            return
        self.catalog.use(t.key)
        if t.is_tunnel:
            return
        prefs["lastDeviceKey"], prefs["lastPhoneName"] = t.key, t.title
        self._services()

        def load():
            self.catalog.refresh(t.serial)
            self._later("apps")
            self.catalog.refresh_usage(t.serial)
            self._later("apps")
            self.catalog.fetch_icons(t.serial, lambda: self._later("apps"), force)
            self.catalog.write_entries()
            self.catalog.refresh_shortcuts(t.serial)
            self._later("apps")
        bg(load)

    def _later(self, what):
        from .base import main
        main(self.changed, what)

    def _services(self):
        self.clipboard.update()
        self.notes.poll()
        self.prompts.update()
        self.sidebar.update()
        t = self.phone
        if t and not t.is_tunnel and time.monotonic() - self._battery_at > 30:
            self._battery_at = time.monotonic()
            bg(lambda: (device.battery(t.serial), unlock.is_locked(t.serial)), done=self._battery)
        elif self.link.battery and (not t or t.is_tunnel):
            self._battery((device.Battery(*self.link.battery), self.locked))

    def _battery(self, r):
        if not r or not r[0]:
            return
        self.battery, self.locked = r
        b = self.battery
        if b.charging or b.level > 25:
            self._warned = -9999.0
        elif b.level <= 15 and prefs["batteryAlerts"] and self._warned < 0:
            self._warned = time.monotonic()
            self.desk.send("Your phone’s battery is low", f"{b.level}% left.", key="battery", icon=b.icon)
        self.changed("battery")

    def window_shown(self):
        """The launcher is on screen: what it shows should be fresh."""
        self.refresh()
        self.files.refresh()
        self.calls.contacts.refresh_recent()
        t = self.phone
        if t and not t.is_tunnel:
            def got(r):
                self.stats = r
                self.changed("battery")
            bg(device.stats, t.serial, done=got)

    def command(self, cmd, **fields):
        """Blocking. One command to the phone app: over adb, else over Bluetooth. (ok, text) or None."""
        t = self.phone
        if t and not t.is_tunnel:
            x = ["--es", "cmd", cmd]
            for k, v in fields.items():
                x += [("--el" if k == "ms" else "--ei") if isinstance(v, int) else "--es", k, v]
            r = companion(t.serial, x)
            if r:
                return r
        return self.link.command({"cmd": cmd, **fields})

    def search(self, q):
        """(apps, contacts) matching what's typed, best first."""
        k = q.casefold()
        apps = sorted((a for a in (*self.catalog.apps, SCREEN, CAMERA) if k in a.name.casefold()),
                      key=lambda a: (not a.name.casefold().startswith(k), -self.catalog.score(a.package), a.name.casefold()))
        return apps, self.calls.contacts.search(q)

    def ring(self):
        stop, self.ringing = self.ringing, not self.ringing
        self.changed("phone")

        def done(r):
            if not r or not r[0]:
                self.ringing = False
                self.say("Couldn’t reach the phone to ring it." if not stop else "Couldn’t stop the ringing. It stops by itself after 30 seconds.")
            elif not stop:
                def over():
                    self.ringing = False
                    self.changed("phone")
                    return False
                GLib.timeout_add_seconds(30, over)
            self.changed("phone")
        bg(lambda: self.command("ring-stop" if stop else "ring"), done=done)

    def stop(self):
        self.windows.close_all()
        self.prompts.stop()
        self.clipboard.stop()
        self.calls.stop_audio()
        self.notes.stop()
        self.sidebar.stop()
