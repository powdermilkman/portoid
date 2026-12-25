"""A phone call's sound here, both ways. The other person: scrcpy's server captures only their side of the call.
You: this microphone, with the speakers' echo cancelled, goes to a helper on the phone (CallMic) that plays it
into the call. "mute" and "unmute" on stdin. A port of CallAudio.swift."""
import argparse
import os
import queue
import signal
import socket
import struct
import subprocess
import sys
import threading

from . import session as S
from .base import ADB, HELPER, adb
from .session import note
from .tunnel import close, read_exact


class CallAudio:
    def __init__(self, serial):
        self.serial = serial
        self.session = self.pipe = self.mic = self.sock = None
        self.port = 0
        self.up = self.down = 0
        self.muted = False
        self._out = queue.Queue(maxsize=25)   # half a second of microphone at most

    def build(self):
        """Speaker and microphone in one pipeline, which the echo canceller needs."""
        from .video import Gst
        pcm = "audio/x-raw,format=S16LE,rate=48000,layout=interleaved"
        self.pipe = Gst.parse_launch(
            f"appsrc name=src format=time is-live=true do-timestamp=true caps={pcm},channels=2 "
            f"! queue max-size-time=200000000 leaky=downstream ! audioconvert ! audioresample ! {pcm},channels=1 "
            "! webrtcechoprobe name=probe ! audioconvert ! pulsesink sync=false buffer-time=60000 "
            f"pulsesrc buffer-time=60000 latency-time=10000 ! audioconvert ! audioresample ! {pcm},channels=1 "
            "! webrtcdsp probe=probe echo-cancel=true noise-suppression=true gain-control=true "
            "! appsink name=mic emit-signals=true sync=false max-buffers=20 drop=true")
        self.src = self.pipe.get_by_name("src")

        def sample(sink):
            b = sink.emit("pull-sample").get_buffer()
            d = b.extract_dup(0, b.get_size())
            try:
                self._out.put_nowait(bytes(len(d)) if self.muted else d)
            except queue.Full:
                pass
            return Gst.FlowReturn.OK
        self.pipe.get_by_name("mic").connect("new-sample", sample)
        bus = self.pipe.get_bus()

        def errors():
            m = bus.timed_pop_filtered(Gst.CLOCK_TIME_NONE, Gst.MessageType.ERROR)
            if m:
                note(f"ERROR audio: {m.parse_error()[0].message}")
        threading.Thread(target=errors, daemon=True).start()
        self.pipe.set_state(Gst.State.PLAYING)

    def _send_mic(self):
        while True:
            d = self._out.get()
            if self.sock:
                try:
                    self.sock.sendall(d)
                    self.up += len(d)
                except OSError:
                    return

    def _mic_helper(self):
        S.push_helper(self.serial)
        name = f"portoid_callmic_{os.getpid()}"
        self.mic = subprocess.Popen([ADB, "-s", self.serial, "shell", f"CLASSPATH={HELPER} app_process / me.tinius.portoid.CallMic {name}"],
                                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        for raw in self.mic.stdout:
            line = raw.decode(errors="replace").strip()
            note(f"[call-audio] mic helper: {line}")
            if "ready" in line:
                f = adb(self.serial, "forward", "tcp:0", f"localabstract:{name}")
                if f.out.strip().isdigit():
                    self.port = int(f.out)
                    self.sock = socket.create_connection(("127.0.0.1", self.port), 5)
                    self.sock.settimeout(None)
                    note("[call-audio] sending the microphone")

    def start(self):
        from .video import Gst
        self.session = s = S.ServerSession(S.Options(serial=self.serial, video=False, audio=True, audio_source="voice-call-downlink"))
        s.start()
        self.build()
        for f in (self._mic_helper, self._send_mic, lambda: S.read_messages(s.control, lambda _t: None), self._commands):
            threading.Thread(target=f, daemon=True).start()
        codec = read_exact(s.audio, 4)
        if codec != b"\0raw":
            return note(f"ERROR: the phone didn’t allow capturing the call ({codec!r})")
        note("[call-audio] hearing the call")
        while (h := read_exact(s.audio, 12)) is not None:
            pts, n = struct.unpack(">QI", h)
            d = read_exact(s.audio, n)
            if d is None:
                break
            if not pts & (1 << 62):
                self.src.emit("push-buffer", Gst.Buffer.new_wrapped(d))
                self.down += len(d)

    def _commands(self):
        for line in sys.stdin:
            if line.strip() in ("mute", "unmute"):
                self.muted = line.strip() == "mute"

    def stop(self):
        note(f"[call-audio] down {self.down // 1000} kB, up {self.up // 1000} kB")
        if self.sock:
            close(self.sock)
        if self.mic:
            self.mic.terminate()
        if self.port:
            adb(self.serial, "forward", "--remove", f"tcp:{self.port}", timeout=5)
        if self.session:
            self.session.stop()


def run(argv):
    p = argparse.ArgumentParser(prog="portoid call-audio")
    p.add_argument("--serial", required=True)
    c = CallAudio(p.parse_args(argv).serial)

    def stop(*_):
        c.stop()
        os._exit(0)
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    try:
        c.start()
    except (S.SessionError, OSError) as e:
        note(f"ERROR: {e}")
    stop()
