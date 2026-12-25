"""Phone calls: a panel to answer and control them, a dialler with the phone's contacts, and the call's sound here.
The phone app is registered with Android as a call companion, so it sees and controls every call."""
import base64
import os
import re
import subprocess
import sys
import threading
import time
from dataclasses import dataclass
from pathlib import Path

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gdk, Gio, GLib, Gtk

from .base import CACHE, LOGS, bg, log, main, prefs, sh


def dialable(s):
    return "".join(c for c in s if c.isdigit() or c in "+*#,")[:40]


def digits(s):
    return "".join(c for c in s if c.isdigit())


def pretty(n):
    d = digits(n)
    if len(d) == 11 and d[0] == "1":
        return f"+1 ({d[1:4]}) {d[4:7]}-{d[7:]}"
    if len(d) == 10 and not n.startswith("+"):
        return f"({d[:3]}) {d[3:6]}-{d[6:]}"
    return n


@dataclass
class Person:
    name: str
    number: str
    label: str = ""
    photo: object = None

    @property
    def title(self):
        return self.name or pretty(self.number)


class Contacts:
    """The phone's contacts and call history, read over adb. Kept in memory only."""

    def __init__(self, hub):
        self.hub, self.entries, self.recent = hub, [], []
        self._at = self._recent_at = -9999.0
        self._photos = {}

    def refresh(self, s):
        if time.monotonic() - self._at < 600:
            return
        self._at = time.monotonic()
        out = sh(s, "content query --uri content://com.android.contacts/data/phones --projection data2:data1:display_name", timeout=30).out
        self.entries = self.parse(out)

    @staticmethod
    def parse(out):
        found = {}
        for m in re.finditer(r"data2=(.*?), data1=(.*?), display_name=(.*)", out):
            if m[3] and m[3] != "NULL":
                found.setdefault((m[3], dialable(m[2])), Person(m[3], m[2], {"1": "home", "2": "mobile", "3": "work"}.get(m[1], "")))
        return sorted(found.values(), key=lambda p: p.name.casefold())

    def search(self, q):
        q, d = q.strip().casefold(), dialable(q)
        return [p for p in self.entries if q and (q in p.name.casefold() or (len(d) >= 3 and d in dialable(p.number)))][:8]

    def name(self, number):
        """Matches on the last 9 digits: country codes and formatting vary."""
        d = digits(number)[-9:]
        return next((p.name for p in self.entries if len(d) >= 6 and digits(p.number).endswith(d)), "")

    def refresh_recent(self):
        t = self.hub.phone
        if t and not t.is_tunnel and time.monotonic() - self._recent_at > 60:
            self._recent_at = time.monotonic()
            bg(self._recent, t.serial, done=lambda _r: self.hub.changed("people"))

    def _recent(self, s):
        self.refresh(s)
        out, seen = [], set()
        for m in re.finditer(r"number=(.*?), name=(.*)", sh(s, "content query --uri content://call_log/calls --projection number:name --sort 'date DESC'", timeout=20).out):
            key = digits(m[1])[-9:]
            if key and key not in seen:
                seen.add(key)
                out.append(Person("" if m[2] in ("NULL", "") else m[2], m[1]))
                if len(out) >= 5:
                    break
        for p in out:
            p.name = p.name or self.name(p.number)
            if p.name and p.number not in self._photos:
                r = self.hub.command("photo", number=p.number)
                self._photos[p.number] = base64.b64decode(r[1]) if r and r[0] and r[1] else None
            p.photo = texture(self._photos.get(p.number))
        self.recent = out


def texture(data):
    try:
        return Gdk.Texture.new_from_bytes(GLib.Bytes.new(data)) if data else None
    except GLib.Error:
        return None


