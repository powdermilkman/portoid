"""One Android app (or the phone's screen, or its camera) in one window. Its own process and app id, so the
dock and the app switcher show the app itself. A port of Sources/PortoidViewer.

The launcher talks to it on stdin, a line at a time: "focus <activation token>", "close",
"unlock <state>" (a fingerprint prompt is being answered), "tunnel <address line>".
It answers on stderr, which is also its log: "[handoff] <task> <package>", "[tunnel] wanted"."""
import argparse
import os
import queue
import re
import signal
import struct
import sys
import threading
import time
from pathlib import Path

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
gi.require_version("Gdk", "4.0")
from gi.repository import Adw, Gdk, Gio, GLib, Gtk  # noqa: E402

from . import session as S  # noqa: E402
from .base import APP_ID, COMPANION, adb, bg, main, prefs, sh  # noqa: E402
from .session import Options, ServerSession, note  # noqa: E402
from .tunnel import Tunnel, TunnelError, read_exact  # noqa: E402
from .typer import Typer  # noqa: E402
from .video import AudioOut, Player  # noqa: E402

BAR = 38   # height of the title bar, which the phone is told is a cutout
CTRL = 0x1000 | 0x2000
K = Gdk
KEYS = {
    K.KEY_Return: 66, K.KEY_KP_Enter: 66, K.KEY_ISO_Enter: 66, K.KEY_BackSpace: 67, K.KEY_Delete: 112, K.KEY_KP_Delete: 112,
    K.KEY_Tab: 61, K.KEY_ISO_Left_Tab: 61, K.KEY_Escape: 111, K.KEY_Left: 21, K.KEY_Right: 22, K.KEY_Down: 20,
    K.KEY_Up: 19, K.KEY_Home: 122, K.KEY_End: 123, K.KEY_Page_Up: 92, K.KEY_Page_Down: 93,
}
CSS = """
window.phone { background: @window_bg_color; }
window.phone .bar { min-height: %dpx; padding: 0 6px; background: none; box-shadow: none; }
window.phone .bar.over-dark, window.phone .bar.over-dark button { color: white; }
window.phone .bar.over-light, window.phone .bar.over-light button { color: rgba(0,0,0,.8); }
window.phone .bar label.title { font-weight: 600; font-size: 0.92em; }
window.phone .bubble { background: rgba(20,20,22,.88); color: white; border-radius: 12px; padding: 9px 14px; }
window.phone .notice { background: rgba(28,28,32,.97); color: white; padding: 24px; }
window.phone .dim { opacity: .45; }
""" % BAR


