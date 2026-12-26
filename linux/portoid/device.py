"""Finding the phone and choosing how to reach it; its battery, density, load and pairing."""
import re
import secrets
import socket
import time
from dataclasses import dataclass, replace

from .base import adb, log, main, prefs, run, sh


@dataclass(frozen=True)
class Transport:
    """One line of `adb devices -l`. The same phone can show up over USB, by its mDNS name and as IP:port."""
    serial: str
    state: str = "device"
    model: str = ""
    device: str = ""
    name: str = ""

    @property
    def kind(self):
        """Preference: a cable, then the mDNS name (adb follows it), then a fixed address."""
        s = self.serial
        if self.is_tunnel:
            return 3
        return 1 if "._adb" in s or s.startswith("adb-") else 2 if ":" in s else 0

    @property
    def label(self):
        return ("USB", "Wi-Fi", "Wi-Fi (address)", "without debugging")[self.kind]

    @property
    def is_tunnel(self):
        return self.serial == "tunnel"

    @property
    def key(self):
        return f"{self.model}/{self.device}"

    @property
    def title(self):
        return self.name or self.model.replace("_", " ")


def parse_devices(out):
    found = []
    for line in out.splitlines()[1:]:
        f = line.split()
        if len(f) >= 2:
            props = dict(p.split(":", 1) for p in f[2:] if ":" in p)
            found.append(Transport(f[0], f[1], props.get("model", f[0]), props.get("device", "")))
    return found


def browse(kind):
    """What avahi has seen: [(name, "address:port")]. IPv4 only, as adb wants."""
    out = []
    for line in run(["avahi-browse", "-tpr", kind], timeout=6).out.splitlines():
        f = line.split(";")
        if len(f) > 8 and f[0] == "=" and f[2] == "IPv4" and (f[3], f"{f[7]}:{f[8]}") not in out:
            out.append((f[3], f"{f[7]}:{f[8]}"))
    return out


def _port_open(addr):
    try:
        host, port = addr.rsplit(":", 1)
        socket.create_connection((host, int(port)), 2).close()
        return True
    except (OSError, ValueError):
        return False


class Problem(Exception):
    def __init__(self, text, pair=False):
        super().__init__(text)
        self.pair = pair


def find():
    """Blocking. The phones ready now, the best connection of each; raises Problem when there's none."""
    from .base import ADB
    if not ADB:
        raise Problem("adb isn’t installed. Install android-tools, or run Portoid’s installer again.")
    all_ = parse_devices(adb("", "devices", "-l").out)
    dead = [t for t in all_ if t.kind and t.state == "offline"]
    refused = False
    if dead:
        for t in dead:
            adb("", "disconnect", t.serial, timeout=5)
        all_ = [t for t in all_ if t not in dead]
    if not any(t.state == "device" for t in all_):
        refused = _connect()
        all_ = parse_devices(adb("", "devices", "-l").out)
    best = {}
    for t in all_:
        if t.state == "device" and (t.key not in best or t.kind < best[t.key].kind):
            best[t.key] = t
    phones, silent = [], False
    for t in best.values():
        r = sh(t.serial, "n=$(settings get secure bluetooth_name); case \"$n\" in ''|null) settings get global device_name;; "
                         "*) echo \"$n\";; esac", timeout=8)
        if r.status == -2:   # adb can keep calling a dead Wi-Fi connection "device"; everything sent to it hangs
            log("connection", f"{t.serial} doesn't answer")
            silent = True
            if t.kind:   # not USB; it comes back by itself once the phone answers
                adb("", "disconnect", t.serial, timeout=5)
            continue
        n = r.out.strip()
        phones.append(replace(t, name=n if n and n != "null" and "rror" not in n else ""))
    if phones:
        return sorted(phones, key=lambda t: (t.key != prefs["preferredDevice"], t.title))
    if silent:
        raise Problem("The phone isn’t answering. Is it on this Wi-Fi?")
    if refused:
        raise Problem("The phone doesn’t trust this computer yet, or no longer does. Pair it.", pair=True)
    if any(t.state == "unauthorized" for t in all_):
        raise Problem("Accept the debugging prompt on the phone.")
    if any(t.state == "offline" for t in all_):
        raise Problem("The phone is offline. Turn Wireless debugging off and on.")
    raise Problem("No phone found. Is Wireless debugging on, on the same Wi-Fi?", pair=True)


def _connect():
    """Tries what the network advertises, then the last address. True if the phone is there but refuses us."""
    services = [a for _, a in browse("_adb-tls-connect._tcp")]
    saved = prefs["lastAddress"]
    host = saved.split(":")[0] + ":"
    refused, tried = False, []
    for addr in sorted(services, key=lambda a: not a.startswith(host)) + ([saved] if saved and saved not in services else []):
        r = adb("", "connect", addr, timeout=8)
        tried.append(f"{addr}: {r.all[:80]}")
        if "connected to" in r.all:
            prefs["lastAddress"] = addr
            log("connection", f"connected to {addr}")
            return False
        if addr in services and "failed to connect" in r.all:
            refused = _port_open(addr)
    log("connection", f"no phone ready; tried {tried}")
    return refused


_density = {}


