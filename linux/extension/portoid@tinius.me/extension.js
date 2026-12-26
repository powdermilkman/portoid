// Portoid's icon and menu in the top bar. Everything shown comes from the Portoid app over D-Bus
// (portoid/menu.py), and every click goes back there; without the app there's no icon.
import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';
import Pango from 'gi://Pango';
import St from 'gi://St';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';

const NAME = 'me.tinius.portoid', PATH = '/me/tinius/portoid/Menu', IFACE = 'me.tinius.portoid.Menu';
const SCREEN_ID = 'portoid.mirror', CAMERA_ID = 'portoid.camera';   // portoid/apps.py's names for them

const label = (text, style = '') => {
    const l = new St.Label({text, style_class: style, x_expand: true, y_align: Clutter.ActorAlign.CENTER});
    l.clutter_text.ellipsize = Pango.EllipsizeMode.END;
    return l;
};

const Indicator = GObject.registerClass(
class PortoidIndicator extends PanelMenu.Button {
    _init(dir) {
        super._init(0.5, 'Portoid');
        this._phoneIcon = Gio.icon_new_for_string(`${dir}/portoid-phone-symbolic.svg`);
        this._state = null;
        this._cancel = new Gio.Cancellable();

        const box = new St.BoxLayout({style_class: 'panel-status-indicators-box'});
        this._icon = new St.Icon({gicon: this._phoneIcon, style_class: 'system-status-icon'});
        this._level = new St.Label({y_align: Clutter.ActorAlign.CENTER, visible: false});
        box.add_child(this._icon);
        box.add_child(this._level);
        this.add_child(box);

        this.menu.box.add_style_class_name('portoid-menu');
        this._build();
        this.menu.connect('open-state-changed', (_m, open) => this._opened(open));

        this._signal = Gio.DBus.session.signal_subscribe(NAME, IFACE, 'Changed', PATH, null, Gio.DBusSignalFlags.NONE,
            (_c, _s, _p, _i, _n, args) => this._show(JSON.parse(args.deepUnpack()[0])));
        this._watch = Gio.bus_watch_name(Gio.BusType.SESSION, NAME, Gio.BusNameWatcherFlags.NONE,
            () => this._call('Get', null, s => this._show(JSON.parse(s))),
            () => {
                this.menu.close();
                this.visible = false;
            });
        this.visible = false;
    }

    // ---- To the app

    _call(method, args, then) {
        Gio.DBus.session.call(NAME, PATH, IFACE, method, args, null, Gio.DBusCallFlags.NO_AUTO_START, 5000, this._cancel,
            (c, res) => {
                try {
                    const r = c.call_finish(res).deepUnpack();
                    then?.(r[0]);
                } catch (e) {
                    if (!e.matches?.(Gio.IOErrorEnum, Gio.IOErrorEnum.CANCELLED))
                        console.warn(`Portoid: ${method}: ${e.message}`);
                }
            });
    }

    /** keep: the menu stays open, for what shows its result there. */
    _do(action, on = '', keep = false) {
        let token = '';
        try {   // lets the window that opens take the focus
            token = global.create_app_launch_context(global.get_current_time(), -1).get_startup_notify_id(null, []) ?? '';
        } catch { }
        this._call('Do', new GLib.Variant('(sss)', [action, on, token]));
        if (!keep)
            this.menu.close();
    }

    // ---- The parts that stay

    _button(icon, name, action, {on = '', keep = false} = {}) {
        const image = typeof icon === 'string' ? {icon_name: icon} : {gicon: icon};
        const b = new St.Button({
            style_class: 'button flat portoid-button', can_focus: true, accessible_name: name,
            y_align: Clutter.ActorAlign.CENTER, child: new St.Icon({...image, icon_size: 16}),
        });
        b.connect('clicked', () => this._do(action, on, keep));
        return b;
    }

    _holder(...children) {
        const item = new PopupMenu.PopupBaseMenuItem({reactive: false, can_focus: false});
        item.remove_style_pseudo_class('insensitive');   // not a choice itself, but not greyed out
        children.forEach(c => item.add_child(c));
        return item;
    }

    _build() {
        this._title = label('Portoid', 'portoid-title');
        this._subtitle = label('', 'portoid-dim');
        this._stats = label('', 'portoid-dim');
        const words = new St.BoxLayout({orientation: Clutter.Orientation.VERTICAL, x_expand: true});
        [this._title, this._subtitle].forEach(l => words.add_child(l));
        this._unlock = this._button('changes-allow-symbolic', 'Unlock the phone', 'unlock');
        this.menu.addMenuItem(this._holder(words, this._unlock,
            this._button('view-refresh-symbolic', 'Refresh', 'refresh', {keep: true}),
            this._button('emblem-system-symbolic', 'Settings', 'settings')));
        this._statsItem = this._holder(this._stats);
        this.menu.addMenuItem(this._statsItem);

        this._entry = new St.Entry({hint_text: 'Search apps and contacts', can_focus: true, x_expand: true});
        this._entry.clutter_text.connect('text-changed', () => this._search());
        this._entry.clutter_text.connect('activate', () => this._first?.());
        this._searchItem = this._holder(this._entry);
        this.menu.addMenuItem(this._searchItem);

        this._body = new PopupMenu.PopupMenuSection();
        const scroll = new St.ScrollView({style_class: 'portoid-scroll', overlay_scrollbars: true, child: this._body.actor});
        const around = new PopupMenu.PopupMenuSection();
        around.actor.add_child(scroll);
        this.menu.addMenuItem(around);
        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        const foot = new St.BoxLayout({x_expand: true, style_class: 'portoid-row'});
        this._hotspot = this._button('network-wireless-hotspot-symbolic', 'Phone’s hotspot', 'hotspot');
        this._bell = this._button('audio-volume-high-symbolic', 'Ring the phone', 'ring', {keep: true});
        this._needWindows = [this._button(this._phoneIcon, 'Phone screen', 'open', {on: SCREEN_ID}),
            this._button('camera-photo-symbolic', 'Phone camera', 'open', {on: CAMERA_ID})];
        [...this._needWindows, this._button('call-start-symbolic', 'Make a call', 'dialler'), this._hotspot,
            this._button('network-wireless-symbolic', 'Share this Wi-Fi with the phone', 'wifi'), this._bell].forEach(b => {
            b.x_expand = true;
            b.x_align = Clutter.ActorAlign.CENTER;
            foot.add_child(b);
        });
        this.menu.addMenuItem(this._holder(foot));
        this.menu.addAction('Open Portoid', () => this._do('show'));
        this.menu.addAction('Quit', () => this._do('quit'));
    }

    // ---- The parts that change

    _show(s) {
        const old = this._state;
        this._state = s;
        this.visible = true;
        this._icon.opacity = s.connected ? 255 : 110;
        this._level.text = s.level;
        this._level.visible = !!s.level;
        this._title.text = s.title;
        this._subtitle.text = s.subtitle;
        this._stats.text = s.stats;
        this._statsItem.visible = !!s.stats;
        this._unlock.visible = s.locked;
        this._needWindows.forEach(b => (b.reactive = s.windows_work));
        this._hotspot.reactive = !s.hotspot.busy;
        for (const [b, on] of [[this._hotspot, s.hotspot.on], [this._bell, s.ringing]])
            on ? b.add_style_class_name('on') : b.remove_style_class_name('on');
        this._bell.accessible_name = s.ringing ? 'Stop ringing' : 'Ring the phone';
        const body = x => x && JSON.stringify([x.connected, x.problem, x.pair, x.media, x.windows, x.pinned, x.often, x.phones]);
        if (body(old) !== body(s) && !this._entry.text)   // not under someone's pointer for a battery level
            this._fill();
    }

    _heading(text) {
        const item = new PopupMenu.PopupBaseMenuItem({reactive: false, can_focus: false, style_class: 'portoid-heading'});
        item.add_child(label(text));
        this._body.addMenuItem(item);
    }

    _row(name, icon, activate, ...extra) {
        const item = new PopupMenu.PopupBaseMenuItem();
        const image = icon instanceof Gio.Icon ? {gicon: icon} : icon ? {gicon: Gio.icon_new_for_string(icon)} : {icon_name: 'application-x-executable-symbolic'};
        item.add_child(new St.Icon({...image, icon_size: 24}));
        item.add_child(label(name));
        extra.forEach(e => item.add_child(e));
        item.connect('activate', activate);
        this._body.addMenuItem(item);
        return item;
    }

    _apps(apps) {
        for (const a of apps)
            this._row(a.name, a.icon || {[SCREEN_ID]: this._phoneIcon, [CAMERA_ID]: new Gio.ThemedIcon({name: 'camera-photo-symbolic'})}[a.id], () => this._do('open', a.id));
    }

    _fill() {
        const s = this._state;
        this._first = null;
        this._body.removeAll();
        if (!s)
            return;
        if (s.problem) {
            const l = label(s.problem);
            l.clutter_text.set({line_wrap: true, ellipsize: Pango.EllipsizeMode.NONE});
            this._body.addMenuItem(this._holder(l));
        }
        if (s.pair)
            this._body.addAction('Pair a Phone…', () => this._do('pair'));
        if (s.media) {
            const words = new St.BoxLayout({orientation: Clutter.Orientation.VERTICAL, x_expand: true});
            words.add_child(label(s.media.title));
            if (s.media.artist)
                words.add_child(label(s.media.artist, 'portoid-dim'));
            const [back, next] = [['media-skip-backward-symbolic', 'Previous', 'previous'], ['media-skip-forward-symbolic', 'Next', 'next']]
                .map(([i, n, op]) => this._button(i, n, 'media', {on: op, keep: true}));
            back.reactive = s.media.previous;
            next.reactive = s.media.next;
            this._body.addMenuItem(this._holder(words, back,
                this._button(s.media.playing ? 'media-playback-pause-symbolic' : 'media-playback-start-symbolic', s.media.playing ? 'Pause' : 'Play', 'media', {on: 'toggle', keep: true}), next));
        }
        if (s.windows.length) {
            this._heading('Open windows');
            for (const w of s.windows) {
                const extra = w.sound ? [new St.Icon({icon_name: 'audio-volume-high-symbolic', icon_size: 14, y_align: Clutter.ActorAlign.CENTER})] : [];
                this._row(w.name, w.icon, () => this._do('open', w.id), ...extra, this._button('window-close-symbolic', `Close ${w.name}`, 'close', {on: w.id, keep: true}));
            }
        }
        if (s.connected && s.pinned.length) {
            this._heading('Pinned');
            this._apps(s.pinned);
        }
        if (s.connected && s.often.length) {
            this._heading('Often used');
            this._apps(s.often);
        }
        if (s.phones.length) {
            this._heading('Phones');
            for (const p of s.phones)
                this._row(p.name, this._phoneIcon, () => this._do('phone', p.id));
        }
    }

    _search() {
        const text = this._entry.text.trim();
        if (!text) {
            this._fill();
            return;
        }
        this._call('Search', new GLib.Variant('(s)', [text]), json => {
            if (this._entry.text.trim() !== text)
                return;   // typed on since
            const {apps, people} = JSON.parse(json);
            this._body.removeAll();
            this._first = apps.length ? () => this._do('open', apps[0].id) : null;
            this._apps(apps);
            if (people.length)
                this._heading('Contacts');
            for (const p of people) {
                const words = new St.BoxLayout({orientation: Clutter.Orientation.VERTICAL, x_expand: true});
                words.add_child(label(p.name));
                words.add_child(label(p.about, 'portoid-dim'));
                this._body.addMenuItem(this._holder(words, this._button('mail-unread-symbolic', `Message ${p.name}`, 'message', {on: p.id}),
                    this._button('call-start-symbolic', `Call ${p.name}`, 'dial', {on: p.id})));
            }
            if (!apps.length && !people.length)
                this._body.addMenuItem(this._holder(label('Nothing found', 'portoid-dim')));
        });
    }

    _opened(open) {
        if (open) {
            this._call('Opened', null);
            // Once the menu has taken the focus itself.
            this._focus = GLib.idle_add(GLib.PRIORITY_DEFAULT, () => {
                this._focus = 0;
                this._entry.grab_key_focus();
                return GLib.SOURCE_REMOVE;
            });
        } else if (this._entry.text) {
            this._entry.text = '';
        }
    }

    _onDestroy() {
        this._cancel.cancel();
        if (this._focus)
            GLib.source_remove(this._focus);
        Gio.bus_unwatch_name(this._watch);
        Gio.DBus.session.signal_unsubscribe(this._signal);
        super._onDestroy();
    }
});

export default class PortoidExtension extends Extension {
    enable() {
        this._indicator = new Indicator(this.path);
        Main.panel.addToStatusArea(this.uuid, this._indicator);
    }

    disable() {
        this._indicator?.destroy();
        this._indicator = null;
    }
}
