"""The phone's storage in the Files sidebar: a small WebDAV server on this computer only, under an address
nobody can guess (the same each time, so thumbnails and bookmarks last), reading and writing the phone through adb's file protocol. GNOME mounts it (gio mount)."""
import re
import secrets
import socket
import stat as st
import struct
import threading
import time
from email.utils import formatdate
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import quote as urlquote
from urllib.parse import unquote, urlsplit
from xml.sax.saxutils import escape

from .base import bg, log, prefs, quote, run, sh
from .thumbs import Thumbs
from .tunnel import close, read_exact

ROOT = "/sdcard"


class AdbError(OSError):
    pass


def service(serial, name):
    """A connection to one adb service on the phone (what `adb -s … shell/exec-out/push` use underneath)."""
    s = socket.create_connection(("127.0.0.1", 5037), 5)
    s.settimeout(60)
    try:
        for req in (f"host:transport:{serial}", name):
            b = req.encode()
            s.sendall(f"{len(b):04x}".encode() + b)
            if read_exact(s, 4) != b"OKAY":
                raise AdbError(f"adb refused {name.split(':')[0]}")
    except BaseException:
        close(s)
        raise
    return s


def entries(serial, path):
    """[(name, mode, size, mtime)] of a folder."""
    s = service(serial, "sync:")
    try:
        b = path.encode()
        s.sendall(b"LIS2" + struct.pack("<I", len(b)) + b)
        out = []
        while (h := read_exact(s, 4)) == b"DNT2":
            err, _dev, _ino, mode, _nl, _uid, _gid, size, _at, mt, _ct, n = struct.unpack("<IQQIIIIQqqqI", read_exact(s, 72))
            name = read_exact(s, n).decode(errors="surrogateescape")
            if not err and name not in (".", ".."):
                out.append((name, mode, size, mt))
        return out
    finally:
        close(s)


def stat(serial, path):
    """(mode, size, mtime), or None if it isn't there."""
    s = service(serial, "sync:")
    try:
        b = path.encode()
        s.sendall(b"STA2" + struct.pack("<I", len(b)) + b)
        d = read_exact(s, 72)
        if not d:
            raise AdbError("no answer")
        _id, err, _dev, _ino, mode, _nl, _uid, _gid, size, _at, mt, _ct = struct.unpack("<4sIQQIIIIQqqq", d)
        return None if err else (mode, size, mt)
    finally:
        close(s)