def density(serial):
    """The phone's own density, which windows must use exactly: many apps measure text with the main
    screen's density and draw it with the window's."""
    at, dpi = _density.get(serial, (0, 0))
    if serial != "tunnel" and time.monotonic() - at > 60:
        out = sh(serial, "wm density", timeout=5).out
        m = re.search(r"Override density: (\d+)", out) or re.search(r"Physical density: (\d+)", out)
        if m:
            dpi = int(m[1])
            _density[serial] = (time.monotonic(), dpi)
            prefs["lastDensity"] = dpi
    return dpi or prefs["lastDensity"] or 420


@dataclass
class Battery:
    level: int
    charging: bool = False
    watts: float = 0
    source: str = ""

    @property
    def icon(self):
        step = min(100, round(self.level / 10) * 10)
        return f"battery-level-{step}{'-charging' if self.charging and step < 100 else '-charged' if self.charging else ''}-symbolic"

    @property
    def text(self):
        return f"{self.level}%" + (f" · {self.watts:.0f} W" if self.charging and self.watts >= 1 else "")


def battery(serial):
    sys = "/sys/class/power_supply/battery"
    out = sh(serial, f"dumpsys battery; for f in current_now voltage_now; do echo \"pw-sysfs $(cat {sys}/$f 2>/dev/null)\"; done").out
    return parse_battery(out)


def parse_battery(out):
    v = dict(l.strip().split(": ", 1) for l in out.splitlines() if ": " in l)
    if not v.get("level", "").isdigit():
        return None
    source = next((s for k, s in (("AC", "wall charger"), ("USB", "USB"), ("Wireless", "wireless"), ("Dock", "dock"))
                   if v.get(f"{k} powered") == "true"), "")
    b = Battery(int(v["level"]), v.get("status") == "2" or (v.get("status") == "5" and bool(source)), source=source)
    nums = [float(n) for n in re.findall(r"^pw-sysfs (-?\d+)$", out, re.M)]
    if b.charging and len(nums) == 2:
        b.watts = abs(nums[0]) / 1e6 * nums[1] / 1e6
    return b


STATS = r"""
pids(){ pgrep -f 'com[.]genymobile[.]scrcpy[.]Server|me[.]tinius[.]portoid' </dev/null; }
ticks(){ t=0; for p in $P; do s=$(cat /proc/$p/stat 2>/dev/null </dev/null) || continue; s=${s##*) }; set -- $s; t=$((t+${12}+${13})); done; echo $t; }
P=$(pids)
echo "c1 $(head -1 /proc/stat)"; echo "p1 $(ticks)"
sleep 1
echo "c2 $(head -1 /proc/stat)"; echo "p2 $(ticks)"
grep -E "^(MemTotal|MemAvailable):" /proc/meminfo
echo "df $(df -k /data | tail -1)"
"""


def stats(serial):
    """{cpu, mine, ram, disk}: fractions, or None."""
    return parse_stats(sh(serial, STATS, timeout=8).out)


def parse_stats(out):
    v = {l.split()[0]: l.split()[1:] for l in out.splitlines() if l.split()}
    try:
        c1, c2 = ([float(x) for x in v[k][1:]] for k in ("c1", "c2"))
        total = sum(c2) - sum(c1)
        idle = c2[3] + c2[4] - c1[3] - c1[4]
        ram, free = (float(v[k][0]) for k in ("MemTotal:", "MemAvailable:"))
        size, used = float(v["df"][1]), float(v["df"][2])
        cpu = min(1, max(0, (total - idle) / total))
        return {"cpu": cpu, "mine": min(cpu, max(0, (float(v["p2"][0]) - float(v["p1"][0])) / total)),
                "ram": 1 - free / ram, "disk": used / size}
    except (KeyError, IndexError, ValueError, ZeroDivisionError):
        return None


class Pairing:
    """"Pair device with QR code": the phone scans a name and password, advertises itself under that name,
    and `adb pair` finishes it. The same scheme Android Studio uses."""

    def __init__(self, on_state):
        self.name = "portoid-" + secrets.token_hex(3)
        self.password = "".join(secrets.choice("abcdefghjkmnpqrstuvwxyz23456789") for _ in range(10))
        self.on_state, self.cancelled = on_state, False

    @property
    def text(self):
        return f"WIFI:T:ADB;S:{self.name};P:{self.password};;"

    def wait(self):
        """Blocking, up to 5 minutes. Reports "pairing", "done" or an error."""
        end = time.monotonic() + 300
        while time.monotonic() < end and not self.cancelled:
            addr = dict(browse("_adb-tls-pairing._tcp")).get(self.name)
            if not addr:
                time.sleep(1)
                continue
            main(self.on_state, "pairing")
            r = self.pair(addr, self.password)
            main(self.on_state, "done" if r is None else r)
            return
        if not self.cancelled:
            main(self.on_state, "The phone didn’t show up. Try again for a new code.")

    @staticmethod
    def pair(addr, code):
        """With an address and code (typed in, or from the QR code). None if it worked, else why not."""
        r = adb("", "pair", addr, timeout=20, input=code + "\n")
        log("connection", f"pair: {'ok' if 'Successfully paired' in r.all else 'failed'}")
        return None if "Successfully paired" in r.all else (r.all.splitlines() or ["Pairing failed."])[-1]
