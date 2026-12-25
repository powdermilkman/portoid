"""Video and sound from the phone, through GStreamer."""
import gi

gi.require_version("Gst", "1.0")
gi.require_version("GstApp", "1.0")
gi.require_version("GstVideo", "1.0")
from gi.repository import GLib, Gst, GstApp, GstVideo  # noqa: F401  (GstApp adds appsrc's methods)

Gst.init(None)


def _rgb(y, u, v):
    """BT.709 limited range → 0…1 sRGB."""
    y, u, v = (y - 16) * 1.1644, u - 128, v - 128
    return tuple(min(1.0, max(0.0, c / 255)) for c in (y + 1.7927 * v, y - 0.2132 * u - 0.5329 * v, y + 2.1124 * u))


class Player:
    """H.264/H.265 packets → a GTK paintable, each frame shown as soon as it's decoded."""

    def __init__(self, codec, on_frame, on_error):
        self.on_frame, self._config = on_frame, b""
        n = "h265" if codec == b"h265" else "h264"
        self.pipe = Gst.parse_launch(
            f"appsrc name=src format=time is-live=true max-bytes=0 caps=video/x-{n},stream-format=byte-stream,alignment=au "
            f"! {n}parse ! avdec_{n} name=dec thread-type=slice output-corrupt=false ! videoconvert name=conv "
            "! gtk4paintablesink name=sink sync=false qos=false")
        self.src = self.pipe.get_by_name("src")
        self.paintable = self.pipe.get_by_name("sink").props.paintable
        self.pipe.get_by_name("dec").get_static_pad("src").add_probe(Gst.PadProbeType.BUFFER, self._probe)
        bus = self.pipe.get_bus()
        bus.add_signal_watch()
        bus.connect("message::error", lambda _b, m: on_error(m.parse_error()[0].message))
        self.pipe.set_state(Gst.State.PLAYING)

    def push(self, data, pts, config):
        if config:
            self._config = data
            return
        if self._config:
            data, self._config = self._config + data, b""
        b = Gst.Buffer.new_wrapped(data)
        b.pts = pts * 1000
        self.src.emit("push-buffer", b)

    def _probe(self, pad, info):
        buf, caps = info.get_buffer(), pad.get_current_caps()
        if caps:
            self.on_frame(Frame(buf, GstVideo.VideoInfo.new_from_caps(caps)))
        return Gst.PadProbeReturn.OK

    def stop(self):
        self.pipe.get_bus().remove_signal_watch()
        self.pipe.set_state(Gst.State.NULL)


class Frame:
    """A decoded frame, for reading a few pixels of. Only valid inside `on_frame`."""

    def __init__(self, buf, info):
        self.width, self.height, self._buf = info.width, info.height, buf
        meta = GstVideo.buffer_get_video_meta(buf)
        self._off = list(meta.offset if meta else info.offset)
        self._stride = list(meta.stride if meta else info.stride)
        self.planar = info.finfo.name in ("I420", "Y42B", "Y444")
        self._half = 0 if info.finfo.name == "Y444" else 1
        self._halfv = 1 if info.finfo.name == "I420" else 0

    def row(self, y, points=24):
        """Colours along a row, evenly spaced."""
        y = min(max(int(y), 0), self.height - 1)
        yy = self._buf.extract_dup(self._off[0] + y * self._stride[0], self.width)
        cw = self.width >> self._half
        cy = y >> self._halfv
        u = self._buf.extract_dup(self._off[1] + cy * self._stride[1], cw)
        v = self._buf.extract_dup(self._off[2] + cy * self._stride[2], cw)
        xs = [int((i + 0.5) * self.width / points) for i in range(points)]
        return [_rgb(yy[x], u[min(x >> self._half, cw - 1)], v[min(x >> self._half, cw - 1)]) for x in xs]

    def rows(self, ys):
        """(typical colour, darkest, brightest) over some rows."""
        px = [p for y in ys for p in self.row(y)]
        luma = [0.2126 * r + 0.7152 * g + 0.0722 * b for r, g, b in px]
        mid = sorted(range(len(px)), key=luma.__getitem__)[len(px) // 2]
        return px[mid], min(luma), max(luma)


class AudioOut:
    """The phone's raw 48 kHz stereo sound, to the default output."""

    def __init__(self, name):
        self.pipe = Gst.parse_launch(
            "appsrc name=src format=time is-live=true do-timestamp=true max-bytes=0 "
            "caps=audio/x-raw,format=S16LE,rate=48000,channels=2,layout=interleaved "
            "! queue max-size-time=200000000 leaky=downstream ! audioconvert ! audioresample "
            "! pulsesink name=sink sync=false buffer-time=80000")
        s = Gst.Structure.new_empty("props")
        s.set_value("application.name", name)
        self.pipe.get_by_name("sink").props.stream_properties = s
        self.src = self.pipe.get_by_name("src")
        self.pipe.set_state(Gst.State.PLAYING)

    def push(self, data):
        self.src.emit("push-buffer", Gst.Buffer.new_wrapped(data))

    def stop(self):
        self.pipe.set_state(Gst.State.NULL)
