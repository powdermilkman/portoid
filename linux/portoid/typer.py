"""Text Android's key injection can't type (emoji, most non-Latin letters) goes to the phone app's typing
service instead, through one long-lived adb shell, so each insert costs one broadcast."""
import base64
import queue
import re
import subprocess
import threading

from .base import ADB, COMPANION, main


class Typer:
    def __init__(self, serial, fallback, log):
        self.serial, self.fallback, self.log = serial, fallback, log
        self.pending = 0   # sent and unanswered: while any are, all typing goes this way, in order
        self._shell = None
        self._waiting = queue.SimpleQueue()

    def type(self, text, display):
        if not self._shell or self._shell.poll() is not None:
            self._open()
        self.pending += 1
        self._waiting.put(text)
        b64 = base64.b64encode(text.encode()).decode()
        cmd = (f"am broadcast -n {COMPANION}/.Command --es cmd type --es text64 {b64} --ei display {display} "
               "2>/dev/null </dev/null | grep -o 'data=\"[^\"]*\"' || echo 'data=\"ZmFpbA==\"'\n")
        try:
            self._shell.stdin.write(cmd.encode())
            self._shell.stdin.flush()
        except OSError:
            pass   # its reader hands everything waiting to the fallback

    def _open(self):
        p = self._shell = subprocess.Popen([ADB, "-s", self.serial, "shell"], stdin=subprocess.PIPE,
                                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        waiting = self._waiting = queue.SimpleQueue()

        def read():
            for raw in p.stdout:
                m = re.search(rb'data="([^"]*)"', raw)
                if m:
                    try:
                        answer = base64.b64decode(m[1]).decode(errors="replace")
                    except ValueError:
                        answer = "?"
                    main(self._answered, waiting.get(), answer)
            while not waiting.empty():
                main(self._answered, waiting.get(), "lost the phone")
        threading.Thread(target=read, daemon=True).start()

    def _answered(self, text, answer):
        self.pending -= 1
        if answer != "ok":
            self.log(f"typing service: {answer}")
            self.fallback(text)

    def retarget(self, serial):
        if serial != self.serial:
            self.serial = serial
            self.stop()

    def stop(self):
        if self._shell:
            self._shell.terminate()
            self._shell = None
