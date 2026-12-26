"""The settings, and pairing with a QR code."""
import threading
from pathlib import Path

from gi.repository import Adw, Gdk, Gio, GLib, Gtk

from .base import APP_ID, QUALITY, bg, log, prefs
from .device import Pairing
from . import qr, unlock

AUTOSTART = Path(GLib.get_user_config_dir()) / "autostart" / f"{APP_ID}.desktop"
KEYS = "org.gnome.settings-daemon.plugins.media-keys"
KEY_PATH = "/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/portoid/"


def set_autostart(on):
    from .apps import launcher_command
    if on:
        AUTOSTART.parent.mkdir(parents=True, exist_ok=True)
        AUTOSTART.write_text(f"[Desktop Entry]\nType=Application\nName=Portoid\nIcon={APP_ID}\nExec={launcher_command()} background\nX-GNOME-Autostart-enabled=true\n")
    else:
        AUTOSTART.unlink(missing_ok=True)


def set_hotkey(on):
    """GNOME's own custom shortcuts: Super+Alt+Space opens the launcher."""
    from .apps import launcher_command
    src = Gio.SettingsSchemaSource.get_default()
    if not src or not src.lookup(KEYS, True):
        return False
    s = Gio.Settings.new(KEYS)
    paths = [p for p in s.get_strv("custom-keybindings") if p != KEY_PATH]
    k = Gio.Settings.new_with_path(KEYS + ".custom-keybinding", KEY_PATH)
    if on:
        for name, v in (("name", "Portoid"), ("command", launcher_command()), ("binding", "<Super><Alt>space")):
            k.set_string(name, v)
        paths.append(KEY_PATH)
    else:
        for name in ("name", "command", "binding"):
            k.reset(name)
    s.set_strv("custom-keybindings", paths)
    return True


def switch(key, title, subtitle="", then=None):
    r = Adw.SwitchRow(title=title, subtitle=subtitle, active=prefs[key])

    def changed(*_):
        prefs[key] = r.get_active()
        if then:
            then(r.get_active())
    r.connect("notify::active", changed)
    return r


def choice(key, title, options, subtitle=""):
    """options: [(value, label)]"""
    values = [v for v, _ in options]
    r = Adw.ComboRow(title=title, subtitle=subtitle, model=Gtk.StringList.new([l for _, l in options]))
    r.set_selected(values.index(prefs[key]) if prefs[key] in values else 0)
    r.connect("notify::selected", lambda *_: prefs.__setitem__(key, values[r.get_selected()]))
    return r


def group(title, *rows, note=""):
    g = Adw.PreferencesGroup(title=title, description=note)
    for r in rows:
        g.add(r)
    return g


def page(title, icon, *groups):
    p = Adw.PreferencesPage(title=title, icon_name=icon)
    for g in groups:
        p.add(g)
    return p


def pin_group(hub):
    t = hub.phone
    key = t.key if t else prefs["lastDeviceKey"]
    g = Adw.PreferencesGroup(title="Phone PIN", description="Kept in your keyring. Portoid asks for your fingerprint or password here before each use, "
                             "but other programs running as you could read it from an unlocked keyring.")
    row = Adw.PasswordEntryRow(title="PIN", show_apply_button=True)

    def show(saved):
        row.set_title("PIN (saved; type to replace)" if saved else "PIN")
        remove.set_visible(bool(saved))

    def apply(_r):
        pin = row.get_text()
        if not (pin.isascii() and pin.isalnum() and len(pin) >= 4):
            row.add_css_class("error")
            return
        row.remove_css_class("error")
        row.set_text("")
        bg(unlock.save_pin, key, pin, done=lambda ok: show(True) if ok else hub.say("Couldn’t save the PIN: is there a keyring, and is it unlocked?"))
    row.connect("apply", apply)
    remove = Adw.ButtonRow(title="Remove the saved PIN", css_classes=["destructive-action"], visible=False)
    remove.connect("activated", lambda _r: bg(unlock.save_pin, key, "", done=lambda _x: show(False)))
    g.add(row)
    g.add(remove)
    g.set_sensitive(bool(key))
    if key:
        bg(unlock.has_pin, key, done=show)
    return g


