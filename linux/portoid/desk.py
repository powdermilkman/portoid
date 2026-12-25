"""The desktop's notifications (org.freedesktop.Notifications), with buttons and replies."""
from gi.repository import Gio, GLib

from .base import APP_ID, log

NAME, PATH = "org.freedesktop.Notifications", "/org/freedesktop/Notifications"


class Desk:
    def __init__(self):
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION)
        self._ids, self._handlers = {}, {}   # key → id, id → (key, on_action)
        self.token = ""                      # from the click being handled: lets a window take the focus
        self.bus.signal_subscribe(NAME, NAME, None, PATH, None, Gio.DBusSignalFlags.NONE, self._signal)

    def send(self, title, body="", icon=None, actions=(), on_action=None, key=None, picture=None, quiet=False, urgent=False):
        """actions: [(id, label)]; clicking the notification itself is the action "default"."""
        hints = {"desktop-entry": GLib.Variant("s", APP_ID), "urgency": GLib.Variant("y", 2 if urgent else 1)}
        if picture or icon:
            hints["image-path"] = GLib.Variant("s", str(picture or icon))
        if quiet:
            hints["suppress-sound"] = GLib.Variant("b", True)
        flat = [x for a in actions for x in a]
        if on_action:
            flat = ["default", "Open", *flat]
        args = GLib.Variant("(susssasa{sv}i)", ("Portoid", self._ids.get(key, 0), str(icon or APP_ID), title or " ",
                                                GLib.markup_escape_text(body), flat, hints, -1))

        def sent(bus, res):
            try:
                n = bus.call_finish(res).unpack()[0]
            except GLib.Error as e:
                return log("errors", f"notification: {e.message}")
            self._handlers[n] = (key, on_action)
            if key:
                self._ids[key] = n
        self.bus.call(NAME, PATH, NAME, "Notify", args, None, Gio.DBusCallFlags.NONE, -1, None, sent)

    def withdraw(self, key):
        n = self._ids.pop(key, None)
        if n:
            self._handlers.pop(n, None)
            self.bus.call(NAME, PATH, NAME, "CloseNotification", GLib.Variant("(u)", (n,)), None, Gio.DBusCallFlags.NONE, -1, None, None)

    def _signal(self, _bus, _sender, _path, _iface, name, args):
        a = args.unpack()
        if a[0] not in self._handlers:
            return
        key, on_action = self._handlers[a[0]]
        if name == "ActivationToken":
            self.token = a[1]
        elif name == "ActionInvoked" and on_action:
            try:
                on_action(a[1])
            finally:
                self.token = ""
        elif name == "NotificationClosed":
            self._handlers.pop(a[0])
            if self._ids.get(key) == a[0]:
                del self._ids[key]
