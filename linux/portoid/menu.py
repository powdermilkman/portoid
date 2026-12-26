"""The top bar's icon and menu. GNOME lets only its extensions draw there, so that part is linux/extension; this
sends it what to show and does what's clicked."""
import json

from gi.repository import Gio, GLib

from .apps import CAMERA, SCREEN
from .base import log, prefs
from .calls import pretty

PATH = "/me/tinius/portoid/Menu"
NODE = Gio.DBusNodeInfo.new_for_xml("""<node><interface name="me.tinius.portoid.Menu">
  <method name="Get"><arg name="state" type="s" direction="out"/></method>
  <method name="Opened"/>
  <method name="Search"><arg name="text" type="s" direction="in"/><arg name="found" type="s" direction="out"/></method>
  <method name="Do"><arg name="action" type="s" direction="in"/><arg name="on" type="s" direction="in"/>
    <arg name="token" type="s" direction="in"/></method>
  <signal name="Changed"><arg name="state" type="s"/></signal>
</interface></node>""")
IFACE = NODE.interfaces[0]


class Menu:
    def __init__(self, hub, app):
        self.hub, self.app = hub, app
        self._sent, self._timer = None, 0
        try:
            hub.desk.bus.register_object(PATH, IFACE, self._called, None, None)
        except GLib.Error as e:
            return log("errors", f"menu: {e.message}")
        hub.watch(self._changed)
        prefs.changed.append(lambda key: key == "barBattery" and self._changed(key))

    # ---- What it shows

    def _app(self, a):
        icon = self.hub.catalog.icon(a.package)
        return {"id": a.package, "name": a.name, "icon": str(icon) if icon else ""}

    def state(self):
        h, t = self.hub, self.hub.phone
        up = bool(t or h.link.connected)
        parts = ["Locked"] if t and h.locked else []
        if up and h.battery:
            parts.append(h.battery.text)
        if up:
            parts.append(t.label if t else "Bluetooth")
        s, m = h.stats if t else None, h.media
        opened = {w.app.package for w in h.windows.sessions}
        pinned = [a for a in map(h.catalog.by_package, prefs["pinned"]) if a]
        return {
            "title": t.title if t else h.link.name or "Portoid", "subtitle": " · ".join(parts) or "Not connected",
            "connected": up, "windows_work": bool(t), "problem": "" if up else h.problem, "pair": h.can_pair and not up,
            "level": f"{h.battery.level}%" if up and h.battery and prefs["barBattery"] else "",
            "stats": f"CPU {s['cpu']:.0%} · Memory {s['ram']:.0%} · Storage {s['disk']:.0%}" if s else "",
            "locked": bool(t and not t.is_tunnel and h.locked),
            "hotspot": {"on": h.hotspot.joined, "busy": h.hotspot.busy}, "ringing": h.ringing,
            "media": {"title": m.title or "Playing", "artist": m.artist or "", "playing": m.playing, "previous": m.previous, "next": m.next} if m.active else None,
            "windows": [{**self._app(w.app), "sound": w.audio} for w in h.windows.sessions],
            "pinned": [self._app(a) for a in pinned],
            "often": [self._app(a) for a in h.catalog.frequent() if a not in pinned and a.package not in opened][:6],
            "phones": [{"id": p.key, "name": p.title} for p in h.phones] if len(h.phones) > 1 else [],
        }

    def search(self, text):
        apps, people = self.hub.search(text)
        return {"apps": [self._app(a) for a in apps[:8]],
                "people": [{"name": p.name, "about": " · ".join(filter(None, (p.label, pretty(p.number)))), "id": p.number} for p in people[:4]]}

    def _changed(self, _what):
        if not self._timer:   # bursts become one
            self._timer = GLib.timeout_add(150, self._send)

    def _send(self):
        self._timer = 0
        s = json.dumps(self.state())
        if s != self._sent:
            self._sent = s
            self.hub.desk.bus.emit_signal(None, PATH, IFACE.name, "Changed", GLib.Variant("(s)", (s,)))
        return False

    # ---- What it asks for

    def _called(self, _bus, _sender, _path, _iface, method, args, call):
        a, out = args.unpack(), None
        try:
            if method == "Get":
                out = GLib.Variant("(s)", (json.dumps(self.state()),))
            elif method == "Search":
                out = GLib.Variant("(s)", (json.dumps(self.search(a[0].strip())),))
            elif method == "Opened":
                self.hub.window_shown()
            elif not self.do(*a):
                return call.return_dbus_error("me.tinius.portoid.Unknown", f"no action {a[0]}")
        except Exception as e:   # noqa: BLE001 - an error here must still answer the shell
            log("errors", f"menu {method}: {e!r}")
            return call.return_dbus_error("me.tinius.portoid.Failed", repr(e))
        call.return_value(out)

    def do(self, action, on, token=""):
        """token: lets what opens take the focus from the menu. Nothing here places a call but "dial", a contact's
        own call button."""
        h, app = self.hub, self.app
        if action in ("open", "close"):
            known = {SCREEN.package: SCREEN, CAMERA.package: CAMERA}.get(on) or h.catalog.by_package(on)
            w = h.windows.find(on)

            def run():
                if action == "close" and w:
                    h.windows.close(w)
                elif action == "open" and known:
                    h.windows.open(known)
        elif action == "phone":
            def run():
                for p in h.phones:
                    if p.key == on:
                        h.choose(p)
                        break
        else:
            run = {"show": app.show, "settings": app._settings, "pair": app._pair, "quit": app._quit, "unlock": app._unlock,
                   "wifi": app._share_wifi, "refresh": lambda: h.refresh(True), "ring": h.ring, "hotspot": h.hotspot.toggle,
                   "dialler": lambda: h.calls.dialler("", app.show()), "dial": lambda: h.calls.dial(on),
                   "message": lambda: h.windows.message(on or None), "media": lambda: h.media.send(on)}.get(action)
        if not run:
            return False
        h.desk.token = token
        try:
            run()
        finally:
            h.desk.token = ""
        return True
