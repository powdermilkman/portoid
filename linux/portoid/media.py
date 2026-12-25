"""What the phone is playing, published as an MPRIS player while it plays: media keys, GNOME's media controls and
`playerctl` then control the phone."""
import base64
import time

from gi.repository import Gio, GLib

from .base import APP_ID, CACHE, bg, prefs

XML = """<node><interface name="org.mpris.MediaPlayer2">
<method name="Raise"/><method name="Quit"/><property name="CanQuit" type="b" access="read"/><property name="CanRaise" type="b" access="read"/>
<property name="HasTrackList" type="b" access="read"/><property name="Identity" type="s" access="read"/>
<property name="DesktopEntry" type="s" access="read"/><property name="SupportedUriSchemes" type="as" access="read"/>
<property name="SupportedMimeTypes" type="as" access="read"/></interface>
<interface name="org.mpris.MediaPlayer2.Player"><method name="Next"/><method name="Previous"/><method name="Pause"/><method name="PlayPause"/>
<method name="Stop"/><method name="Play"/><method name="Seek"><arg name="o" type="x" direction="in"/></method>
<method name="SetPosition"><arg name="t" type="o" direction="in"/><arg name="p" type="x" direction="in"/></method>
<method name="OpenUri"><arg name="u" type="s" direction="in"/></method><signal name="Seeked"><arg name="p" type="x"/></signal>
<property name="PlaybackStatus" type="s" access="read"/><property name="Rate" type="d" access="read"/><property name="Metadata" type="a{sv}" access="read"/>
<property name="Volume" type="d" access="read"/><property name="Position" type="x" access="read"/><property name="MinimumRate" type="d" access="read"/>
<property name="MaximumRate" type="d" access="read"/><property name="CanGoNext" type="b" access="read"/><property name="CanGoPrevious" type="b" access="read"/>
<property name="CanPlay" type="b" access="read"/><property name="CanPause" type="b" access="read"/><property name="CanSeek" type="b" access="read"/>
<property name="CanControl" type="b" access="read"/></interface></node>"""
PATH, PLAYER = "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player"


class Media:
    def __init__(self, hub):
        self.hub, self._name, self._regs, self._idle = hub, 0, [], 0
        self.art = None
        self._reset()

    def _reset(self):
        self.active = self.playing = False
        self.app = self.title = self.artist = self.album = ""
        self.next = self.previous = True
        self.seek = False
        self.duration = self._pos = 0
        self._at = time.monotonic()

    @property
    def position(self):
        """ms, extrapolated while playing."""
        p = self._pos + (time.monotonic() - self._at) * 1000 if self.playing else self._pos
        return int(min(p, self.duration) if self.duration else p)

    def update(self, e):
        if not e.get("active"):
            self._reset()
            self.art = None
        else:
            self.active = True
            for k in ("app", "title", "artist", "album"):
                setattr(self, k, e.get(k) or "")
            self.playing, self.next, self.previous = e.get("playing", False), e.get("canNext", True), e.get("canPrevious", True)
            self.seek, self.duration = e.get("canSeek", False), e.get("duration") or 0
            self._pos, self._at = max(0, e.get("position") or 0), time.monotonic()
            if "art" in e:
                self.art = None
                if e["art"]:
                    for old in CACHE.glob("art-*"):
                        old.unlink(missing_ok=True)
                    self.art = CACHE / f"art-{time.time_ns()}.jpg"
                    self.art.write_bytes(base64.b64decode(e["art"]))
        self._publish()
        self.hub.changed("media")

    def send(self, op, ms=None):
        if op == "toggle":   # feels instant
            self._pos, self._at, self.playing = self.position, time.monotonic(), not self.playing
            self._publish()
            self.hub.changed("media")
        bg(lambda: self.hub.command("media", op=op, **({"ms": ms} if ms is not None else {})))

    # ---- MPRIS

    def _publish(self):
        if self._idle:
            GLib.source_remove(self._idle)
            self._idle = 0
        # Only while the phone plays, so this computer's own players have the keys the rest of the time.
        if not prefs["phoneMediaKeys"] or not self.active or not (self.playing or self._name):
            return self._release()
        bus = self.hub.desk.bus
        if not self._name:
            for i in Gio.DBusNodeInfo.new_for_xml(XML).interfaces:
                self._regs.append(bus.register_object(PATH, i, self._call, self._get, None))
            self._name = Gio.bus_own_name_on_connection(bus, "org.mpris.MediaPlayer2.portoid", Gio.BusNameOwnerFlags.NONE, None, None)
        else:
            ch = {k: self._prop(k) for k in ("PlaybackStatus", "Metadata", "CanGoNext", "CanGoPrevious", "CanSeek")}
            bus.emit_signal(None, PATH, "org.freedesktop.DBus.Properties", "PropertiesChanged", GLib.Variant("(sa{sv}as)", (PLAYER, ch, [])))
        if not self.playing:
            def idle():
                self._idle = 0
                self._release()
                return False
            self._idle = GLib.timeout_add_seconds(120, idle)

    def _release(self):
        if self._name:
            Gio.bus_unown_name(self._name)
            for r in self._regs:
                self.hub.desk.bus.unregister_object(r)
            self._name, self._regs = 0, []

    def _call(self, _c, _s, _p, _i, method, args, inv):
        a = args.unpack()
        if method in ("PlayPause", "Play", "Pause", "Stop"):
            if method == "PlayPause" or (method == "Play") != self.playing:
                self.send("toggle")
        elif method in ("Next", "Previous"):
            self.send(method.lower())
        elif method == "SetPosition":
            self.send("seek", a[1] // 1000)
        elif method == "Seek":
            self.send("seek", max(0, self.position + a[0] // 1000))
        elif method == "Raise":
            self.hub.show()
        inv.return_value(None)

    def _get(self, _c, _s, _p, _i, prop):
        return self._prop(prop)

    def _prop(self, k):
        v = GLib.Variant
        name = self.hub.catalog.name(self.app) if self.app else "Phone"
        if k == "Metadata":
            m = {"mpris:trackid": v("o", "/me/tinius/portoid/track"), "xesam:title": v("s", self.title or name), "xesam:artist": v("as", [self.artist or name])}
            if self.album:
                m["xesam:album"] = v("s", self.album)
            if self.duration:
                m["mpris:length"] = v("x", int(self.duration) * 1000)
            if self.art:
                m["mpris:artUrl"] = v("s", self.art.as_uri())
            return v("a{sv}", m)
        return {"CanQuit": v("b", False), "CanRaise": v("b", True), "HasTrackList": v("b", False), "Identity": v("s", f"{name} (phone)"),
                "DesktopEntry": v("s", APP_ID), "SupportedUriSchemes": v("as", []), "SupportedMimeTypes": v("as", []),
                "PlaybackStatus": v("s", "Playing" if self.playing else "Paused"), "Position": v("x", self.position * 1000),
                "CanGoNext": v("b", self.next), "CanGoPrevious": v("b", self.previous), "CanSeek": v("b", self.seek)
                }.get(k) or (v("d", 1.0) if k in ("Rate", "Volume", "MinimumRate", "MaximumRate") else v("b", True))