def send(serial, path, src, length):
    """Writes `length` bytes from `src` to a file on the phone."""
    s = service(serial, "sync:")
    try:
        b = f"{path},{0o100660}".encode()
        s.sendall(b"SEND" + struct.pack("<I", len(b)) + b)
        while length:
            d = src.read(min(65536, length))
            if not d:
                raise AdbError("upload cut short")   # closing without DONE makes the phone drop the file
            s.sendall(b"DATA" + struct.pack("<I", len(d)) + d)
            length -= len(d)
        s.sendall(b"DONE" + struct.pack("<I", int(time.time())))
        if read_exact(s, 4) != b"OKAY":
            raise AdbError("the phone refused the file")
    finally:
        close(s)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "Portoid"

    def log_message(self, *_a):
        pass

    def _path(self, url=None):
        """The phone path asked for, or None if the secret is wrong or it leaves the storage folder."""
        parts = unquote(urlsplit(url or self.path).path).strip("/").split("/")
        if not secrets.compare_digest(parts[0].encode(), self.server.token.encode()) or ".." in parts or any("\0" in p for p in parts):
            return None
        return "/".join([ROOT, *filter(None, parts[1:])])

    def _reply(self, code, body=b"", kind="text/plain", **headers):
        self.send_response(code)
        for k, v in headers.items():
            self.send_header(k.replace("_", "-"), v)
        if body:
            self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _do(self, fn):
        host = self.headers.get("Host", "")
        p = self._path()
        if p is None or host.split(":")[0] not in ("127.0.0.1", self.server.host):   # (a web page can't reach it under another name)
            self.close_connection = True
            return self._reply(404)
        if self.command != "PUT":
            n = int(self.headers.get("Content-Length") or 0)
            self.rfile.read(min(n, 1 << 20))
        try:
            fn(p)
        except OSError as e:
            log("files", f"{self.command}: {e}")
            self.close_connection = True
            try:
                self._reply(503)
            except OSError:
                pass

    def do_OPTIONS(self):
        self._do(lambda _p: self._reply(200, DAV="1", Allow="OPTIONS, GET, HEAD, PUT, DELETE, MKCOL, MOVE, COPY, PROPFIND"))

    def do_PROPFIND(self):
        self._do(self._propfind)

    def _propfind(self, p):
        serial = self.server.serial
        me = stat(serial, p)
        if not me:
            return self._reply(404)
        rows = [("", me)]
        if st.S_ISDIR(me[0]) and self.headers.get("Depth", "1") != "0":
            inside = entries(serial, p)
            if self.server.thumbs:
                self.server.thumbs.listed(p, inside)
            rows += [(n, (m, z, t)) for n, m, z, t in inside]
        base = urlsplit(self.path).path.rstrip("/")
        out = ['<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">']
        for name, (mode, size, mt) in rows:
            d = st.S_ISDIR(mode)
            href = base + ("/" + urlquote(name, errors="surrogateescape") if name else "") + ("/" if d else "")
            shown = name or (self.server.title if p == ROOT else p.rsplit("/", 1)[1])
            out.append(f"<D:response><D:href>{escape(href)}</D:href><D:propstat><D:prop><D:displayname>"
                       f"{escape(shown.encode(errors='replace').decode())}</D:displayname><D:getlastmodified>{formatdate(mt, usegmt=True)}</D:getlastmodified>"
                       + ("<D:resourcetype><D:collection/></D:resourcetype>" if d else f"<D:resourcetype/><D:getcontentlength>{size}</D:getcontentlength>")
                       + "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>")
        self._reply(207, ("".join(out) + "</D:multistatus>").encode(), "application/xml; charset=utf-8")

    def do_HEAD(self):
        self._do(self._get)

    def do_GET(self):
        self._do(self._get)

    def _get(self, p):
        me = stat(self.server.serial, p)
        if not me or st.S_ISDIR(me[0]):
            return self._reply(404 if not me else 200)
        size, start, end, code = me[1], 0, me[1] - 1, 200
        m = re.fullmatch(r"bytes=(\d*)-(\d*)", self.headers.get("Range", ""))
        if m and (m[1] or m[2]) and size:
            start, end = (int(m[1]), min(int(m[2] or end), end)) if m[1] else (max(0, size - int(m[2])), end)
            if start > end:
                return self._reply(416, Content_Range=f"bytes */{size}")
            code = 206
        n = max(0, end - start + 1)
        self.send_response(code)
        self.send_header("Content-Length", str(n))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Last-Modified", formatdate(me[2], usegmt=True))
        if code == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        if self.command == "HEAD" or not n:
            return
        cmd = f"cat {quote(p)}" if not start else f"tail -c +{start + 1} {quote(p)}"
        s = service(self.server.serial, "exec:" + cmd)
        try:
            while n and (d := s.recv(min(262144, n))):
                self.wfile.write(d)
                n -= len(d)
        finally:
            close(s)
        if n:
            self.close_connection = True

    def do_PUT(self):
        self._do(self._put)

    def _put(self, p):
        serial, old = self.server.serial, stat(self.server.serial, p)
        if old and st.S_ISDIR(old[0]):
            return self._reply(405)
        src, n = self.rfile, int(self.headers.get("Content-Length") or 0)
        if "chunked" in self.headers.get("Transfer-Encoding", ""):
            import tempfile
            src = tempfile.TemporaryFile()
            while (k := int(self.rfile.readline().split(b";")[0], 16)):
                src.write(self.rfile.read(k))
                self.rfile.readline()
                n += k
            self.rfile.readline()
            src.seek(0)
        send(serial, p, src, n)
        self._reply(204 if old else 201)

    def _shell(self, cmd, ok):
        r = sh(self.server.serial, cmd, timeout=600)
        self._reply(ok if r.ok else 403)

    def do_MKCOL(self):
        self._do(lambda p: self._reply(405) if stat(self.server.serial, p) else self._shell(f"mkdir {quote(p)}", 201))

    def do_DELETE(self):
        self._do(lambda p: self._reply(403) if p == ROOT else self._reply(404) if not stat(self.server.serial, p)
                 else self._shell(f"rm -rf {quote(p)}", 204))

    def _to(self, p, verb):
        to = self._path(self.headers.get("Destination", ""))
        if not to or ROOT in (p, to) or to == p or to.startswith(p + "/"):
            return self._reply(403)
        old = stat(self.server.serial, to)
        if old and self.headers.get("Overwrite", "T") == "F":
            return self._reply(412)
        self._shell((f"rm -rf {quote(to)} && " if old else "") + f"{verb} {quote(p)} {quote(to)}", 204 if old else 201)

    def do_MOVE(self):
        self._do(lambda p: self._to(p, "mv"))

    def do_COPY(self):
        self._do(lambda p: self._to(p, "cp -r"))


class Sidebar:
    """Mounts the phone in Files while it's connected."""

    def __init__(self, hub=None):
        self.hub, self.server, self.uri, self._busy = hub, None, None, False

    def update(self):
        t = self.hub.phone
        want = t if t and not t.is_tunnel and prefs["filesInSidebar"] else None
        if self._busy or (want.serial if want else None) == (self.server.serial if self.server else None):
            return
        self._busy = True

        def change():
            self.stop()
            if want:
                self.start(want.serial, want.title, want.key)
        bg(change, done=lambda _r: setattr(self, "_busy", False))

    def start(self, serial, title, key):
        port, token = prefs["mounts"].get(key) or (0, secrets.token_urlsafe(18))
        try:
            srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
        except OSError:   # taken
            srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        prefs["mounts"] = {**prefs["mounts"], key: [srv.server_port, token]}
        srv.daemon_threads = True
        srv.serial, srv.title, srv.token, srv.thumbs = serial, title, token, None
        # Files shows the host name, so it's the phone's; anything under .localhost is this computer.
        srv.host = (re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")[:40] or "phone") + ".localhost"
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        self.server, self.uri = srv, f"dav://{srv.host}:{srv.server_port}/{srv.token}/"
        r = run(["gio", "mount", self.uri], timeout=20)
        # Still mounted from a run that didn't get to unmount it: the address is the same, so it works again.
        ok = r.ok or run(["gio", "info", self.uri], timeout=10).ok
        log("files", f"mounted: {ok} {r.err.strip().replace(srv.token, '…')}")
        if ok:
            srv.thumbs = Thumbs(serial, self.uri, ROOT, entries)
            threading.Thread(target=srv.thumbs.ahead, daemon=True).start()
        return ok

    def stop(self):
        if self.server:
            if self.server.thumbs:
                self.server.thumbs.stop()
            run(["gio", "mount", "-u", self.uri], timeout=8)
            self.server.shutdown()
            self.server.server_close()
            self.server = self.uri = None
