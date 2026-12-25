"""The launcher: the phone's apps, what's open, and the phone itself, in one window. It keeps running in the
background when the window closes, for notifications, calls and the clipboard."""
import os
import signal
import sys

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gdk, Gio, GLib, Gtk, Pango  # noqa: E402

from . import ble, settings, unlock  # noqa: E402
from .apps import CAMERA, ICONS, SCREEN, App  # noqa: E402
from .base import APP_ID, bg, log, main, prefs  # noqa: E402
from .calls import pretty  # noqa: E402
from .hub import Hub  # noqa: E402

CSS = """
.tile { padding: 8px 4px; border-radius: 12px; }
.tile label { font-size: 0.82em; }
.heading-small { font-size: 0.8em; font-weight: 700; opacity: .6; }
.thumb { border-radius: 8px; padding: 0; }
.dot { background: @accent_bg_color; border-radius: 99px; min-width: 6px; min-height: 6px; }
.media { padding: 8px 10px; }
/* Adwaita's own spacing, for desktop themes that leave it out */
list.boxed-list > row box.header { min-height: 44px; border-spacing: 12px; margin: 0 12px; }
preferencespage clamp > box { margin: 18px 12px; border-spacing: 18px; }
"""


def icon_image(hub, pkg, size):
    p = hub.catalog.icon(pkg)
    if p:
        return Gtk.Image(file=str(p), pixel_size=size)
    return Gtk.Image(icon_name={SCREEN.package: "portoid-phone-symbolic", CAMERA.package: "camera-photo-symbolic"}.get(pkg, "application-x-executable"), pixel_size=size)


def flat(icon, tip, fn, **kw):
    b = Gtk.Button(icon_name=icon, tooltip_text=tip, css_classes=["flat"], valign=Gtk.Align.CENTER, **kw)
    b.connect("clicked", lambda _b: fn())
    return b


def clear(box):
    while (c := box.get_first_child()):
        box.remove(c)


