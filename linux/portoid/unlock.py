"""The phone's PIN, and typing it: to unlock the phone, and to answer a fingerprint prompt an app in a window
asked for. The PIN is in the desktop keyring; it's read only after a fingerprint (or password) here. Like the
Mac's fallback mode, that check is Portoid's own: the keyring itself doesn't enforce it."""
import subprocess
import threading
import time

from .base import ADB, COMPANION, adb, bg, companion, log, main, prefs, run, secret_clear, secret_get, secret_set, sh


def has_pin(key):
    return bool(secret_get(f"pin:{key}"))


def save_pin(key, pin):
    if not pin:
        secret_clear(f"pin:{key}")
        return True
    return pin.isascii() and pin.isalnum() and bool(secret_set(f"pin:{key}", pin, "phone PIN"))


def confirm():
    """Is it really you? A fingerprint where there's a reader with one enrolled, else the desktop's password box."""
    user = subprocess.run(["id", "-un"], capture_output=True, text=True).stdout.strip()
    if "#0" in run(["fprintd-list", user], timeout=5).out:
        r = run(["fprintd-verify"], timeout=20)
        if "verify-match" in r.out:
            return True
        log("unlock", "fingerprint not matched; asking for the password")
    return run(["pkexec", "/usr/bin/true"], timeout=60).ok


def is_locked(serial):
    return "isKeyguardShowing=true" in sh(serial, "dumpsys window | grep -m1 isKeyguardShowing").out


def needs_first_unlock(serial):
    """Apps run on virtual displays behind the lock screen; only before the first unlock since a reboot, while
    their data is still encrypted, can't they start."""
    r = sh(serial, "dumpsys user | grep -m1 'State:'").out
    return "State:" in r and "RUNNING_UNLOCKED" not in r


def screen_off(serial):
    out = sh(serial, "dumpsys power | grep -A1 'Power Group powerGroupId: 0' | grep -o 'current wakefulness: [0-9]*'").out.split()
    return bool(out) and out[-1] != "1"


def wake(serial):
    sh(serial, "input -d 0 keyevent KEYCODE_WAKEUP")


def guarded(pin, require_typing):
    """Phone shell lines that type the PIN on the phone's own screen only if the system's own PIN entry has
    focus there right now (the phone app checks), so it never lands in an app's text box."""
    type_ = f"input -d 0 text {pin}; input -d 0 keyevent KEYCODE_ENTER"
    fallback = "echo pin-not-ready" if require_typing else \
        f"if dumpsys window | grep -q isKeyguardShowing=true; then {type_}; else echo pin-not-ready; fi"
    return f"""r=$(am broadcast -n {COMPANION}/.Command --es cmd pin-ready 2>/dev/null </dev/null)
case "$r" in
*'data="b2s="'*) {type_} ;;
*'data="b2Zm"'*) {fallback} ;;
*'data="'*) echo pin-not-ready ;;
*) {fallback} ;;
esac
exit
"""


def unlock(t):
    """Blocking. None if it worked, else why not ("" if you cancelled)."""
    if not has_pin(t.key):
        return "The phone needs unlocking. Unlock it, or save its PIN in Settings so Portoid can."
    if not confirm():
        return ""
    pin = secret_get(f"pin:{t.key}") or ""
    if not (pin.isascii() and pin.isalnum()):
        return "Save the phone’s PIN again in Settings."
    size = sh(t.serial, "wm size").out.split()
    w, h = (int(x) for x in size[-1].split("x")) if size and "x" in size[-1] else (1080, 2340)
    # On adb's stdin, not its command line, so the PIN never shows up in `ps`.
    adb(t.serial, "shell", input=f"input -d 0 keyevent KEYCODE_WAKEUP </dev/null\nsleep 0.3\n"
        f"input -d 0 swipe {w // 2} {h * 4 // 5} {w // 2} {h // 4} 200 </dev/null\nsleep 0.5\n{guarded(pin, False)}")
    for _ in range(6):
        time.sleep(0.4)
        if not is_locked(t.serial):
            return None
    return "Couldn’t unlock the phone. Check the PIN saved in Settings."


class PromptWatcher:
    """Fingerprint prompts for apps in Portoid's windows. Android shows them on the phone's own screen, usually
    asleep, so they'd time out unseen. The phone's log says which app is asking."""

    def __init__(self, hub):
        self.hub, self._p, self._serial, self._busy, self._last = hub, None, None, False, {}

    def update(self):
        t = self.hub.phone
        want = t.serial if t and not t.is_tunnel and self.hub.windows.sessions else None
        if want == self._serial and (not want or self._p.poll() is None):
            return
        self.stop()
        if want:
            self._serial = want
            self._p = subprocess.Popen([ADB, "-s", want, "logcat", "-T", "1", "-v", "brief", "BiometricService/PreAuthInfo:D", "*:S"],
                                       stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            threading.Thread(target=self._read, args=(self._p,), daemon=True).start()

    def stop(self):
        if self._p:
            self._p.terminate()
        self._p = self._serial = None

    def _read(self, p):
        for raw in p.stdout:
            _, found, rest = raw.decode(errors="replace").partition("Package: ")
            if found:
                main(self._asked, rest.split()[0])

    def _asked(self, pkg):
        s = self.hub.windows.find(pkg)
        if s and not self._busy and time.monotonic() - self._last.get(pkg, -99) > 15:
            self._busy = True
            bg(self._answer, s, pkg, self.hub.phone, done=lambda _r: setattr(self, "_busy", False))

    def _answer(self, s, pkg, t):
        up = "dumpsys window windows | grep -c 'Window{.*BiometricPrompt}'"
        for _ in range(10):   # apps check first and ask a moment later: wait for the prompt itself
            if sh(t.serial, up).out.strip() not in ("", "0"):
                break
            time.sleep(0.5)
        else:
            return
        self._last[pkg] = time.monotonic()

        def sensor(why):
            wake(t.serial)
            log("unlock", f"prompt from a window: {why}")
            main(s.tell, "unlock sensor")
        if not prefs["unlockOnRequest"] or not has_pin(t.key):
            return sensor("no PIN saved")
        main(s.tell, "unlock confirm")
        if not confirm():
            log("unlock", "cancelled here")
            return main(s.tell, "unlock done")
        pin = secret_get(f"pin:{t.key}") or ""
        if not (pin.isascii() and pin.isalnum()):
            return main(s.tell, "unlock done")
        main(s.tell, "unlock entering")
        was_off = screen_off(t.serial)
        # Only now: the prompt is drawn, and readable, only while the screen is on; and a locked phone would
        # have fallen asleep again meanwhile, which cancels it.
        wake(t.serial)
        tapped = ""
        for _ in range(8):
            r = companion(t.serial, ["--es", "cmd", "prompt-use-pin"])
            tapped = r[1] if r else "no answer"
            if tapped in ("ok", "off"):
                break
            time.sleep(0.5)
        if tapped != "ok":   # never tap a guessed position: on the lock screen it could press anything
            return sensor(f"Use PIN: {tapped}")
        time.sleep(0.8)
        if "pin-not-ready" in adb(t.serial, "shell", input=guarded(pin, True)).out:
            return sensor("the PIN screen didn't have focus")
        log("unlock", "entered the PIN for a fingerprint prompt")
        time.sleep(1.2)
        if was_off:
            sh(t.serial, "input -d 0 keyevent KEYCODE_SLEEP")
        main(s.tell, "unlock done")