def dialog(hub):
    d = Adw.PreferencesDialog(title="Settings", search_enabled=True)
    walk = Adw.ActionRow(title="Now", subtitle=hub.walk.state)

    def hotkey(on):
        if not set_hotkey(on):
            hub.say("This desktop has no custom shortcuts Portoid knows how to set.")
    d.add(page("General", "preferences-system-symbolic",
               group("Launcher", switch("startAtLogin", "Start at login", "In the background, so notifications and calls arrive", set_autostart),
                     switch("hotkey", "Super+Alt+Space opens the launcher", then=hotkey), switch("showRecent", "Show recent phone files"),
                     switch("barBattery", "Show the phone’s battery level in the top bar"),
                     switch("showSystemApps", "Show system apps"),
                     switch("appsInGrid", "Phone apps in the app grid and search", "They look like any other app there",
                            lambda _on: bg(hub.catalog.write_entries))),
               group("Phone", switch("batteryAlerts", "Tell me when the phone’s battery is low"),
                     switch("filesInSidebar", "Show the phone in Files", "Its storage, to browse and copy both ways")),
               pin_group(hub),
               group("", switch("unlockOnRequest", "Answer fingerprint prompts in windows", "With the PIN, after your fingerprint or password here"))))
    d.add(page("Windows", "window-new-symbolic",
               group("Picture and sound", choice("quality", "Quality", [(k, v[0]) for k, v in QUALITY.items()]),
                     choice("smoothMotion", "Motion", [(True, "Smooth (up to 50 ms delay)"), (False, "Lowest delay")]),
                     choice("audioMode", "Sound here", [("off", "Off"), ("first", "First window"), ("all", "Every window")],
                            "Or right-click an app: Open with Sound"),
                     choice("codec", "Codec", [("h264", "H.264"), ("h265", "H.265")]), note="Changes apply to windows opened after this."),
               group("Behaviour", switch("flexDisplay", "Resize the phone’s display with the window"),
                     switch("underTitlebar", "Draw apps under the title bar", "Some apps put their own buttons under the window’s"),
                     switch("imeLocal", "Show the phone’s on-screen keyboard"),
                     switch("keepAppOnClose", "Keep the app running on the phone when its window closes"))))
    d.add(page("Notifications", "preferences-system-notifications-symbolic",
               group("Notifications", switch("forwardNotifications", "Show phone notifications here"),
                     switch("includeSilent", "Include silent and low-priority ones"),
                     switch("copyCodes", "Copy verification codes automatically", "Otherwise they get a Copy button")),
               group("Calls", switch("callsHere", "Phone calls here", "Answer, place and control calls"),
                     switch("callAudioHere", "Talk through this computer", "For calls you answer or place here")),
               group("Media", switch("phoneMediaKeys", "Media keys control the phone while it plays"))))
    d.add(page("Sync", "emblem-synchronizing-symbolic",
               group("Clipboard", switch("shareClipboard", "Share the clipboard with the phone"),
                     note="Text only. Passwords from password managers stay here; the phone only shares while it’s unlocked."),
               group("Bluetooth", switch("bluetooth", "Use Bluetooth when Wi-Fi isn’t there",
                                         "Notifications, call alerts, media controls, and the hotspot button with no network"),
                     note="Needs version 1.4 of the Portoid app on the phone. Works alongside a Mac and other computers."),
               group("Walk-away lock", switch("walkAwayLock", "Lock this computer when the phone walks away", "Uses Bluetooth too"),
                     choice("walkAwayThreshold", "Lock when the phone is", [(-65, "A few steps away"), (-75, "Across the room"), (-85, "In the next room")]),
                     choice("walkAwayDelay", "After", [(n, f"{n} seconds") for n in (5, 8, 15, 30)]), walk,
                     note="It locks only after the phone has been near since you last unlocked.")))

    def tick():
        walk.set_subtitle(hub.walk.state)
        return d.get_root() is not None
    d.connect("map", lambda _d: GLib.timeout_add_seconds(1, tick))
    return d


def qr_picture(text):
    """Dark on white with a quiet border, whatever the theme: phones need the contrast."""
    rows = qr.encode(text)
    n, q, k = len(rows), 4, 8
    side = (n + 2 * q) * k
    px = bytearray(b"\xff" * side * side * 3)
    for y, row in enumerate(rows):
        for x, dark in enumerate(row):
            if dark:
                for j in range(k):
                    at = (((y + q) * k + j) * side + (x + q) * k) * 3
                    px[at:at + k * 3] = bytes(k * 3)
    t = Gdk.MemoryTexture.new(side, side, Gdk.MemoryFormat.R8G8B8, GLib.Bytes.new(bytes(px)), side * 3)
    return Gtk.Picture(paintable=t, can_shrink=True, content_fit=Gtk.ContentFit.CONTAIN, width_request=240, height_request=240,
                       halign=Gtk.Align.CENTER, alternative_text="Pairing code")


def pair_dialog(hub):
    d = Adw.Dialog(title="Pair Your Phone", content_width=400)
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16, margin_start=24, margin_end=24, margin_bottom=24)
    view = Adw.ToolbarView(content=Gtk.ScrolledWindow(child=box, propagate_natural_height=True, hscrollbar_policy=Gtk.PolicyType.NEVER))
    view.add_top_bar(Adw.HeaderBar())
    d.set_child(view)
    state = {}

    def begin(*_):
        while (c := box.get_first_child()):
            box.remove(c)
        p = state["p"] = Pairing(step)
        box.append(Gtk.Label(label="On the phone: Settings → Developer options → Wireless debugging → Pair device with QR code. Then scan this:", wrap=True, justify=Gtk.Justification.CENTER))
        state["pic"] = qr_picture(p.text)
        box.append(state["pic"])
        state["line"] = Gtk.Label(label="Both need to be on the same Wi-Fi.", wrap=True, css_classes=["dim-label"], justify=Gtk.Justification.CENTER)
        box.append(state["line"])
        more = Adw.ExpanderRow(title="Use a pairing code instead")
        addr, code = Adw.EntryRow(title="IP address and port"), Adw.EntryRow(title="Pairing code")
        go = Adw.ButtonRow(title="Pair")

        def manual(_r):
            p.cancelled = True
            step("pairing")
            bg(Pairing.pair, addr.get_text().strip(), code.get_text().strip(), done=lambda r: step("done" if r is None else r))
        go.connect("activated", manual)
        for r in (addr, code, go):
            more.add_row(r)
        lst = Gtk.ListBox(css_classes=["boxed-list"], selection_mode=Gtk.SelectionMode.NONE)
        lst.append(more)
        box.append(lst)
        threading.Thread(target=p.wait, daemon=True).start()

    def step(s):
        if s == "pairing":
            state["line"].set_label("Pairing…")
        elif s == "done":
            state["line"].set_label("Paired. Connecting…")
            hub.refresh(True)
            GLib.timeout_add_seconds(2, lambda: d.close() and False)
        else:
            state["line"].set_label(s)
            b = Gtk.Button(label="Try Again", css_classes=["pill"], halign=Gtk.Align.CENTER)
            b.connect("clicked", begin)
            box.insert_child_after(b, state["line"])
            state["pic"].set_visible(False)
    d.connect("closed", lambda _d: setattr(state["p"], "cancelled", True))
    begin()
    return d
