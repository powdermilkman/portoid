"""A window's way to the phone without Wireless debugging: an encrypted port opened by Portoid's helper
there (helper/…/Tunnel.java has the protocol; Sources/PortoidTunnel is the Mac's side of it)."""
import base64
import hashlib
import hmac
import os
import socket
import struct
import threading

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM


def read_exact(s, n):
    """n bytes, or None if the other end closed first."""
    out = bytearray()
    while len(out) < n:
        try:
            d = s.recv(min(n - len(out), 1 << 20))
        except OSError:
            return None
        if not d:
            return None
        out += d
    return bytes(out)


def close(s):
    try:
        s.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass
    s.close()


class TunnelError(Exception):
    pass


class Stream:
    def __init__(self, s, send, receive):
        self.s, self._send, self._recv = s, AESGCM(send), AESGCM(receive)
        self._sent = self._received = 0
        self._lock = threading.Lock()

    def read(self):
        """The next message; None at the end, or if it wasn't sealed with this window's key."""
        h = read_exact(self.s, 4)
        n = struct.unpack(">I", h)[0] if h else 0
        if not 16 <= n <= 64 * 1024 + 16:
            return None
        d = read_exact(self.s, n)
        if d is None:
            return None
        try:
            plain = self._recv.decrypt(struct.pack(">IQ", 0, self._received), d, None)
        except InvalidTag:
            return None
        self._received += 1
        return plain

    def write(self, data):
        with self._lock:
            try:
                for i in range(0, max(len(data), 1), 64 * 1024):
                    box = self._send.encrypt(struct.pack(">IQ", 0, self._sent), data[i:i + 64 * 1024], None)
                    self._sent += 1
                    self.s.sendall(struct.pack(">I", len(box)) + box)
                return True
            except OSError:
                return False

    def close(self):
        close(self.s)


class Tunnel:
    def __init__(self, line):
        """"<port> <address>[,<address>…] <base64 key>"."""
        try:
            port, hosts, key = line.split()
            self.port, self.hosts, self.key = int(port), hosts.split(","), base64.b64decode(key)
        except ValueError:
            raise TunnelError("The phone can’t be reached without debugging.") from None
        if len(self.key) != 32:
            raise TunnelError("Bad tunnel key.")
        self.host = self.hosts[0]
        self._listener = None

    def find_phone(self):
        """Finds the address that answers (the phone may be on Wi-Fi and host a hotspot at once)."""
        errors = []
        for h in self.hosts:
            try:
                socket.create_connection((h, self.port), 4).close()
                self.host = h
                return
            except OSError as e:
                errors.append(f"{h}: {e}")
        raise TunnelError(f"Couldn’t reach the phone ({'; '.join(errors)}).")

    def open(self, request):
        """One connection, for the one thing `request` names."""
        try:
            s = socket.create_connection((self.host, self.port), 5)
            s.settimeout(None)
            s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            mine = os.urandom(16)
            s.sendall(b"PT1\n" + mine)
        except OSError as e:
            raise TunnelError(f"Couldn’t reach the phone: {e}") from None
        theirs = read_exact(s, 16)
        if theirs is None:
            close(s)
            raise TunnelError("The phone closed the connection.")

        def derive(way):
            return hmac.digest(self.key, f"portoid tunnel v1 {way}".encode() + mine + theirs, hashlib.sha256)
        st = Stream(s, derive("m2p"), derive("p2m"))
        answer = st.read() if st.write(request.encode()) else None
        if answer != b"ok":
            st.close()
            raise TunnelError(answer.decode(errors="replace") if answer else "The phone didn’t accept the connection.")
        return st

    def forward(self, name):
        """What `adb forward` does: a loopback port here to a socket on the phone."""
        ls = socket.create_server(("127.0.0.1", 0))
        self._listener = ls

        def accept():
            while True:
                try:
                    c, _ = ls.accept()
                except OSError:
                    return
                # Before taking the next one: the server tells its sockets apart only by arrival order.
                try:
                    up = self.open("connect " + name)
                except TunnelError:
                    close(c)
                    continue
                threading.Thread(target=self._up, args=(c, up), daemon=True).start()
                threading.Thread(target=self._down, args=(c, up), daemon=True).start()
        threading.Thread(target=accept, daemon=True).start()
        return ls.getsockname()[1]

    @staticmethod
    def _up(c, up):
        try:
            while (d := c.recv(65536)) and up.write(d):
                pass
        except OSError:
            pass
        up.close()
        close(c)

    @staticmethod
    def _down(c, up):
        try:
            while (d := up.read()) is not None:
                c.sendall(d)
        except OSError:
            pass
        up.close()
        close(c)

    def stop_forward(self):
        if self._listener:
            close(self._listener)
            self._listener = None
