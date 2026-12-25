# SPDX-License-Identifier: GPL-3.0-only
"""Private one-output compositor with a frozen hack but live frame capture."""
import contextlib
import io
import os
from pathlib import Path
import signal
import socket
import subprocess as sp
import time

from PIL import Image, ImageChops

from verify import Status, descendants, eventually, frame_inodes, process, task


def delta(a, b):
    r, g, b = ImageChops.difference(a, b).convert("RGB").split()
    return a.width * a.height - ImageChops.lighter(ImageChops.lighter(r, g), b).histogram()[0]


@contextlib.contextmanager
def sway(root, evidence):
    for name in ("home", "runtime", "private"):
        (root / name).mkdir(mode=0o700)
    cfg = root / "sway.conf"
    cfg.write_text("output HEADLESS-1 mode 320x240 pos 0 0\nseat seat0 fallback true\n")
    env = dict(HOME=str(root / "home"), PATH=os.environ["PATH"], LC_ALL="C",
               TMPDIR=str(root / "private"), XDG_RUNTIME_DIR=str(root / "runtime"))
    if "DBUS_SESSION_BUS_ADDRESS" in os.environ:
        env["DBUS_SESSION_BUS_ADDRESS"] = os.environ["DBUS_SESSION_BUS_ADDRESS"]
    sway_env = dict(env, WLR_BACKENDS="headless", WLR_HEADLESS_OUTPUTS="1", WLR_RENDERER="pixman",
                    WLR_LIBINPUT_NO_DEVICES="1", XKB_DEFAULT_LAYOUT="us")
    with (evidence / "sway.log").open("wb") as log, process("sway", "--config", cfg, env=sway_env, stderr=log, stdout=log) as p:
        def wayland():
            assert p.poll() is None, (evidence / "sway.log").read_text()
            return next((f.name for f in (root / "runtime").glob("wayland-*") if f.is_socket()), None)

        yield dict(env, WAYLAND_DISPLAY=eventually(wayland)), p.pid
        assert p.poll() is None, "private compositor died"


class Client:
    def __init__(self, proc, control, status, env, log):
        self.proc, self.control, self.status, self.env, self.log = proc, control, status, env, log
        self.frozen = set()
        self.seen = set()

    def logs(self):
        return self.log.read_bytes()

    def healthy(self):
        assert self.proc.poll() is None, self.logs()
        current = descendants(self.proc)
        self.seen.update(current)
        assert any(v.name == "Xvfb" and v.state != "Z" for v in current.values()), current
        return current

    def image(self):
        self.healthy()
        png = sp.check_output(["grim", "-o", "HEADLESS-1", "-"], env=self.env, timeout=4)
        with Image.open(io.BytesIO(png)) as im:
            rgb = im.convert("RGB")
        assert rgb.size == (320, 240) and rgb.getbbox(), "missing rendered pixels"
        return rgb

    def freeze(self, hack="bsod"):
        pid = next(pid for pid, entry in self.healthy().items() if entry.name == hack)
        os.kill(pid, signal.SIGSTOP)
        self.frozen.add(pid)
        eventually(lambda: task(pid).state == "T")
        # Let in-flight captures finish. Only the hack is frozen, not Xvfb.
        time.sleep(.17)
        return pid

    def command(self, cmd, expected):
        self.control.sendall(cmd.encode() + b"\n")
        assert (reply := self.status.read()) == expected, (cmd, reply, self.logs())

    def shared_buffer(self, sway_pid):
        xvfb, = [pid for pid, val in self.healthy().items() if val.name == "Xvfb"]
        own = frame_inodes(self.proc.pid)
        assert len(own) == 1 and own == frame_inodes(xvfb) and own <= frame_inodes(sway_pid)
        return own


@contextlib.contextmanager
def client(exe, env, log, *flags):
    read, write = os.pipe2(os.O_CLOEXEC)
    child, parent = socket.socketpair()
    with child, parent, os.fdopen(read, "rb", buffering=0), log.open("wb") as err:
        try:
            with process(exe, "--hack", "bsod", "--render-scale", "1", "--live-control", "--status-fd", str(write), *flags,
                         stdin=child, pass_fds=(write,), env=env, stderr=err) as proc:
                os.close(write)
                write = -1
                c = Client(proc, parent, Status(read), env, log)
                try:
                    assert c.status.read() == "READY", c.logs()
                    yield c
                finally:
                    c.seen.update(descendants(proc))
                    for pid in c.frozen:
                        if task(pid):
                            os.kill(pid, signal.SIGCONT)
                    proc.terminate()
                    assert proc.wait(5) == 0, c.logs()
                    assert not {pid for pid in c.seen if task(pid)}, "leaked renderer PID"
                    assert not list(Path(env["TMPDIR"]).iterdir()), "leaked renderer directory"
        finally:
            if write != -1:
                os.close(write)
