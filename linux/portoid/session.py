"""scrcpy's server on the phone and its sockets (scrcpy 5.1's protocol, plus Portoid's additions).
A port of Sources/PortoidViewer/Connection.swift."""
import hashlib
import random
import re
import socket
import struct
import subprocess
import sys
import threading
import time
import uuid
from dataclasses import dataclass
from pathlib import Path

from .base import ADB, COMPANION, HELPER, HELPER_JAR, SERVER, adb, companion, quote, sh
from .tunnel import close, read_exact


@dataclass
class Options:
    serial: str = ""
    package: str = ""
    name: str = ""
    mode: str = "app"            # app (its own virtual display), mirror (the phone's screen), camera (view only)
    width: int = 1080
    height: int = 1920
    dpi: int = 160
    bitrate: int = 6_000_000
    codec: str = "h264"
    max_fps: int = 60
    max_size: int = 0
    flex: bool = False
    ime_local: bool = True
    keep: bool = False
    decorations: bool = False
    restart: bool = False
    move_task: int = 0
    top_inset: int = 0
    under_titlebar: bool = False
    smooth: bool = True
    audio: bool = False
    video: bool = True
    audio_source: str = ""
    camera: str = "back"
    rotation: int = 0
    follow: str = "turn"
    tunnel: object = None
    can_tunnel: bool = False
    version: str = "5.1"

    @property
    def control(self):
        return self.mode != "camera"


def note(msg):
    """The viewer's log is its stderr; the launcher reads it and keeps it on disk."""
    print(msg, file=sys.stderr, flush=True)


class SessionError(Exception):
    pass


