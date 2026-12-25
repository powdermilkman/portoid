"""The phone's notifications here, live from the phone app (or by polling when it isn't there), with their
buttons and replies; and the other things the phone app sends: calls, media, shared links and files."""
import base64
import json
import re
import socket
import threading
import time
from dataclasses import dataclass, field

from . import codes
from .base import APK, CACHE, COMPANION, PHONE, adb, bg, companion, computer_id, log, main, prefs, sh
from .tunnel import close

LIST = "dumpsys notification --noredact | sed -n '/Notification List:/,/Notification attention state:/p'"


@dataclass
class Note:
    key: str = ""
    package: str = ""
    importance: int = 3
    flags: set = field(default_factory=set)
    title: str = None
    text: str = None
    bigText: str = None
    subText: str = None
    conversationTitle: str = None
    interrupted: int = 0
    created: int = 0
    intercepted: bool = False
    picture: bytes = None

    @property
    def body(self):
        return self.bigText or self.text or ""

    def wanted(self):
        return (self.package != "android" and not self.flags & {"ONGOING_EVENT", "FOREGROUND_SERVICE", "NO_CLEAR", "GROUP_SUMMARY"}
                and not self.intercepted and (prefs["includeSilent"] or self.importance >= 3)
                and bool(self.title is not None or self.body))


EXTRAS = {f"android.{n}=": n for n in ("title", "text", "bigText", "subText", "conversationTitle")}


def parse_dump(dump):
    """The "Notification List" part of `dumpsys notification --noredact`."""
    out, cur, pending = [], None, None
    for line in dump.split("\n"):
        t = line.lstrip(" ")
        indent = len(line) - len(t)
        if t.startswith("NotificationRecord("):
            if cur:
                out.append(cur)
            h = {k: v for k, v in re.findall(r"\b(pkg|importance|key)=([^ :]*)", t)}
            cur = Note(key=h.get("key", ""), package=h.get("pkg", ""), importance=int(h["importance"]) if h.get("importance", "").isdigit() else 3)
            pending = None
            continue
        if cur is None:
            continue
        if indent == 2 and t:
            break
        if pending:   # a value with line breaks goes on until the next field
            if (indent == 16 and re.match(r"[\w.$]+=", t)) or (indent <= 12 and t.startswith("}")) or (indent == 18 and t.startswith("[")):
                pending = None
            else:
                v = (getattr(cur, pending) or "") + "\n" + line
                name = pending
                if v.endswith(")"):
                    v, pending = v[:-1], None
                setattr(cur, name, v)
                continue
        if indent == 6 and t.startswith("flags="):
            cur.flags = set(t[6:].split("|"))
        elif t.startswith("mInterruptionTimeMs="):
            cur.interrupted = int(t[20:] or 0)
        elif t.startswith("mCreationTimeMs="):
            cur.created = int(t[16:] or 0)
        elif t.startswith("mIntercept="):
            cur.intercepted = t.endswith("true")
        else:
            for prefix, name in EXTRAS.items():
                if t.startswith(prefix):
                    raw = t[len(prefix):].strip()
                    v = raw
                    if raw == "null":
                        v = None
                    elif "(" in raw:   # String (text)
                        v = raw.split("(", 1)[1]
                        if v.endswith(")"):
                            v = v[:-1]
                        else:
                            pending = name
                    setattr(cur, name, v)
    if cur:
        out.append(cur)
    return out