class Viewer(Adw.Application):
    def __init__(self, o, app_id, snapshot):
        super().__init__(application_id=app_id, flags=Gio.ApplicationFlags.NON_UNIQUE)
        self.o, self.snapshot = o, snapshot
        self.session = self.player = self.sound = self.typer = None
        self.window = None
        self.frame = (0, 0)
        self.frames = 0
        self.stopping = self.reconnecting = False
        self.last_frame = time.monotonic()
        self.launched = time.monotonic()
        self.clip_seq, self.clip_seen = 1, None
        self._last_colour = self._last_black = 0.0
        self._protected_check, self.black, self.protected = 0.0, False, False
        self._matched = False
        self._resize = self._toast = self._bar_css = self._unlock_hide = 0
        self._press = None
        self._pinch = None
        self._scroll = [0.0, 0.0]
        self._outbox = queue.SimpleQueue()
        self._tunnel_answer = queue.SimpleQueue()
        self.hardware = None
        self._typing_hint = False

    # ---- Window

    def do_activate(self):
        if self.window:
            self.window.present()
            return
        o = self.o
        p = Gtk.CssProvider()
        p.load_from_string(CSS)
        Gtk.StyleContext.add_provider_for_display(Gdk.Display.get_default(), p, 600)
        self._bar_provider = Gtk.CssProvider()
        Gtk.StyleContext.add_provider_for_display(Gdk.Display.get_default(), self._bar_provider, 601)

        w = self.window = Adw.ApplicationWindow(application=self, title=o.name)
        w.add_css_class("phone")
        w.set_size_request(200, 240)
        self.picture = Gtk.Picture(can_shrink=True, hexpand=True, vexpand=True, focusable=True,
                                   content_fit=Gtk.ContentFit.FILL if o.flex else Gtk.ContentFit.CONTAIN)
        self.over = Gtk.Overlay()
        self._build_bar()
        if o.under_titlebar:
            self.over.set_child(self.picture)
            self.bar.set_valign(Gtk.Align.START)
            self.over.add_overlay(self.bar)
        else:
            box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
            box.append(self.bar)
            box.append(self.picture)
            self.over.set_child(box)
        self.bubble = Gtk.Label(css_classes=["bubble"], wrap=True, justify=Gtk.Justification.CENTER, can_target=False,
                                halign=Gtk.Align.CENTER, valign=Gtk.Align.END, margin_bottom=24, visible=False)
        self.status = Gtk.Label(css_classes=["bubble"], wrap=True, justify=Gtk.Justification.CENTER, can_target=False,
                                halign=Gtk.Align.CENTER, valign=Gtk.Align.CENTER, label="Connecting…")
        self._build_notice()
        for x in (self.notice, self.bubble, self.status):
            self.over.add_overlay(x)
        w.set_content(self.over)
        width, height = self._first_size()
        w.set_default_size(width, height)
        if o.mode == "app" and o.flex:
            self._display_for(width, height - (0 if o.under_titlebar else BAR))
        if o.under_titlebar:
            o.top_inset = -(-BAR * o.dpi // 160)
        w.connect("close-request", self._close)
        w.connect("notify::is-active", self._active)
        w.connect("notify::maximized", lambda *_: self._sized())
        w.connect("notify::fullscreened", lambda *_: self._sized())
        if o.mode != "camera":
            self._input()
        self._shortcuts()
        w.present()
        self.picture.grab_focus()
        surface = w.get_surface()
        surface.connect("layout", lambda *_: self._sized())
        for sig in (signal.SIGINT, signal.SIGTERM):
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, sig, self._close)
        threading.Thread(target=self._sender, daemon=True).start()
        threading.Thread(target=self._commands, daemon=True).start()
        threading.Thread(target=self._connect, daemon=True).start()
        GLib.timeout_add_seconds(4, self._tick)

    def _first_size(self):
        """The size this app's window had last time, or a phone's, kept inside the screen."""
        o = self.o
        saved = prefs["windowSizes"].get(o.package)
        w, h = saved or {"camera": (960, 720 + BAR), "mirror": (400, 868 + BAR)}.get(o.mode, (412, 800))
        mon = Gdk.Display.get_default().get_monitors().get_item(0)
        if mon:
            g = mon.get_geometry()
            w, h = min(w, int(g.width * 0.95)), min(h, int(g.height * 0.9))
        return int(w), int(h)

    def _display_for(self, w, h):
        """The phone display for a window of w×h (1 dp to the pixel). Never exactly square: Android then
        lets older apps draw over the title-bar cutout."""
        k = self.o.dpi / 160
        dw, dh = (max(200, round(v * k / 8) * 8) for v in (w, h))
        self.o.width, self.o.height = dw, dh + 8 if dw == dh else dh

    def _build_bar(self):
        o = self.o
        self.title = Gtk.Label(label=o.name, css_classes=["title"], ellipsize=3)
        start, end = Gtk.Box(), Gtk.Box()
        start.append(Gtk.WindowControls(side=Gtk.PackType.START))
        if o.mode == "camera":
            for icon, tip, fn in (("camera-switch-symbolic", "Front or back camera (Ctrl+Shift+F)", self._switch_camera),
                                  ("object-rotate-right-symbolic", "Rotate (Ctrl+R)", self._rotate_camera),
                                  ("rotation-allowed-symbolic", "Fixed, turn with the phone, or keep the horizon level", self._cycle_follow)):
                b = Gtk.Button(icon_name=icon, tooltip_text=tip, css_classes=["flat"], valign=Gtk.Align.CENTER, focusable=False)
                b.connect("clicked", lambda _b, f=fn: f())
                end.append(b)
        end.append(Gtk.WindowControls(side=Gtk.PackType.END))
        centre = Gtk.CenterBox(start_widget=start, center_widget=self.title, end_widget=end, css_classes=["bar"])
        self.bar = Gtk.WindowHandle(child=centre)
        self._bar_box = centre

    def _build_notice(self):
        """A panel over the whole window. Clicks go through it (right-click is still Back)."""
        b = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10, valign=Gtk.Align.CENTER)
        self._n_icon = Gtk.Image(pixel_size=56, margin_bottom=8)
        self._n_title = Gtk.Label(css_classes=["title-2"], wrap=True, justify=Gtk.Justification.CENTER)
        self._n_body = Gtk.Label(wrap=True, justify=Gtk.Justification.CENTER, max_width_chars=36)
        for x in (self._n_icon, self._n_title, self._n_body):
            b.append(x)
        self.notice = Adw.Bin(child=b, css_classes=["notice"], can_target=False, visible=False)

    def show_notice(self, icon, title, body):
        self._n_icon.set_from_icon_name(icon)
        self._n_title.set_label(title)
        self._n_body.set_label(body)
        self.notice.set_visible(True)
        self._bar_box.set_css_classes(["bar", "over-dark"])

    def toast(self, text):
        self.bubble.set_label(text)
        self.bubble.set_visible(True)
        if self._toast:
            GLib.source_remove(self._toast)

        def hide():
            self._toast = 0
            self.bubble.set_visible(False)
            return False
        self._toast = GLib.timeout_add(2600, hide)

    def show_status(self, text):
        self.status.set_label(text or "")
        self.status.set_visible(bool(text))
        (self.picture.add_css_class if text else self.picture.remove_css_class)("dim")

    def _sized(self):
        o = self.o
        if o.mode != "app" or not o.flex:
            return
        self._fit()
        if self._resize:
            GLib.source_remove(self._resize)

        def apply():
            self._resize = 0
            w, h = self.picture.get_width(), self.picture.get_height()
            before = (o.width, o.height)
            if w > 0 and h > 0:
                self._display_for(w, h)
                if before != (o.width, o.height):
                    self.send(S.m_resize(o.width, o.height))
            return False
        self._resize = GLib.timeout_add(250, apply)

    def _fit(self):
        """While the phone catches up with a resize, its picture keeps its shape; once it's within a few pixels, fill."""
        fw, fh = self.frame
        w, h = self.picture.get_width(), self.picture.get_height()
        if self.o.flex and fw and w and h:
            self.picture.set_content_fit(Gtk.ContentFit.FILL if S.same_shape(fw, fh, w, h) else Gtk.ContentFit.CONTAIN)

    def _active(self, *_):
        if self.window.is_active() and self.session and self.session.control:
            self._push_clipboard(False)
            self._poke()

    # ---- Input

    def send(self, data):
        if self.o.mode != "camera":
            self._outbox.put(data)

    def _sender(self):
        while True:
            d = self._outbox.get()
            s = self.session
            if s:
                s.send(d)

    def _point(self, x, y, clamp=True):
        """Widget → video pixels."""
        fw, fh = self.frame
        w, h = self.picture.get_width(), self.picture.get_height()
        if not fw or not w or not h:
            return None
        if self.picture.get_content_fit() == Gtk.ContentFit.FILL:
            px, py = x * fw / w, y * fh / h
        else:
            k = min(w / fw, h / fh)
            px, py = (x - (w - fw * k) / 2) / k, (y - (h - fh * k) / 2) / k
        if not clamp and not (0 <= px < fw and 0 <= py < fh):
            return None
        return int(min(max(px, 0), fw - 1)), int(min(max(py, 0), fh - 1))

    def _timed(self, msg, ctl):
        t = ctl.get_current_event_time() if self.o.smooth else 0
        self.send(S.m_timed(t, msg) if t else msg)

    def _touch(self, action, x, y, ctl):
        if action == S.DOWN:
            p = self._point(x, y, clamp=False)
        else:
            p = self._point(x, y)
        if p is None or (action != S.DOWN and self._press is None):
            return
        self._press = None if action == S.UP else p
        self._timed(S.m_touch(action, *p, *self.frame), ctl)

    def _input(self):
        pic = self.picture
        drag = Gtk.GestureDrag(button=1)
        start = [0, 0]

        def begin(g, x, y):
            pic.grab_focus()
            start[:] = x, y
            self._touch(S.DOWN, x, y, g)
        drag.connect("drag-begin", begin)
        drag.connect("drag-update", lambda g, dx, dy: self._touch(S.MOVE, start[0] + dx, start[1] + dy, g))
        drag.connect("drag-end", lambda g, dx, dy: self._touch(S.UP, start[0] + dx, start[1] + dy, g))
        pic.add_controller(drag)
        # Right click is Back, middle click Home, a mouse's back button Back too (as in scrcpy).
        for button, code in ((3, None), (2, 3), (8, None)):
            c = Gtk.GestureClick(button=button)
            for name, act in (("pressed", S.DOWN), ("released", S.UP)):
                c.connect(name, lambda _g, _n, _x, _y, a=act, k=code: self.send(S.m_key(a, k) if k else S.m_back(a)))
            pic.add_controller(c)

        at = [0, 0]
        motion = Gtk.EventControllerMotion()
        motion.connect("motion", lambda _c, x, y: at.__setitem__(slice(None), (x, y)))
        pic.add_controller(motion)
        scroll = Gtk.EventControllerScroll(flags=Gtk.EventControllerScrollFlags.BOTH_AXES)

        def scrolled(c, dx, dy):
            if c.get_current_event_state() & Gdk.ModifierType.CONTROL_MASK and c.get_unit() == Gdk.ScrollUnit.WHEEL:
                return self._wheel_zoom(at, dy, c)
            k = 1 if c.get_unit() == Gdk.ScrollUnit.WHEEL else 1 / 20   # Android wants wheel notches
            self._scroll[0] += dx * k
            self._scroll[1] -= dy * k
            p = self._point(*at)
            if p and max(map(abs, self._scroll)) >= 0.05:
                self._timed(S.m_scroll(*p, *self.frame, *self._scroll), c)
                self._scroll = [0.0, 0.0]
            return True
        scroll.connect("scroll", scrolled)
        pic.add_controller(scroll)

        # Touchpad pinch → two fingers.
        zoom = Gtk.GestureZoom()
        zoom.connect("begin", lambda g, _s: self._pinch_step(S.DOWN, at, 1.0, g))
        zoom.connect("scale-changed", lambda g, k: self._pinch_step(S.MOVE, at, k, g))
        for end in ("end", "cancel"):
            zoom.connect(end, lambda g, _s: self._pinch_step(S.UP, at, None, g))
        pic.add_controller(zoom)

        # Typing goes through the desktop's input method: dead keys, compose, the emoji picker, IBus.
        im = self.im = Gtk.IMMulticontext()
        im.set_client_widget(pic)
        im.connect("commit", lambda _i, text: self._type(text))
        keys = Gtk.EventControllerKey()
        keys.set_im_context(im)
        keys.connect("key-pressed", self._key, S.DOWN)
        keys.connect("key-released", self._key, S.UP)
        pic.add_controller(keys)

        drop = Gtk.DropTarget.new(Gdk.FileList, Gdk.DragAction.COPY)
        drop.connect("drop", lambda _t, files, x, y: self._dropped([f.get_path() for f in files.get_files() if f.get_path()], x, y))
        pic.add_controller(drop)

    def _pinch_step(self, action, at, scale, ctl):
        if action == S.DOWN:
            p = self._point(*at)
            if not p or self._pinch:
                return
            self._pinch = [p, 1.0]
        if not self._pinch:
            return
        if scale:
            self._pinch[1] = min(8, max(0.2, scale))
        (cx, cy), k = self._pinch
        fw, fh = self.frame
        r = fw * 0.12 * k
        for i, x in enumerate((cx - r, cx + r)):
            self._timed(S.m_touch(action, int(min(max(x, 0), fw - 1)), cy, fw, fh, 0xFFFFFFFFFFFFFFF6 - i), ctl)
        if action == S.UP:
            self._pinch = None

    def _wheel_zoom(self, at, dy, ctl):
        """Ctrl+wheel: a short pinch per notch."""
        end = 0.75 if dy > 0 else 1.33
        self._pinch_step(S.DOWN, at, 1.0, ctl)
        for i in range(1, 5):
            self._pinch_step(S.MOVE, at, 1 + (end - 1) * i / 4, ctl)
        self._pinch_step(S.UP, at, None, ctl)
        return True

    def _key(self, _c, val, _code, state, action):
        M = Gdk.ModifierType
        ctrl, shift, alt = state & M.CONTROL_MASK, state & M.SHIFT_MASK, state & M.ALT_MASK
        meta = (0x41 if shift else 0) | (0x12 if alt else 0) | (CTRL if ctrl else 0)
        if val in KEYS:
            self.send(S.m_key(action, KEYS[val], 0, meta))
            return True
        ch = Gdk.keyval_to_unicode(Gdk.keyval_to_lower(val))
        if ctrl and not alt and ord("a") <= ch <= ord("z"):
            if action == S.UP:
                return True
            c = chr(ch)
            if c == "v" and not shift:
                self._push_clipboard(True)
            elif c in "cx" and not shift:
                self.send(S.m_get_clipboard(1 if c == "c" else 2))
            else:
                self.send(S.m_press(29 + ch - ord("a"), meta))
            return True
        return False

    def _type(self, text):
        text = "".join(c for c in text if ord(c) >= 0x20 and ord(c) != 0x7F)
        if not text:
            return
        if self.typer and not self.o.tunnel and (not text.isascii() or self.typer.pending):
            self.typer.type(text, (self.session.display_id or 0) if self.o.mode == "app" else 0)
        else:
            self.send(S.m_text(text))

    def _typing_said(self, text):
        note(f"[viewer] {text}")
        if text.endswith(": off") and not self._typing_hint:
            self._typing_hint = True
            self.toast("To type accents and emoji, turn on Portoid on the phone: Settings → Accessibility")

    def _shortcuts(self):
        """Alt and function keys: plain Ctrl+letter belongs to the Android app."""
        def add(name, accels, fn):
            a = Gio.SimpleAction.new(name, None)
            a.connect("activate", lambda *_: fn())
            self.add_action(a)
            self.set_accels_for_action(f"app.{name}", accels)
        add("close", ["<Ctrl>q", "<Ctrl>w"], self._close)
        add("fullscreen", ["F11"], lambda: self.window.unfullscreen() if self.window.is_fullscreen() else self.window.fullscreen())
        if self.o.mode == "camera":
            add("switch", ["<Ctrl><Shift>f"], self._switch_camera)
            add("rotate", ["<Ctrl>r"], self._rotate_camera)
        else:
            add("back", ["<Alt>Left"], lambda: self.send(S.m_back(S.DOWN) + S.m_back(S.UP)))
            add("home", ["<Alt>Home"], lambda: self.send(S.m_press(3)))
            add("recents", ["<Alt>Up"], lambda: self.send(S.m_press(187)))

    # ---- Clipboard

    def _push_clipboard(self, paste):
        def got(clip, res):
            try:
                text = clip.read_text_finish(res)
            except GLib.Error:
                return
            if not text or (not paste and text == self.clip_seen):
                return
            self.clip_seen = text
            self.clip_seq += 1
            self.send(S.m_set_clipboard(self.clip_seq, text, paste))
        clip = self.window.get_clipboard()
        # What a password manager put there stays here, unless it's pasted on purpose.
        if paste or not clip.get_formats().contain_mime_type("x-kde-passwordManagerHint"):
            clip.read_text_async(None, got)

    def _clipboard_from_phone(self, text):
        if text != self.clip_seen:
            self.clip_seen = text
            self.window.get_clipboard().set(text)

    # ---- Files dropped on the window

    def _dropped(self, paths, x, y):
        if self.o.tunnel:
            self.toast("Dropping files needs Wireless debugging or USB")
            return False
        if not paths:
            return False
        seat = Gdk.Display.get_default().get_default_seat()
        alt = bool(seat.get_keyboard().get_modifier_state() & Gdk.ModifierType.ALT_MASK) if seat.get_keyboard() else False
        what = Path(paths[0]).name if len(paths) == 1 else f"{len(paths)} files"
        self.toast(f"Sending {what}…")
        bg(self._send_files, paths, self._point(x, y), self.frame, alt, done=lambda m: self.toast(m or f"Couldn’t send {what}"))
        return True

    def _send_files(self, paths, at, frame, share):
        o, s = self.o, self.session
        said = []
        apks = [p for p in paths if p.lower().endswith(".apk")]
        rest = [p for p in paths if p not in apks]
        for p in apks:
            ok = "Success" in adb(o.serial, "install", "-r", p, timeout=300).all
            said.append(f"{'Installed' if ok else 'Couldn’t install'} {Path(p).name}")
        if rest and o.mode == "app" and s.display_id is not None:
            what = Path(rest[0]).name if len(rest) == 1 else f"{len(rest)} files"
            names = s.store(rest)
            if not names:
                said.append(f"Couldn’t send {what}")
            elif not share and at and s.drag_in(names, at[0] * o.width // frame[0], at[1] * o.height // frame[1]):
                said.append(f"Dropped {what} into {o.name}")
            elif s.share_in(names):
                said.append(f"Sharing {what}")
            else:
                said.append(f"{o.name} didn’t take {what}")
        else:
            for p in rest:
                remote = "/sdcard/Download/" + Path(p).name
                if adb(o.serial, "push", p, remote, timeout=1800).ok:
                    self.send(S.m_scan_file(remote))
                    said.append(f"Sent {Path(p).name} to Downloads")
                else:
                    said.append(f"Couldn’t send {Path(p).name}")
        return "\n".join(said)

    # ---- Connection

    def _connect(self):
        s = ServerSession(self.o, self._server_line)
        self.session = s
        try:
            s.start()
        except (S.SessionError, TunnelError, OSError) as e:
            if not self.stopping:
                note(f"ERROR: {e}")
                main(self._fail)
            return
        if self.o.mode != "camera":
            self.typer = Typer(self.o.serial, lambda t: self.send(S.m_text(t)), self._typing_said)
        if not self.o.tunnel:
            self.hardware = adb(self.o.serial, "get-serialno").out.strip()
        threading.Thread(target=self._watchdog, daemon=True).start()
        self._run(s, self.o.restart)

    def _fail(self):
        self._stop()
        os._exit(1)

    def _run(self, s, restart):
        o = self.o
        if s.control:
            threading.Thread(target=S.read_messages, args=(s.control, lambda t: main(self._clipboard_from_phone, t)), daemon=True).start()
        if o.mode == "app":
            if o.move_task:
                task, o.move_task = o.move_task, 0
                threading.Thread(target=self._move_task, args=(s, task), daemon=True).start()
            else:
                s.send(S.m_start_app(("+" if restart else "") + o.package))
            main(self._poke)
        if s.audio:
            threading.Thread(target=self._read_audio, args=(s,), daemon=True).start()
        self._read_video(s)

    def _move_task(self, s, task):
        """Bring an app's existing task (opened from another window) here, keeping its page."""
        for _ in range(50):
            if s.display_id is not None:
                break
            time.sleep(0.1)
        d = s.display_id
        if d is not None:
            if self.o.tunnel:
                st = self.o.tunnel.open(f"move-task {task} {d}")
                ok = st.read() == b"done"
                st.close()
            else:
                r = sh(self.o.serial, f"am display move-stack {task} {d}")
                ok = r.ok and "exception" not in r.all.lower()
            note(f"[viewer] moved task {task} to display {d}: {ok}")
            if ok:
                return
        s.send(S.m_start_app(self.o.package))

    def _server_line(self, line):
        if "INFO: Display empty" in line and self.o.mode == "app":
            main(self._close)   # Back from the app's first screen, or it finished
        m = re.search(r"Other app task: (\d+) (\S+)", line)
        if m:
            note(f"[handoff] {m[1]} {m[2]}")

    def _read_video(self, s):
        codec = read_exact(s.video, 4)
        self._matched = False
        if codec:
            ready = threading.Event()

            def make():
                if self.player:
                    self.player.stop()
                self.player = Player(codec, self._frame, lambda e: note(f"[viewer] video: {e}"))
                self.picture.set_paintable(self.player.paintable)
                ready.set()
            main(make)   # the sink's paintable has to be made on GTK's thread
            ready.wait()
            player = self.player
            while (h := read_exact(s.video, 12)) is not None:
                if h[0] & 0x80:
                    main(self._new_size, *struct.unpack(">II", h[4:]))
                    continue
                pts, n = struct.unpack(">QI", h)
                d = read_exact(s.video, n)
                if d is None:
                    break
                player.push(d, pts & ((1 << 61) - 1), bool(pts & (1 << 62)))
        main(self._lost, s)

    def _new_size(self, w, h):
        old, self.frame = self.frame, (w, h)
        if self.o.flex:
            self._fit()
            if not self._matched:   # a resize while connecting had no one to go to
                self._matched = True
                if (w, h) != (self.o.width, self.o.height):
                    self.send(S.m_resize(self.o.width, self.o.height))
            return
        if not w or not h:
            return
        # The phone turned or unfolded, or this is the first picture: fit the window to it.
        ow, oh = self.picture.get_width(), self.picture.get_height()
        if old != (0, 0) and abs(old[0] / old[1] - w / h) < 0.02 or self.window.is_maximized() or not ow or not oh:
            return
        long = max(ow, oh)
        nw, nh = (long, long * h / w) if w > h else (long * w / h, long)
        g = Gdk.Display.get_default().get_monitor_at_surface(self.window.get_surface()).get_geometry()
        k = min(1, (g.height * 0.9 - BAR) / nh, g.width * 0.9 / nw)
        self.window.set_default_size(round(nw * k), round(nh * k) + (0 if self.o.under_titlebar else BAR))

    def _read_audio(self, s):
        codec = read_exact(s.audio, 4)
        if codec != b"\0raw":
            note(f"[viewer] audio unavailable ({codec!r})")
            return
        self.sound = out = AudioOut(self.o.name)
        while (h := read_exact(s.audio, 12)) is not None:
            pts, n = struct.unpack(">QI", h)
            d = read_exact(s.audio, n)
            if d is None:
                break
            if not pts & (1 << 62):
                out.push(d)
        out.stop()

    # ---- Each frame (on GStreamer's thread)

    def _frame(self, f):
        now = time.monotonic()
        self.frames += 1
        self.last_frame = now
        if self.frames == 1:
            note(f"[timing] first frame {int((now - self.launched) * 1000)} ms after launch")
            main(self.show_status, None)
        if not f.planar:
            return
        if self.o.mode == "app" and now - self._last_black > 0.5:
            self._last_black = now
            self.black = f.rows([f.height * i // 10 for i in range(1, 10)])[2] < 0.02
            if self.black and not self.protected and now - self._protected_check > 10:
                self._protected_check = now
                threading.Timer(1, self._check_protected).start()
            elif not self.black and self.protected:
                self.protected = False
                main(self.notice.set_visible, False)
        if self.o.mode != "camera" and now - self._last_colour > 0.35:
            self._last_colour = now
            colour, _, top = f.rows([1, 3])
            title, cover = True, False
            inset = self.o.top_inset * f.height // max(self.o.height, 1)
            if inset > 8:
                # The title only where the strip behind it is plain (nothing of the app's under it).
                _, lo, hi = f.rows([inset // 4, inset // 2, inset * 3 // 4])
                title = hi - lo < 0.12
                if top < 0.04:   # the app left its cutout black: paint it like the app's own top edge
                    colour, cover = f.rows([inset + 2, inset + 4])[0], True
            main(self._tint, colour, cover, title)

    def _tint(self, c, cover, title):
        key = (tuple(round(v * 255) for v in c), cover, title)
        if key == self._bar_css or self.notice.get_visible():
            return
        self._bar_css = key
        r, g, b = key[0]
        paint = cover or not self.o.under_titlebar
        self._bar_provider.load_from_string(
            f"window.phone .bar {{ background: {f'rgb({r},{g},{b})' if paint else 'none'}; transition: background 200ms; }}"
            f"window.phone {{ background: rgb({r},{g},{b}); }}")
        dark = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2] < 0.5
        self._bar_box.set_css_classes(["bar", "over-dark" if dark else "over-light"])
        self.title.set_visible(title or not self.o.under_titlebar)

    def _check_protected(self):
        """Still black: is a protected window (FLAG_SECURE) up here? Android draws those black anywhere but
        on the phone's own screen."""
        s = self.session
        if not self.black or self.protected or self.o.tunnel or not s or s.display_id is None:
            return
        owner, here = None, False
        for l in map(str.strip, sh(self.o.serial, "dumpsys window windows").out.splitlines()):
            if l.startswith("Window #"):
                owner, here = None, False
            elif l.startswith("mDisplayId="):
                here = l.startswith(f"mDisplayId={s.display_id} ")
            elif l.startswith("mOwnerUid=") and "package=" in l:
                owner = l.split("package=")[1].split()[0]
            elif here and owner and l.startswith("fl=") and " SECURE" in l and self.black:
                self.protected = True
                name = self.o.name if owner == self.o.package else owner
                main(self.show_notice, "security-high-symbolic", "Protected screen",
                     f"{name} is showing a screen that Android only allows on the phone itself.\n\n"
                     "Finish on your phone, or right-click to go back.")
                return

    # ---- Keeping it alive

    def _poke(self):
        if self.o.mode == "app" and self.session:
            bg(self.session.wake_display)
            self.send(S.m_press(0))

    def _tick(self):
        """While the phone is locked its virtual displays sleep after ~10 s; a key press the app ignores
        counts as activity there. A second line of defence behind the wake lock."""
        if self.o.mode == "app" and not self.reconnecting and self.window.is_active():
            self.send(S.m_press(0))
        return not self.stopping

    def _watchdog(self):
        """A dropped Wi-Fi link often leaves the stream open but silent. When no frame has come for a while,
        ask the phone something trivial; two misses in a row mean the link is gone."""
        misses = 0
        while not self.stopping:
            time.sleep(4)
            if self.reconnecting or not self.frames or time.monotonic() - self.last_frame < 6:
                misses = 0
                continue
            if self.o.tunnel:
                try:
                    self.o.tunnel.find_phone()
                    ok = True
                except TunnelError:
                    ok = False
            else:
                ok = sh(self.o.serial, "echo ok", timeout=3).out.strip() == "ok"
            misses = 0 if ok else misses + 1
            if misses >= 2:
                misses = 0
                note("[viewer] watchdog: the phone doesn't answer")
                main(self._lost, self.session)

    def _lost(self, s):
        if self.stopping or self.reconnecting or s is not self.session:
            return
        if not self.frames:
            note("ERROR: The phone closed the connection.")
            self._fail()
        self._reconnect("Reconnecting to the phone…")

    def _reconnect(self, text):
        self.reconnecting = True
        self.show_status(text)
        threading.Thread(target=self._reconnect_loop, daemon=True).start()

    def _reconnect_loop(self):
        note("[viewer] reconnecting")
        self.session.stop()
        attempt = 0
        while not self.stopping:
            self._find_phone_again(attempt)
            s = ServerSession(self.o, self._server_line)
            try:
                s.start()
            except (S.SessionError, TunnelError, OSError) as e:
                note(f"[viewer] reconnect {attempt} failed: {e}")
                s.stop()
                if attempt == 7:
                    main(self.show_status, "Waiting for the phone… Check it’s on the same Wi-Fi, or plug in a cable.")
                time.sleep(min(1.6 ** attempt, 6))
                attempt += 1
                continue
            self.session, self.reconnecting = s, False
            main(self.show_status, None)
            self._run(s, False)
            return

    def _find_phone_again(self, attempt):
        o = self.o
        if o.tunnel:
            try:
                o.tunnel.find_phone()
            except TunnelError:
                o.tunnel = self._ask_tunnel() or o.tunnel
            return
        if ":" in o.serial:
            adb("", "connect", o.serial, timeout=5)
        if adb(o.serial, "get-state", timeout=4).out.strip() == "device":
            return
        for line in adb("", "devices").out.splitlines()[1:]:
            serial, _, state = line.partition("\t")
            if state == "device" and adb(serial, "get-serialno", timeout=4).out.strip() == self.hardware:
                note(f"[viewer] phone moved from {o.serial} to {serial}")
                o.serial = serial
                if self.typer:
                    main(self.typer.retarget, serial)
                return
        if attempt >= 2 and o.mode == "app" and o.can_tunnel:
            o.tunnel = self._ask_tunnel()

    def _ask_tunnel(self):
        while not self._tunnel_answer.empty():
            self._tunnel_answer.get()
        note("[tunnel] wanted")
        try:
            return Tunnel(self._tunnel_answer.get(timeout=20))
        except (queue.Empty, TunnelError):
            return None

    def _commands(self):
        for line in sys.stdin:
            word, _, rest = line.strip().partition(" ")
            if word == "tunnel":
                self._tunnel_answer.put(rest)
            else:
                main(self._command, word, rest)

    def _command(self, word, rest):
        if word == "focus":
            if rest:
                self.window.set_startup_id(rest)
            self.window.present()
        elif word == "close":
            self._close()
        elif word == "unlock":
            self._unlock_state(rest)

        elif os.environ.get("PORTOID_TESTS"):
            self._test(word, rest.split(" ", 2))

    def _test(self, word, a):
        """Testing: drive the window from stdin, as a person would, and see what it shows."""
        if word == "snapshot":
            from .base import snapshot
            snapshot(self.window, a[0])
        elif word == "tap":   # fractions of the window
            x, y = float(a[0]) * self.frame[0], float(a[1]) * self.frame[1]
            self.send(S.m_touch(S.DOWN, int(x), int(y), *self.frame) + S.m_touch(S.UP, int(x), int(y), *self.frame))
        elif word == "type":
            self._type(" ".join(a))
        elif word == "size":
            self.window.set_default_size(int(a[0]), int(a[1]))
        elif word == "drop":
            self._dropped([a[2]], float(a[0]) * self.picture.get_width(), float(a[1]) * self.picture.get_height())
        elif word == "cut":   # lose the connection
            self.session.stop()

    def _unlock_state(self, state):
        if self._unlock_hide:
            GLib.source_remove(self._unlock_hide)
            self._unlock_hide = 0
        self.protected = False
        name = self.o.name
        if state == "confirm":
            self.show_notice("auth-fingerprint-symbolic", "Unlocking your phone",
                             f"{name} is asking for your fingerprint. Confirm it’s you here to answer with your phone’s PIN.")
        elif state == "entering":
            self.show_notice("changes-allow-symbolic", "Unlocking your phone", f"Entering your PIN for {name}…")
        elif state == "sensor":
            self.show_notice("auth-fingerprint-symbolic", "Touch your phone’s sensor",
                             f"{name} is asking for your fingerprint on the phone’s screen.")

            def hide():
                self._unlock_hide = 0
                self.notice.set_visible(False)
                return False
            self._unlock_hide = GLib.timeout_add_seconds(20, hide)
        else:
            self.notice.set_visible(False)

    # ---- Camera

    def _camera_changed(self, text):
        o = self.o
        o.rotation = prefs["cameraRotation"].get(f"{o.follow == 'off'}.{o.camera}", 0)
        if self.session and not self.reconnecting:
            self._reconnect(text)

    def _switch_camera(self):
        self.o.camera = "back" if self.o.camera == "front" else "front"
        self._camera_changed("Switching camera…")

    def _rotate_camera(self):
        o = self.o
        prefs["cameraRotation"] = {**prefs["cameraRotation"], f"{o.follow == 'off'}.{o.camera}": (o.rotation + 90) % 360}
        self._camera_changed("Rotating…")

    def _cycle_follow(self):
        self.o.follow = {"off": "turn", "turn": "level"}.get(self.o.follow, "off")
        prefs["cameraFollow"] = self.o.follow
        self._camera_changed({"turn": "Turning with the phone…", "level": "Keeping the horizon level…"}.get(self.o.follow, "Fixing the picture…"))

    # ---- The end

    def _close(self, *_):
        if not self.stopping:
            if not self.window.is_maximized() and not self.window.is_fullscreen():
                prefs["windowSizes"] = {**prefs["windowSizes"], self.o.package: [self.window.get_width(), self.window.get_height()]}
            self.window.set_visible(False)
            bg(self._stop, done=lambda _r: os._exit(0))
            GLib.timeout_add_seconds(5, lambda: os._exit(0))
        return True

    def _stop(self):
        self.stopping = True
        if self.typer:
            self.typer.stop()
        if self.session:
            self.session.stop()


def options(argv):
    p = argparse.ArgumentParser(prog="portoid viewer")
    p.add_argument("--serial", required=True)
    p.add_argument("--package", default="")
    p.add_argument("--name", default="")
    p.add_argument("--mode", default="app", choices=["app", "mirror", "camera"])
    p.add_argument("--dpi", type=int, default=420)
    p.add_argument("--bitrate", type=int, default=6_000_000)
    p.add_argument("--max-size", type=int, default=0)
    p.add_argument("--codec", default="h264", choices=["h264", "h265"])
    for f in ("flex", "under-titlebar", "keep", "decorations", "restart", "audio", "can-tunnel", "no-smooth", "no-ime-local", "tunnel"):
        p.add_argument("--" + f, action="store_true")
    p.add_argument("--move-task", type=int, default=0)
    return p.parse_args(argv)


def run(argv):
    a = options(argv)
    app = a.mode == "app"
    o = Options(serial=a.serial, package=a.package or f"portoid.{a.mode}", mode=a.mode, dpi=a.dpi, bitrate=a.bitrate,
                codec=a.codec, max_size=a.max_size, flex=a.flex and app, under_titlebar=a.under_titlebar and app,
                keep=a.keep, decorations=a.decorations, restart=a.restart, audio=a.audio, can_tunnel=a.can_tunnel,
                move_task=a.move_task, smooth=not a.no_smooth, ime_local=not a.no_ime_local)
    o.name = a.name or {"mirror": "Phone screen", "camera": "Phone camera"}.get(a.mode, a.package)
    if a.mode == "camera":
        o.follow = prefs["cameraFollow"]
        o.rotation = prefs["cameraRotation"].get(f"{o.follow == 'off'}.{o.camera}", 0)
    if a.tunnel:   # its address and key come on stdin, not on the command line
        o.tunnel, o.can_tunnel = Tunnel(sys.stdin.readline().strip().removeprefix("tunnel ")), True
    GLib.set_application_name(o.name)
    return Viewer(o, f"{APP_ID}.app.{o.package}", None).run([])