class ServerSession:
    def __init__(self, opts, on_line=None):
        self.o = opts
        self.on_line = on_line or (lambda line: None)
        self.video = self.audio = self.control = None
        self.display_id = None
        self.scid = f"{random.randrange(1, 0x7fffffff):08x}"
        self.port = 0
        self._server = self._awake = None
        self._streams = []
        self._write_lock = threading.Lock()
        self._stopped = False
        h = hashlib.sha256(Path(SERVER).read_bytes()).hexdigest()[:12]
        self.jar = f"/data/local/tmp/portoid-server-{h}.jar"   # named by content: pushed once

    def _log(self, m):
        note(f"[viewer] {m}")

    def _push(self):
        r = adb(self.o.serial, "push", SERVER, self.jar, timeout=60)
        if not r.ok:
            raise SessionError(f"Couldn’t push the server: {r.all}")
        self._log(f"pushed server to {self.jar}")

    def _line(self, line):
        note(line)
        m = re.search(r"New display: .*\(id=(\d+)\)", line)
        if m:
            self.display_id = int(m[1])
            threading.Thread(target=self._keep_awake, daemon=True).start()
        self.on_line(line)

    def _args(self):
        o = self.o
        a = [f"scid={self.scid}", "log_level=info", "tunnel_forward=true", f"audio={str(o.audio).lower()}",
             "clipboard_autosync=true" if o.control else "control=false"]
        if not o.video:
            a += ["video=false", "cleanup=false"]
        else:
            a += [f"video_codec={o.codec}", f"video_bit_rate={o.bitrate}"]
            if o.max_size:
                a.append(f"max_size={o.max_size}")
            if o.mode == "mirror":   # power_on=false: leave the screen as it is
                a += ["display_id=0", "power_on=false"]
            elif o.mode == "camera":
                a += ["video_source=camera", f"camera_facing={o.camera}", "camera_ar=sensor", "camera_fps=30"]
                if o.rotation:
                    a.append(f"capture_orientation={o.rotation}")
                if o.follow != "off":
                    a.append(f"camera_follow={o.follow}")
            else:
                a.append(f"new_display={o.width}x{o.height}/{o.dpi}")
                if not o.decorations:
                    a.append("vd_system_decorations=false")
                if o.flex:
                    a.append("flex_display=true")
                if o.ime_local:
                    a.append("display_ime_policy=local")
                if o.keep:
                    a.append("vd_destroy_content=false")
                if o.top_inset:
                    a.append(f"top_inset={o.top_inset}")
            if o.max_fps and o.mode != "camera":
                a.append(f"max_fps={o.max_fps}")
        if o.audio:
            a += ["audio_codec=raw", f"audio_source={o.audio_source}" if o.audio_source else "audio_source_auto=true"]
        return a

    def _connect(self):
        s = socket.create_connection(("127.0.0.1", self.port), 5)
        s.settimeout(None)
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        return s

    def _first(self, running, pause):
        """The forward accepts before the server listens; the dummy byte says it's really there."""
        for _ in range(100):
            if not running() or self._stopped:
                return None
            try:
                s = self._connect()
                if read_exact(s, 1) is not None:
                    return s
                close(s)
            except OSError:
                pass
            time.sleep(pause)
        return None

    def _pump(self, p, line):
        for raw in p.stdout:
            line(raw.decode(errors="replace").rstrip())

    def start(self):
        """Blocking. Opens the sockets and returns the phone's name."""
        o, args = self.o, self._args()
        t0 = time.monotonic()
        first = None
        if o.tunnel:
            o.tunnel.find_phone()
            self.port = o.tunnel.forward(f"scrcpy_{self.scid}")
            st = o.tunnel.open(f"server {self.jar.rsplit('/', 1)[1]} {o.version} " + " ".join(args))
            self._streams.append(st)
            alive = [True]

            def pump():
                while (d := st.read()) is not None:
                    for line in d.decode(errors="replace").splitlines():
                        self._line(line)
                alive[0] = False
            threading.Thread(target=pump, daemon=True).start()
            first = self._first(lambda: alive[0], 0.05)
        else:
            f = adb(o.serial, "forward", "tcp:0", f"localabstract:scrcpy_{self.scid}")
            if not f.out.strip().isdigit():
                raise SessionError(f"Couldn’t set up adb forward: {f.all}")
            self.port = int(f.out)
            cmd = f"CLASSPATH={self.jar} app_process / com.genymobile.scrcpy.Server {o.version} " + " ".join(args)
            # Start without checking the server is on the phone; if it dies at once, push it and try again.
            for attempt in range(2):
                p = subprocess.Popen([ADB, "-s", o.serial, "shell", cmd], stdin=subprocess.DEVNULL,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                self._server = p
                threading.Thread(target=self._pump, args=(p, self._line), daemon=True).start()
                self._log("server: " + " ".join(args))
                first = self._first(lambda: p.poll() is None, 0.1)
                if first or attempt or self._stopped:
                    break
                p.terminate()
                self._push()
        if not first:
            self.stop()
            raise SessionError("The phone didn’t answer (server didn’t start).")
        try:
            kinds = [k for k, on in (("video", o.video), ("audio", o.audio), ("control", o.control)) if on]
            setattr(self, kinds[0], first)
            for k in kinds[1:]:
                setattr(self, k, self._connect())
        except OSError as e:
            self.stop()
            raise SessionError(f"Couldn’t open a socket to the phone: {e}") from None
        meta = read_exact(first, 64)
        if meta is None:
            self.stop()
            raise SessionError("Lost connection during setup.")
        self._log(f"connected [timing] {int((time.monotonic() - t0) * 1000)} ms")
        return meta.split(b"\0")[0].decode(errors="replace")

    def send(self, data):
        c = self.control
        if not c:
            return False
        with self._write_lock:
            try:
                c.sendall(data)
                return True
            except OSError:
                return False

    # Android turns each virtual display off after ~10 s without input while the phone is locked. A
    # helper there holds a wake lock for this display for as long as its stdin stays open.
    def _keep_awake(self):
        if self._awake or self._stopped:
            return
        o = self.o
        if o.tunnel:
            try:
                self._awake = o.tunnel.open(f"awake {self.display_id}")
                while self._awake.read() is not None:
                    pass
            except Exception as e:   # noqa: BLE001
                self._log(f"awake helper failed: {e}")
            return
        push_helper(o.serial)
        p = subprocess.Popen([ADB, "-s", o.serial, "shell",
                              f"CLASSPATH={HELPER} app_process / me.tinius.portoid.Awake {self.display_id}"],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self._awake = p
        if self._stopped:
            p.terminate()
        self._pump(p, lambda l: note(f"[awake] {l}"))

    def wake_display(self):
        a = self._awake
        try:
            if isinstance(a, subprocess.Popen):
                a.stdin.write(b"\n")
                a.stdin.flush()
            elif a:
                a.write(b"\n")
        except (OSError, ValueError):
            pass

    def stop(self):
        self._stopped = True
        a, self._awake = self._awake, None
        if isinstance(a, subprocess.Popen):
            try:
                a.stdin.close()
            except OSError:
                pass
            a.terminate()
        elif a:
            a.close()
        for s in (self.video, self.audio, self.control):
            if s:
                close(s)
        for s in self._streams:
            s.close()
        if self._server and self._server.poll() is None:
            self._server.terminate()
        if self.o.tunnel:
            self.o.tunnel.stop_forward()
        elif self.port:
            adb(self.o.serial, "forward", "--remove", f"tcp:{self.port}", timeout=5)
        self.port = 0

    # ---- Files dropped on a window

    def store(self, files):
        """Into the phone app's private store; returns the stored names, or None. The random part of
        the name is what lets an app read it (see Drops.java)."""
        names = []
        for f in files:
            clean = "".join("_" if c in "/\\'\"$`\n " else c for c in Path(f).name)
            name = f"{uuid.uuid4().hex}-{clean}"
            with open(f, "rb") as h:
                r = sh(self.o.serial, f"content write --uri 'content://{COMPANION}.drops/{name}'", timeout=600, stdin=h)
            if not r.ok or "Exception" in r.all:
                return None
            names.append(name)
        return names

    def drag_in(self, names, x, y):
        """An Android drag and drop of the stored files at display pixel x, y. True if the app took them."""
        o, d = self.o, self.display_id
        r = sh(o.serial, f"am start -W -n {COMPANION}/.DropDrag --display {d} --es names {quote(chr(10).join(names))}")
        if "Status: ok" not in r.out:
            return False
        m = f"input touchscreen -d {d} motionevent"
        sh(o.serial, f"{m} DOWN {x} {y} && {m} MOVE {x + 6} {y} && {m} MOVE {x} {y} && {m} UP {x} {y}")
        time.sleep(0.8)
        answer = companion(o.serial, ["--es", "cmd", "drop-result"])
        self._log(f"drop: {answer and answer[1]}")
        return bool(answer) and answer[1] in ("dropped", "started")

    def share_in(self, names):
        o = self.o
        r = sh(o.serial, f"am start -n {COMPANION}/.DropShare --display {self.display_id} "
                         f"--es pkg {quote(o.package)} --es names {quote(chr(10).join(names))}")
        return r.ok and "Error" not in r.all


_pushed = set()


def push_helper(serial, remote=HELPER):
    """This build's helper jar onto the phone, once per connection and process."""
    if (serial, remote) in _pushed:
        return True
    want = hashlib.md5(Path(HELPER_JAR).read_bytes()).hexdigest()
    ok = sh(serial, f"md5sum {remote} 2>/dev/null").out.startswith(want) or adb(serial, "push", HELPER_JAR, remote, timeout=60).ok
    if ok:
        _pushed.add((serial, remote))
    return ok


# ---- Control messages, computer → phone (scrcpy 5.1's control_msg.c) -----------------------

DOWN, UP, MOVE = 0, 1, 2
FINGER = 0xFFFFFFFFFFFFFFFE


def m_key(action, code, repeat=0, meta=0):
    return struct.pack(">BBiii", 0, action, code, repeat, meta)


def m_press(code, meta=0):
    return m_key(DOWN, code, 0, meta) + m_key(UP, code, 0, meta)


def m_text(s):
    b = s.encode()[:300]
    b = b.decode(errors="ignore").encode()   # not cut inside a character
    return struct.pack(">BI", 1, len(b)) + b


def m_touch(action, x, y, w, h, pointer=FINGER):
    return struct.pack(">BBQiiHHHII", 2, action, pointer, x, y, w, h, 0 if action == UP else 0xFFFF, 0, 0)


def m_scroll(x, y, w, h, hs, vs):
    def fp(v):
        return int(min(32767, max(-32768, v / 16 * 32768)))
    return struct.pack(">BiiHHhhI", 3, x, y, w, h, fp(hs), fp(vs), 0)


def m_timed(ms, msg):
    """Portoid's server only: the next message, stamped with its event time, so the phone replays
    touches at their original spacing."""
    return struct.pack(">BQ", 100, int(ms) * 1000) + msg


def m_back(action):
    return bytes([4, action])


def m_get_clipboard(copy_key):
    return bytes([8, copy_key])


def m_set_clipboard(seq, text, paste):
    b = text.encode()[:(1 << 18) - 14].decode(errors="ignore").encode()
    return struct.pack(">BQBI", 9, seq, paste, len(b)) + b


def m_start_app(name):
    b = name.encode()[:255]
    return struct.pack(">BB", 16, len(b)) + b


def m_scan_file(path):
    b = path.encode()[:256]
    return struct.pack(">BI", 22, len(b)) + b


def same_shape(fw, fh, w, h):
    """Whether a fw×fh picture fills w×h without visible stretching (displays are sized in steps of 8 pixels)."""
    return abs(fw * h / (fh * w) - 1) < 0.03


def m_resize(w, h):
    return struct.pack(">BHH", 21, w, h)


def read_messages(sock, on_clipboard):
    """Phone → computer messages, until the connection ends."""
    while (t := read_exact(sock, 1)) is not None:
        if t[0] == 0:
            n = read_exact(sock, 4)
            d = read_exact(sock, struct.unpack(">I", n)[0]) if n else None
            if d is None:
                return
            on_clipboard(d.decode(errors="replace"))
        elif t[0] == 1:
            read_exact(sock, 8)
        elif t[0] == 2:
            h = read_exact(sock, 4)
            if h is None:
                return
            read_exact(sock, struct.unpack(">HH", h)[1])
        else:
            return