class Notifications:
    def __init__(self, hub):
        self.hub = hub
        self.connected, self._ready, self._failed = False, set(), {}
        self._sock = self._serial = self._forward = None
        self._seen, self._baseline, self._recent = {}, None, {}
        self._misses, self._restarted, self._busy = 0, -999.0, False

    # ---- The phone app

    def ready(self, t):
        return t.serial in self._ready

    def _ensure(self, t):
        """Installs or updates the phone app and gives it notification access, once per connection. Another
        computer may be using it too, so nothing here switches anything off."""
        s = t.serial
        if s in self._ready or not prefs["companion"] or time.monotonic() - self._failed.get(s, -999) < 60:
            return
        self._failed[s] = time.monotonic()
        m = re.search(r"versionCode=(\d+)", sh(s, f"dumpsys package {COMPANION} | grep -m1 versionCode=").out)
        ours = int((PHONE / "companion.version").read_text())
        if not m or int(m[1]) < ours:
            r = adb(s, "install", "-r", APK, timeout=120)
            if "Success" not in r.all:
                log("notifications", f"companion install failed: {r.all[-300:]}")
                return
            log("notifications", f"companion installed (v{ours})")
        p = COMPANION
        lines = [f"cmd notification allow_listener {p}/{p}.Listener",
                 f"appops set {p} RECEIVE_SENSITIVE_NOTIFICATIONS allow",   # one-time codes in full
                 f"cmd deviceidle whitelist +{p}", f"am unfreeze --sticky {p}",
                 f"pm grant {p} android.permission.READ_CONTACTS"]
        if prefs["callsHere"]:   # Telecom forgets this when it restarts, and keeps duplicates
            lines += [f"appops set {p} MANAGE_ONGOING_CALLS allow",
                      f"dumpsys telecom | grep DefaultCallCompanionApps | grep -q {p} || cmd telecom add-or-remove-call-companion-app {p} 1"]
        sh(s, "; ".join(lines), timeout=40)
        r = companion(s, ["--es", "cmd", "ping"])
        if r and r[1] == "connected":
            self._ready.add(s)
            main(self.hub.link.phone_ready, t)
        else:
            log("notifications", "companion not connected yet")

    # ---- Live

    def poll(self):
        """Every few seconds while a phone is connected."""
        t = self.hub.phone
        if not t or t.is_tunnel:
            self._drop()
            return
        if self._serial and self._serial != t.serial:
            self._drop()
        if not self._busy:
            self._busy = True
            bg(self._work, t, done=lambda _r: setattr(self, "_busy", False))

    def _work(self, t):
        self._ensure(t)
        if self.connected:
            self._misses, self._baseline = 0, None
            return
        if self.ready(t):
            self._connect(t)
            if self.connected:
                return
            self._misses += 1
            if self._misses >= 4 and time.monotonic() - self._restarted > 120:
                self._misses, self._restarted = 0, time.monotonic()
                log("notifications", "restarting the companion (live connection not answering)")
                sh(t.serial, f"am force-stop {COMPANION}; cmd notification allow_listener {COMPANION}/{COMPANION}.Listener")
                time.sleep(3)
                sh(t.serial, f"am unfreeze --sticky {COMPANION}")
        if prefs["forwardNotifications"]:
            r = sh(t.serial, LIST)
            if r.ok and "Notification List" in r.out:
                main(self._polled, t, parse_dump(r.out))

    def _connect(self, t):
        f = adb(t.serial, "forward", "tcp:0", "localabstract:portoid-notify")
        if not f.out.strip().isdigit():
            return
        port = int(f.out)
        try:
            s = socket.create_connection(("127.0.0.1", port), 5)
            s.settimeout(6)
            lines = s.makefile("rb")
            first = json.loads(lines.readline() or b"{}")
            # So pictures aren't also sent over Bluetooth to this computer.
            s.sendall(json.dumps({"computer": computer_id()}).encode() + b"\n")
        except (OSError, ValueError):
            first = {}
        if first.get("type") != "hello":
            adb(t.serial, "forward", "--remove", f"tcp:{port}", timeout=5)
            return
        s.settimeout(None)
        self._sock, self._serial, self.connected = s, t.serial, True
        self._forward = (t.serial, port)
        log("notifications", "live stream connected")

        def read():
            try:
                for line in lines:
                    try:
                        main(self.event, json.loads(line))
                    except ValueError:
                        continue
            except (OSError, ValueError):
                pass
            if self._sock is s:
                self._sock, self.connected = None, False
                log("notifications", "live stream dropped")
            adb(t.serial, "forward", "--remove", f"tcp:{port}", timeout=5)
        threading.Thread(target=read, daemon=True).start()

    def _drop(self):
        s, self._sock, self._serial, self.connected = self._sock, None, None, False
        if s:
            bg(close, s)

    def stop(self):
        """Blocking, when quitting."""
        f = self._forward if self.connected else None
        self._drop()
        if f:
            adb(f[0], "forward", "--remove", f"tcp:{f[1]}", timeout=5)

    def event(self, e):
        """One event from the phone app, over adb or Bluetooth."""
        kind = e.get("type")
        if kind in ("posted", "removed"):   # both ways may carry the same one: act on it once
            i = (kind, e.get("key"), e.get("time"), e.get("text"))
            now = time.monotonic()
            self._recent = {k: v for k, v in self._recent.items() if now - v < 60}
            if i in self._recent:
                return
            self._recent[i] = now
        if kind == "call":
            return self.hub.calls.update(e)
        if kind == "media":
            return self.hub.media.update(e)
        if kind in ("link", "text", "file"):
            return self.hub.files.shared(e)
        if kind == "removed":
            self._seen.pop(e.get("key"), None)
            return self.hub.desk.withdraw(e.get("key"))
        if kind != "posted" or not prefs["forwardNotifications"] or not e.get("key"):
            return
        n = Note(key=e["key"], package=e.get("package", ""), importance=e.get("importance", 3), intercepted=e.get("intercepted", False),
                 **{k: e.get(k) for k in ("title", "text", "bigText", "subText", "conversationTitle")})
        n.flags = {f for k, f in (("ongoing", "ONGOING_EVENT"), ("summary", "GROUP_SUMMARY")) if e.get(k)}
        if e.get("picture"):
            n.picture = base64.b64decode(e["picture"])
        self._seen[n.key] = e.get("time", 0)
        if e.get("alert") and n.wanted():
            self.show(n, [(a["index"], a.get("reply", False), a["title"]) for a in e.get("actions", []) if "index" in a and "title" in a])
            log("notifications", f"forwarded live {n.package} imp={n.importance} ({time.time() * 1000 - e.get('time', 0):.0f} ms after posting)")

    def _polled(self, t, notes):
        first, self._baseline = self._baseline != t.key, t.key
        for n in notes:
            stamp, old = max(n.interrupted, n.created), self._seen.get(n.key)
            if not n.wanted() or old == stamp:
                continue
            self._seen[n.key] = stamp
            if first or (old is not None and n.interrupted <= old):   # already there, or an update that didn't alert
                continue
            bg(self._actions, n, done=lambda a, n=n: self.show(n, a or []))
        for k in set(self._seen) - {n.key for n in notes}:
            del self._seen[k]
            self.hub.desk.withdraw(k)

    def _actions(self, n):
        r = self.hub.command("actions", key=n.key) if self.hub.phone and self.ready(self.hub.phone) else None
        rows = [l.split("\t", 2) for l in r[1].splitlines()] if r and r[0] else []
        return [(int(p[0]), p[1] == "reply", p[2]) for p in rows if len(p) == 3 and p[0].isdigit()]

    # ---- Showing one

    def show(self, n, actions):
        hub = self.hub
        app = hub.catalog.name(n.package)
        title = n.conversationTitle or n.title or app
        who = (n.title or app) if n.conversationTitle else app
        lines = [n.body] if who == title else [f"{who}: {n.body}" if n.conversationTitle and n.title else n.body]
        code = codes.find(" ".join(filter(None, (n.title, n.body))))
        if code and prefs["copyCodes"]:
            hub.clipboard.set(code, private=True)
            lines.append("Code copied")
        buttons = ([("copy", f"Copy {code}")] if code and not prefs["copyCodes"] else []) + [(f"a{i}", t) for i, _r, t in actions]
        replies = {f"a{i}" for i, r, _t in actions if r}
        picture = None
        if n.picture:
            d = CACHE / "pictures"
            d.mkdir(exist_ok=True)
            for old in sorted(d.iterdir(), key=lambda f: f.stat().st_mtime)[:-20]:
                old.unlink(missing_ok=True)
            picture = d / f"{time.time_ns()}.jpg"
            picture.write_bytes(n.picture)

        def acted(i):
            if i == "copy":
                hub.clipboard.set(code, private=True)
            elif i in replies:
                hub.ask_reply(app, title, n.body, lambda text: self._send(n, int(i[1:]), text))
            elif i.startswith("a"):
                self._send(n, int(i[1:]), None)
            else:
                from .apps import App
                hub.windows.open(hub.catalog.by_package(n.package) or App(n.package, n.package))
        # GNOME shows three buttons at most.
        hub.desk.send(title, "\n".join(filter(None, lines)), icon=hub.catalog.icon(n.package), actions=buttons[:3],
                      on_action=acted, key=n.key, picture=picture, quiet=n.importance < 3)

    def _send(self, n, index, text):
        f = {"text64": base64.b64encode(text.encode()).decode()} if text is not None else {}

        def done(r):
            if not r or not r[0]:
                self.hub.say(f"Couldn’t send to {self.hub.catalog.name(n.package)}: {r[1] if r else 'no answer'}")
        bg(lambda: self.hub.command("reply" if text is not None else "action", key=n.key, index=index, **f), done=done)