class Calls:
    def __init__(self, hub):
        self.hub, self.contacts = hub, Contacts(hub)
        self.call, self.panel, self._end = None, None, 0
        self.audio, self.mic_muted, self._here, self._decided = None, False, False, None

    # ---- From the phone

    def update(self, e):
        state, i, old = e.get("state"), e.get("id"), self.call
        if not prefs["callsHere"] or not i or not state or state == "other":
            return
        if old and old["id"] != i and old["state"] != "ended" and state == "ended":
            return   # a second, waiting call ended
        c = {k: e.get(k) for k in ("id", "state", "number", "name", "label", "company", "since")}
        c.update(incoming=e.get("incoming", False), muted=e.get("muted", False), route=e.get("route", "earpiece"),
                 photo=texture(base64.b64decode(e["photo"])) if e.get("photo") else None)
        if old and old["id"] == i:
            c.update({k: old[k] for k in ("name", "photo", "label", "company") if not c[k]})
        if not c["name"] and c["number"]:
            c["name"] = self.contacts.name(c["number"])
        self.call = c
        log("calls", f"call {state}{' (incoming)' if c['incoming'] else ''}")
        if self._end:
            GLib.source_remove(self._end)
            self._end = 0
        if state == "ended":
            self.stop_audio()
            self._here, self._decided = False, None

            def gone():
                self._end, self.call = 0, None
                self._withdraw()
                return False
            self._end = GLib.timeout_add_seconds(2, gone)
        elif state in ("active", "dialing") and self._decided != i:   # placed or answered here: its sound follows
            self._decided = i
            if self._here and prefs["callAudioHere"]:
                self.start_audio()
        self._show(new=not old or old["id"] != i)

    @property
    def title(self):
        c = self.call
        return c["name"] or (pretty(c["number"]) if c["number"] else "Unknown caller")

    def _status(self):
        c = self.call
        parts = [" ".join(filter(None, (c["label"], pretty(c["number"]))))] if c["name"] and c["number"] else []
        if c["state"] == "active" and c["since"]:
            s = max(0, int(time.time() - c["since"] / 1000))
            parts.append(f"{s // 60}:{s % 60:02d}")
        else:
            parts.append({"ringing": "Incoming call", "dialing": "Calling…", "holding": "On hold", "ended": "Call ended"}.get(c["state"], ""))
        return " · ".join(filter(None, parts))

    # ---- Controls

    def control(self, op, digit=None):
        if op == "answer":
            self._here = True
        if self.audio and op in ("mute", "unmute"):   # with the sound here, mute means this computer's microphone
            self.mic_muted = op == "mute"
            self._tell(op)
            return self._show()

        def done(r):
            if not r or not r[0]:
                log("calls", f"{op} failed: {r[1] if r else 'no answer'}")
        bg(lambda: self.hub.command("call", op=op, **({"digit": digit} if digit else {})), done=done)

    def dial(self, number):
        n, t = dialable(number), self.hub.phone
        if not digits(n):
            return
        if not t or t.is_tunnel:
            return self.hub.say("Your phone isn’t connected.")
        self._here = True
        log("calls", "dialling")
        uri = "tel:" + n.replace("#", "%23")
        bg(sh, t.serial, f"am start -a android.intent.action.CALL -d '{uri}'",
           done=lambda r: self.hub.say("The phone couldn’t place the call.") if not r or "Error" in r.all else None)

    # ---- The call's sound here

    def start_audio(self):
        t = self.hub.phone
        if self.audio or not t or t.is_tunnel:
            return
        env = {**os.environ, "PYTHONPATH": str(Path(__file__).parents[1])}
        with open(LOGS / "call-audio.log", "w") as f:
            p = subprocess.Popen([sys.executable, "-m", "portoid", "call-audio", "--serial", t.serial], env=env, stdin=subprocess.PIPE, stdout=f, stderr=f)
        self.audio, self.mic_muted = p, False
        bg(lambda: self.hub.command("call", op="mute"))   # the other person should hear only this microphone

        def wait():
            p.wait()
            main(self._audio_ended, p)
        threading.Thread(target=wait, daemon=True).start()
        self._show()

    def _audio_ended(self, p):
        if self.audio is p:
            self.audio = None
            self._phone_mic()

    def stop_audio(self):
        p, self.audio = self.audio, None
        if p:
            p.terminate()
            self._phone_mic()

    def _phone_mic(self):
        if self.call and self.call["state"] != "ended":
            bg(lambda: self.hub.command("call", op="unmute"))
            self._show()

    def _tell(self, word):
        try:
            self.audio.stdin.write(word.encode() + b"\n")
            self.audio.stdin.flush()
        except OSError:
            pass

    # ---- Panel. A window can't float over others by itself on Wayland, so a ringing call is also an urgent
    # notification, with the same buttons.

    def _show(self, new=False):
        c = self.call
        if not c:
            return
        if c["state"] == "ringing" and new:
            icon = CACHE / "caller.png"
            if c["photo"]:
                c["photo"].save_to_png(str(icon))

            def acted(a):
                if a in ("answer", "decline"):
                    self.control(a)
                if a != "decline":
                    self._panel()
            self.hub.desk.send(self.title, self._status(), icon=icon if c["photo"] else "call-start-symbolic", key="call", urgent=True,
                               actions=[("decline", "Decline"), ("answer", "Answer")], on_action=acted)
        elif c["state"] != "ringing":
            self.hub.desk.withdraw("call")
            if self._here and not self.panel:
                self._panel()
        if self.panel:
            self._fill()

    def _withdraw(self):
        self.hub.desk.withdraw("call")
        if self.panel:
            self.panel.close()

    def _panel(self):
        if not self.panel:
            self.panel = w = Adw.Window(title="Call", default_width=340, resizable=False, application=self.hub.app)

            def closed(_w):
                self.panel = None
                return False
            w.connect("close-request", closed)
            self._keys = False
            self._fill()

            def tick():
                if self.panel is w and self.call:
                    self._line.set_label(self._status())
                return self.panel is w
            GLib.timeout_add_seconds(1, tick)
        if self.hub.desk.token:
            self.panel.set_startup_id(self.hub.desk.token)
        self.panel.present()

    def _fill(self):
        c = self.call
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14, margin_start=18, margin_end=18, margin_bottom=18)
        head = Gtk.Box(spacing=12)
        head.append(Adw.Avatar(size=48, text=c["name"] or "", show_initials=bool(c["name"]), custom_image=c["photo"]))
        names = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, valign=Gtk.Align.CENTER)
        names.append(Gtk.Label(label=self.title, xalign=0, ellipsize=3, css_classes=["title-4"]))
        if c["company"]:
            names.append(Gtk.Label(label=c["company"], xalign=0, ellipsize=3, css_classes=["dim-label", "caption"]))
        self._line = Gtk.Label(label=self._status(), xalign=0, ellipsize=3, css_classes=["dim-label", "caption", "numeric"])
        names.append(self._line)
        head.append(names)
        box.append(head)
        row = Gtk.Box(spacing=8, homogeneous=c["state"] == "ringing")

        def add(icon, tip, fn, css=(), on=False):
            b = Gtk.Button(icon_name=icon, tooltip_text=tip, hexpand=True, css_classes=[*css, *(["suggested-action"] if on else [])])
            b.update_property([Gtk.AccessibleProperty.LABEL], [tip])
            b.connect("clicked", lambda _b: fn())
            row.append(b)
        if c["state"] == "ringing":
            add("call-stop-symbolic", "Decline", lambda: self.control("decline"), ["destructive-action"])
            add("call-start-symbolic", "Answer", lambda: self.control("answer"), ["suggested-action"])
        elif c["state"] != "ended":
            muted = self.mic_muted if self.audio else c["muted"]
            held = c["state"] == "holding"
            add("microphone-disabled-symbolic" if muted else "audio-input-microphone-symbolic", "Unmute" if muted else "Mute",
                lambda: self.control("unmute" if muted else "mute"), on=muted)
            add("computer-symbolic" if self.audio else "portoid-phone-symbolic", "Sound here (click for the phone)" if self.audio else "Sound on the phone (click for here)",
                self.stop_audio if self.audio else self.start_audio, on=bool(self.audio))
            speaker = c["route"] == "speaker"
            add("audio-speakers-symbolic", "Phone’s speaker", lambda: self.control("earpiece" if speaker else "speaker"), on=speaker)
            add("media-playback-pause-symbolic", "Resume" if held else "Hold", lambda: self.control("unhold" if held else "hold"), on=held)

            def keys():
                self._keys = not self._keys
                self._fill()
            add("input-dialpad-symbolic", "Keypad", keys, on=self._keys)
            add("call-stop-symbolic", "End", lambda: self.control("end"), ["destructive-action"])
        box.append(row)
        if self._keys and c["state"] not in ("ringing", "ended"):
            g = Gtk.Grid(column_homogeneous=True, row_spacing=6, column_spacing=6)
            for n, k in enumerate("123456789*0#"):
                b = Gtk.Button(label=k)
                b.connect("clicked", lambda _b, k=k: self.control("dtmf", k))
                g.attach(b, n % 3, n // 3, 1, 1)
            box.append(g)
        view = Adw.ToolbarView(content=box)
        view.add_top_bar(Adw.HeaderBar(show_title=False))
        self.panel.set_content(view)

    # ---- Dialler

    def dialler(self, query="", parent=None):
        """Nothing is dialled until you choose a row or press Enter."""
        d = Adw.Dialog(title="Call", content_width=380, content_height=440)
        entry = Gtk.SearchEntry(placeholder_text="Name or number", text=query, margin_start=12, margin_end=12)
        rows = Gtk.ListBox(css_classes=["boxed-list"], selection_mode=Gtk.SelectionMode.NONE, margin_start=12, margin_end=12, margin_top=12, valign=Gtk.Align.START)
        view = Adw.ToolbarView(content=Gtk.ScrolledWindow(child=rows, vexpand=True))
        view.add_top_bar(Adw.HeaderBar())
        view.add_top_bar(entry)
        d.set_child(view)

        def found():
            q = entry.get_text()
            m = self.contacts.search(q)
            return m or ([Person("", dialable(q))] if len(digits(dialable(q))) >= 3 else [])

        def call(number):
            d.close()
            self.dial(number)

        def fill(*_):
            rows.remove_all()
            for p in found():
                r = Adw.ActionRow(title=GLib.markup_escape_text(p.title if p.name else f"Call {p.title}"), activatable=True,
                                  subtitle=GLib.markup_escape_text(" · ".join(filter(None, (p.label, pretty(p.number))))) if p.name else "")
                r.add_suffix(Gtk.Image(icon_name="call-start-symbolic"))
                r.connect("activated", lambda _r, n=p.number: call(n))
                rows.append(r)
            rows.set_visible(bool(found()))
        entry.connect("search-changed", fill)
        entry.connect("activate", lambda _e: found() and call(found()[0].number))
        d.present(parent)
        entry.grab_focus()
        fill()
        t = self.hub.phone
        if t and not t.is_tunnel:
            bg(self.contacts.refresh, t.serial, done=fill)