class Launcher(Adw.Application):
    def __init__(self):
        super().__init__(application_id=APP_ID, flags=Gio.ApplicationFlags.HANDLES_COMMAND_LINE)
        self.hub = self.window = None
        self._rebuild = 0
        self._toast_later = None

    # ---- Starting, and what the command line asks for

    def do_startup(self):
        Adw.Application.do_startup(self)
        self.hold()   # keep running with no window open
        p = Gtk.CssProvider()
        p.load_from_string(CSS)
        Gtk.StyleContext.add_provider_for_display(Gdk.Display.get_default(), p, 600)
        Gtk.IconTheme.get_for_display(Gdk.Display.get_default()).add_search_path(str(ICONS.parent))
        self.hub = Hub(self)
        self.hub.watch(self._changed)
        for name, fn, keys in (("settings", self._settings, ["<Ctrl>comma"]), ("pair", self._pair, []), ("refresh", lambda: self.hub.refresh(True), ["<Ctrl>r"]),
                               ("wifi", self._share_wifi, []), ("ring", lambda: self.hub.ring(), []), ("quit", self._quit, ["<Ctrl>q"]),
                               ("dial", lambda: self.hub.calls.dialler("", self.show()), ["<Ctrl>d"]), ("close", lambda: self.window.close(), ["<Ctrl>w"]),
                               ("message", lambda: self.hub.windows.message(), [])):
            a = Gio.SimpleAction.new(name, None)
            a.connect("activate", lambda *_a, f=fn: f())
            self.add_action(a)
            self.set_accels_for_action(f"app.{name}", keys)
        for sig in (signal.SIGINT, signal.SIGTERM):
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, sig, self._quit)
        self.hub.start()

    def do_command_line(self, cl):
        args = cl.get_arguments()[1:]
        word, rest = (args[0], args[1:]) if args else ("", [])
        token = cl.get_environ() and GLib.environ_getenv(cl.get_environ(), "XDG_ACTIVATION_TOKEN")
        hub = self.hub
        hub.desk.token = token or ""
        if word.startswith("tel:"):
            word, rest = "call", [word[4:]]
        elif word.startswith("portoid://"):   # portoid://open/<package>: any page may link here, so only what opens a window
            what, _, arg = word[10:].partition("/")
            word, rest = (what, [arg]) if what in ("open", "screen") else ("", [])
        if word == "open" and rest:
            self._when_ready(lambda: hub.windows.open(hub.catalog.by_package(rest[0]) or App(rest[0], rest[0]))
                             if self._known(rest[0]) else self.say(f"There’s no app {rest[0]} on the phone."))
        elif word in ("screen", "camera"):
            self._when_ready(lambda: hub.windows.open(SCREEN if word == "screen" else CAMERA))
        elif word == "send" and rest:
            cwd = cl.get_cwd() or "/"
            items = [r if r.startswith("/") or not os.path.exists(os.path.join(cwd, r)) else os.path.join(cwd, r) for r in rest]
            self._when_ready(lambda: hub.files.send(items))
        elif word == "call":
            hub.calls.dialler(GLib.uri_unescape_string("".join(rest), None) or "", self.show())
        elif word == "ring":
            self._when_ready(hub.ring)
        elif word == "settings":
            self._settings()
        elif word == "pair":
            self._pair()
        elif word == "quit":
            self._quit()
        elif word != "background":
            self.show()
        hub.desk.token = ""
        return 0

    def _known(self, pkg):
        return self.hub.catalog.by_package(pkg) is not None

    def _when_ready(self, fn):
        """Now, or as soon as the phone is found (Portoid may have just been started for this)."""
        left = [40]

        def wait():
            left[0] -= 1
            if self.hub.phone or left[0] <= 0:
                fn()
                return False
            return True
        if wait():
            GLib.timeout_add(500, wait)

    def _quit(self, *_):
        if self.window:
            self.window.set_visible(False)
        bg(self.hub.stop, done=lambda _r: os._exit(0))
        GLib.timeout_add_seconds(8, lambda: os._exit(0))
        return True

    # ---- The window

    def show(self):
        if not self.window:
            self._build()
        if self.hub.desk.token:
            self.window.set_startup_id(self.hub.desk.token)
        self.window.present()
        self.hub.window_shown()
        return self.window

    def say(self, text):
        """In the window if it's in front, else as a notification."""
        if self.window and self.window.is_active():
            self.toasts.add_toast(Adw.Toast(title=GLib.markup_escape_text(text), timeout=6))
        else:
            self.hub.desk.send("Portoid", text)

    def _build(self):
        w = self.window = Adw.ApplicationWindow(application=self, title="Portoid", default_width=420, default_height=720)
        w.set_size_request(340, 400)
        w.connect("close-request", self._closed)
        self.title = Adw.WindowTitle(title="Portoid")
        head = Adw.HeaderBar(title_widget=self.title)
        self.lock_button = flat("changes-allow-symbolic", "Unlock the phone", self._unlock, visible=False)
        head.pack_start(self.lock_button)
        self.phones_menu = Gio.Menu()
        self.switcher = Gtk.MenuButton(icon_name="view-more-horizontal-symbolic", tooltip_text="Other phones", menu_model=self.phones_menu, visible=False)
        head.pack_start(self.switcher)
        menu = Gio.Menu()
        for label, act in (("Make a Call…", "dial"), ("Messages", "message"), ("Share This Wi-Fi with the Phone", "wifi")):
            menu.append(label, f"app.{act}")
        low = Gio.Menu()
        for label, act in (("Pair a Phone…", "pair"), ("Refresh Apps and Icons", "refresh"), ("Settings", "settings"), ("Quit Portoid", "quit")):
            low.append(label, f"app.{act}")
        menu.append_section(None, low)
        head.pack_end(Gtk.MenuButton(icon_name="open-menu-symbolic", menu_model=menu, tooltip_text="Menu", primary=True))
        self.search = Gtk.SearchEntry(placeholder_text="Search apps and contacts", hexpand=True, margin_start=12, margin_end=12, margin_bottom=8)
        self.search.connect("search-changed", lambda *_: self._fill())
        self.search.connect("activate", lambda *_: self._first and self._first())
        self.search.connect("stop-search", lambda *_: self.search.set_text("") if self.search.get_text() else w.close())
        self.search.set_key_capture_widget(w)
        self.body = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6, margin_start=12, margin_end=12, margin_bottom=12)
        foot = Gtk.Box(spacing=6, homogeneous=True, margin_start=12, margin_end=12, margin_top=6, margin_bottom=6)
        self.hot = flat("network-wireless-hotspot-symbolic", "Turn on the phone’s hotspot and join it", self.hub.hotspot.toggle)
        self.bell = flat("audio-volume-high-symbolic", "Ring the phone (even on silent)", self.hub.ring)
        for b in (flat("portoid-phone-symbolic", "Phone screen", lambda: self.hub.windows.open(SCREEN)),
                  flat("camera-photo-symbolic", "Phone camera", lambda: self.hub.windows.open(CAMERA)),
                  flat("call-start-symbolic", "Make a call", lambda: self.hub.calls.dialler("", w)), self.hot, self.bell):
            foot.append(b)
        view = Adw.ToolbarView(content=Gtk.ScrolledWindow(child=self.body, hscrollbar_policy=Gtk.PolicyType.NEVER, vexpand=True))
        view.add_top_bar(head)
        view.add_top_bar(self.search)
        self.footer = foot
        view.add_bottom_bar(foot)
        self.toasts = Adw.ToastOverlay(child=view)
        w.set_content(self.toasts)
        drop = Gtk.DropTarget.new(Gdk.FileList, Gdk.DragAction.COPY)
        drop.connect("drop", lambda _t, f, _x, _y: self.hub.files.send([x.get_path() for x in f.get_files() if x.get_path()]) or True)
        w.add_controller(drop)
        self._fill()
        self._header()

    def _closed(self, *_):
        self.window.set_visible(False)
        self.search.set_text("")
        return True

    def _changed(self, what):
        if not self.window:
            return
        if what in ("phone", "battery", "link", "hotspot"):
            self._header()
        if what != "battery" and not self._rebuild:   # bursts become one rebuild
            def go():
                self._rebuild = 0
                if self.window.is_visible():
                    self._fill()
                return False
            if what != "phone" or self._state() != self._shown:
                self._rebuild = GLib.timeout_add(120, go)

    def _state(self):
        h = self.hub
        return (h.phone and h.phone.serial, h.problem, h.can_pair, h.link.connected)

    def _header(self):
        h, t = self.hub, self.hub.phone
        self.title.set_title(t.title if t else h.link.name or "Portoid")
        parts = []
        if h.battery:
            parts.append(h.battery.text)
        if t:
            parts.append(t.label)
        elif h.link.connected:
            parts.append("Bluetooth")
        self.title.set_subtitle(" · ".join(parts) or "Not connected")
        s = h.stats
        self.title.set_tooltip_text(f"CPU {s['cpu']:.0%} ({s['mine']:.0%} for Portoid) · Memory {s['ram']:.0%} · Storage {s['disk']:.0%}" if s else None)
        self.lock_button.set_visible(bool(t and not t.is_tunnel and h.locked))
        self.hot.set_tooltip_text(h.hotspot.status or ("Turn off the phone’s hotspot" if h.hotspot.joined else "Turn on the phone’s hotspot and join it"))
        self.hot.set_sensitive(not h.hotspot.busy)
        for b, on in ((self.hot, h.hotspot.joined), (self.bell, h.ringing)):
            (b.add_css_class if on else b.remove_css_class)("accent")
        self.bell.set_tooltip_text("Stop ringing" if h.ringing else "Ring the phone (even on silent)")
        if h.hotspot.status and h.hotspot.status != getattr(self, "_hot_said", ""):
            self.say(h.hotspot.status)
        self._hot_said = h.hotspot.status
        self.switcher.set_visible(len(h.phones) > 1)
        self.phones_menu.remove_all()
        for i, p in enumerate(h.phones):
            name = f"phone{i}"
            a = Gio.SimpleAction.new(name, None)
            a.connect("activate", lambda *_a, p=p: h.choose(p))
            self.add_action(a)
            self.phones_menu.append(p.title, f"app.{name}")

    # ---- What's in it

    def _fill(self):
        h, box, q = self.hub, self.body, self.search.get_text().strip()
        self._shown, self._first = self._state(), None
        clear(box)
        if not h.phone:
            self._no_phone(box)
            if not h.catalog.apps:
                return
        if q:
            return self._results(box, q)
        if h.media.active:
            box.append(self._now_playing())
        cat = h.catalog
        pinned = [a for a in map(cat.by_package, prefs["pinned"]) if a]
        if h.windows.sessions:
            self._head(box, "Open")
            self._tiles(box, [s.app for s in h.windows.sessions], closable=True)
        if pinned:
            self._head(box, "Pinned")
            self._tiles(box, pinned)
        if (often := cat.frequent()):
            self._head(box, "Often used")
            self._tiles(box, often)
        if h.calls.contacts.recent:
            self._head(box, "Recent contacts")
            self._people(box)
        if prefs["showRecent"] and h.files.items:
            self._head(box, "Recent on phone")
            self._recent(box)
        if (all_ := cat.visible()):
            self._head(box, "All apps")
            box.append(self._list(all_))
        elif h.phone:
            box.append(Adw.StatusPage(title="Reading the Phone’s Apps…", child=Adw.Spinner()))

    def _head(self, box, text):
        box.append(Gtk.Label(label=text, xalign=0, margin_top=8, css_classes=["heading-small"]))

    def _no_phone(self, box):
        h = self.hub
        if h.link.connected:
            box.append(Adw.StatusPage(icon_name="bluetooth-active-symbolic", title="Connected over Bluetooth", css_classes=["compact"],
                                      description="Notifications, call alerts and media controls work. App windows need Wi-Fi or USB."))
            return
        s = Adw.StatusPage(icon_name="portoid-phone-symbolic", title="No Phone", description=GLib.markup_escape_text(h.problem), css_classes=["compact"])
        if h.can_pair:
            b = Gtk.Button(label="Pair a Phone…", css_classes=["pill", "suggested-action"], halign=Gtk.Align.CENTER, action_name="app.pair")
            s.set_child(b)
        box.append(s)

    def _tiles(self, box, apps, closable=False):
        f = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, homogeneous=True, min_children_per_line=4, max_children_per_line=8, activate_on_single_click=True)
        for a in apps:
            v = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
            v.append(icon_image(self.hub, a.package, 44))
            v.append(Gtk.Label(label=a.name, ellipsize=Pango.EllipsizeMode.END, max_width_chars=9))
            b = Gtk.Button(child=v, css_classes=["flat", "tile"], tooltip_text=a.name)
            b.connect("clicked", lambda _b, a=a: self.hub.windows.open(a))
            self._menu(b, a)
            f.append(b)
        box.append(f)

    def _list(self, apps):
        """Only as many rows as needed at first: a few hundred would make opening the window slow."""
        lst = Gtk.ListBox(css_classes=["boxed-list"], selection_mode=Gtk.SelectionMode.NONE)
        it = iter(apps)

        def more():
            for _ in range(20):
                a = next(it, None)
                if a is None:
                    return False
                lst.append(self._row(a))
            return lst.get_root() is not None or lst.get_parent() is None
        if more():
            GLib.idle_add(more)
        return lst

    def _row(self, a):
        cuts = self.hub.catalog.shortcuts.get(a.package)
        title = GLib.markup_escape_text(a.name)
        r = Adw.ExpanderRow(title=title) if cuts else Adw.ActionRow(title=title, activatable=True)
        r.add_prefix(icon_image(self.hub, a.package, 32))
        go = lambda *_: self.hub.windows.open(a)   # noqa: E731
        if self.hub.windows.find(a.package):
            r.add_suffix(Gtk.Box(css_classes=["dot"], valign=Gtk.Align.CENTER, tooltip_text="Open"))
        if cuts:
            r.add_suffix(flat("media-playback-start-symbolic", f"Open {a.name}", go))
            for sid, label in cuts:
                s = Adw.ActionRow(title=GLib.markup_escape_text(label), activatable=True)
                s.connect("activated", lambda _r, sid=sid: self._shortcut(a, sid))
                r.add_row(s)
        else:
            r.connect("activated", go)
        self._menu(r, a)
        return r

    def _shortcut(self, a, sid):
        t = self.hub.phone
        if t and not t.is_tunnel:
            self.hub.windows.open(a, then=lambda d: bg(self.hub.catalog.start_shortcut, t.serial, a.package, sid, d))

    def _menu(self, widget, a):
        """Right-click (or a long press)."""
        def show(_g, *at):
            x, y = at[-2:]
            h, pins = self.hub, prefs["pinned"]
            items = [("Open", lambda: h.windows.open(a)), ("Open with Sound", lambda: h.windows.open(a, audio=True, restart=bool(h.windows.find(a.package)))),
                     ("Restart App in New Window", lambda: h.windows.open(a, restart=True)),
                     ("Unpin" if a.package in pins else "Pin", lambda: prefs.__setitem__("pinned", [p for p in pins if p != a.package] if a.package in pins else [*pins, a.package]))]
            if (s := h.windows.find(a.package)):
                items.append(("Close Window", lambda: h.windows.close(s)))
            if prefs["underTitlebar"]:
                up = prefs["barAbove"]
                on = a.package in up
                items.append(("Draw Under the Title Bar" if on else "Title Bar Above App",
                              lambda: prefs.__setitem__("barAbove", [p for p in up if p != a.package] if on else [*up, a.package])))
            pop = Gtk.Popover(has_arrow=False, halign=Gtk.Align.START, css_classes=["menu"])
            v = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
            for label, fn in items:
                b = Gtk.Button(child=Gtk.Label(label=label, xalign=0), css_classes=["flat"])
                b.connect("clicked", lambda _b, fn=fn: (pop.popdown(), fn()))
                v.append(b)
            pop.set_child(v)
            pop.set_parent(widget)
            r = Gdk.Rectangle()
            r.x, r.y, r.width, r.height = int(x), int(y), 1, 1
            pop.set_pointing_to(r)
            pop.connect("closed", lambda p: GLib.idle_add(p.unparent))
            pop.popup()
        c = Gtk.GestureClick(button=3)
        c.connect("pressed", show)
        widget.add_controller(c)
        l = Gtk.GestureLongPress(touch_only=True)
        l.connect("pressed", show)
        widget.add_controller(l)

    def _results(self, box, q):
        k = q.casefold()
        apps = sorted((a for a in (*self.hub.catalog.apps, SCREEN, CAMERA) if k in a.name.casefold()),
                      key=lambda a: (not a.name.casefold().startswith(k), -self.hub.catalog.score(a.package), a.name.casefold()))
        people = self.hub.calls.contacts.search(q)
        if apps:
            self._first = lambda: self.hub.windows.open(apps[0])
            box.append(self._list(apps[:30]))
        if people:
            self._head(box, "Contacts")
            lst = Gtk.ListBox(css_classes=["boxed-list"], selection_mode=Gtk.SelectionMode.NONE)
            for p in people:
                r = Adw.ActionRow(title=GLib.markup_escape_text(p.name), subtitle=GLib.markup_escape_text(" · ".join(filter(None, (p.label, pretty(p.number))))))
                r.add_suffix(flat("mail-unread-symbolic", f"Message {p.name}", lambda n=p.number: self.hub.windows.message(n)))
                r.add_suffix(flat("call-start-symbolic", f"Call {p.name}", lambda n=p.number: self.hub.calls.dial(n)))
                lst.append(r)
            box.append(lst)
        if not apps and not people:
            box.append(Adw.StatusPage(icon_name="system-search-symbolic", title="Nothing Found", css_classes=["compact"]))

    def _now_playing(self):
        m = self.hub.media
        b = Gtk.Box(spacing=10, css_classes=["card", "media"])
        b.append(Gtk.Image(file=str(m.art), pixel_size=44) if m.art else icon_image(self.hub, m.app, 44))
        v = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, valign=Gtk.Align.CENTER, hexpand=True)
        v.append(Gtk.Label(label=m.title or "Playing", xalign=0, ellipsize=Pango.EllipsizeMode.END, css_classes=["heading"]))
        v.append(Gtk.Label(label=m.artist, xalign=0, ellipsize=Pango.EllipsizeMode.END, css_classes=["caption", "dim-label"]))
        b.append(v)
        b.append(flat("media-skip-backward-symbolic", "Previous", lambda: m.send("previous"), sensitive=m.previous))
        b.append(flat("media-playback-pause-symbolic" if m.playing else "media-playback-start-symbolic", "Pause" if m.playing else "Play", lambda: m.send("toggle")))
        b.append(flat("media-skip-forward-symbolic", "Next", lambda: m.send("next"), sensitive=m.next))
        return b

    def _people(self, box):
        row = Gtk.Box(homogeneous=True)
        for p in self.hub.calls.contacts.recent:
            v = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
            v.append(Adw.Avatar(size=40, text=p.name, show_initials=bool(p.name), custom_image=p.photo))
            v.append(Gtk.Label(label=p.name.split()[0] if p.name else p.title, ellipsize=Pango.EllipsizeMode.END, max_width_chars=8))
            # Opens a choice: a stray click should never place a call.
            pop = Gtk.Popover()
            c = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
            for label, fn in ((f"Call {p.title}", self.hub.calls.dial), (f"Message {p.title}", self.hub.windows.message)):
                b = Gtk.Button(label=label, css_classes=["flat"])
                b.connect("clicked", lambda _b, fn=fn, n=p.number, pop=pop: (pop.popdown(), fn(n)))
                c.append(b)
            pop.set_child(c)
            row.append(Gtk.MenuButton(child=v, popover=pop, css_classes=["flat", "tile"], tooltip_text=p.title))
        box.append(row)

    def _recent(self, box):
        row = Gtk.Box(spacing=6)
        for f in self.hub.files.items:
            thumb = self.hub.files.thumb(f)
            if thumb:
                child = Gtk.Picture.new_for_filename(str(thumb))
                child.set_content_fit(Gtk.ContentFit.COVER)
            else:
                ctype, _ = Gio.content_type_guess(f.name, None)
                child = Gtk.Image(gicon=Gio.content_type_get_icon(ctype), pixel_size=40)
            child.set_size_request(72, 72)
            b = Gtk.Button(child=child, css_classes=["flat", "thumb"], overflow=Gtk.Overflow.HIDDEN,
                           tooltip_text=f"{f.name} · {GLib.format_size(f.size)}\nDrag into any app, or click to save to Downloads")
            b.connect("clicked", lambda _b, f=f: self.hub.files.save(f))
            m = Gtk.GestureClick(button=3)
            m.connect("pressed", lambda _g, _n, _x, _y, f=f: self.hub.files.save(f, then_open=True))
            b.add_controller(m)
            d = Gtk.DragSource(actions=Gdk.DragAction.COPY)

            def prepare(_s, _x, _y, f=f):
                p = self.hub.files.local.get(f.key)
                return Gdk.ContentProvider.new_for_value(Gdk.FileList.new_from_list([Gio.File.new_for_path(str(p))])) if p and p.exists() else None
            d.connect("prepare", prepare)
            b.add_controller(d)
            row.append(b)
        box.append(Gtk.ScrolledWindow(child=row, vscrollbar_policy=Gtk.PolicyType.NEVER, min_content_height=84))

    # ---- Small windows and actions

    def ask_reply(self, app, title, body, send):
        w = Adw.Window(title=f"Reply · {app}", default_width=400, application=self)
        v = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin_start=16, margin_end=16, margin_bottom=16)
        v.append(Gtk.Label(label=title, xalign=0, css_classes=["heading"], ellipsize=Pango.EllipsizeMode.END))
        v.append(Gtk.Label(label=body[:400], xalign=0, wrap=True, wrap_mode=Pango.WrapMode.WORD_CHAR, css_classes=["dim-label"]))
        row = Gtk.Box(spacing=8)
        e = Gtk.Entry(placeholder_text="Reply", hexpand=True)
        b = Gtk.Button(label="Send", css_classes=["suggested-action"], sensitive=False)

        def go(*_):
            if e.get_text().strip():
                send(e.get_text())
                w.close()
        e.connect("changed", lambda *_: b.set_sensitive(bool(e.get_text().strip())))
        e.connect("activate", go)
        b.connect("clicked", go)
        row.append(e)
        row.append(b)
        v.append(row)
        view = Adw.ToolbarView(content=v)
        view.add_top_bar(Adw.HeaderBar())
        w.set_content(view)
        k = Gtk.ShortcutController()
        k.add_shortcut(Gtk.Shortcut.new(Gtk.ShortcutTrigger.parse_string("Escape"), Gtk.CallbackAction.new(lambda *_: w.close() or True)))
        w.add_controller(k)
        if self.hub.desk.token:
            w.set_startup_id(self.hub.desk.token)
        w.present()
        e.grab_focus()

    def _settings(self):
        settings.dialog(self.hub).present(self.show())

    def _pair(self):
        settings.pair_dialog(self.hub).present(self.show())

    def _share_wifi(self):
        bg(ble.share_wifi, self.hub, done=lambda r: self.say(r or "Couldn’t share the Wi-Fi network."))

    def _unlock(self):
        t = self.hub.phone
        if t:
            def done(why):
                if why:
                    self.say(why)
                self.hub.locked = why is not None
                self._header()
            bg(unlock.unlock, t, done=done)


def run(argv):
    GLib.set_prgname(APP_ID)
    GLib.set_application_name("Portoid")
    app = Launcher()
    if os.environ.get("PORTOID_TESTS"):   # testing: "snapshot <png>", "search <text>", "open <package>", "quit"
        import threading

        def test(word, rest):
            from .base import snapshot
            if word == "snapshot":
                snapshot(app.window, rest)
            elif word == "search":
                app.search.set_text(rest)
            elif word == "open":
                app.hub.windows.open(app.hub.catalog.by_package(rest))
            elif word == "quit":
                app._quit()
            elif word == "tell":   # to the newest window
                app.hub.windows.sessions[-1].tell(rest)
            else:
                app.activate_action(word, None)

        def read():
            for line in sys.stdin:
                word, _, rest = line.strip().partition(" ")
                main(test, word, rest)
        threading.Thread(target=read, daemon=True).start()
    log("connection", "started")
    return app.run([sys.argv[0], *argv])
