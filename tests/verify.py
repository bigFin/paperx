#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
import argparse
import contextlib
import ctypes
import errno
from array import array
from collections import Counter
from dataclasses import dataclass
import fcntl
from hashlib import sha256
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import socket
import subprocess as sp
import sys
import tempfile
import termios
import time
import unicodedata

from PIL import Image


def eventually(fn, timeout=12):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        value = fn()
        if value:
            return value
        time.sleep(.01)
    raise AssertionError(f"timed out waiting for {fn!r}")


def read_exact(pipe, length, timeout=8):
    data = bytearray()
    deadline = time.monotonic() + timeout
    while len(data) < length:
        assert select.select([pipe], [], [], max(0, deadline - time.monotonic()))[0], "preview read timed out"
        chunk = os.read(pipe.fileno(), length - len(data))
        assert chunk, "preview ended mid-frame"
        data.extend(chunk)
    return data


@dataclass
class Task:
    state: str
    parent: int
    args: list
    start_ticks: int
    exe: str | None

    @property
    def name(self):
        return Path(self.args[0]).name if self.args else ""


def task(pid, details=False):
    try:
        stat = Path(f"/proc/{pid}/stat").read_text().rsplit(") ", 1)[1].split()
        args = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")[:-1]
    except (FileNotFoundError, ProcessLookupError):
        # A procfs entry can disappear between open() and read().
        return None
    exe = None
    if details:
        with contextlib.suppress(FileNotFoundError, ProcessLookupError):
            exe = os.readlink(f"/proc/{pid}/exe")
    return Task(stat[0], int(stat[1]), [os.fsdecode(a) for a in args], int(stat[19]), exe)


def descendants(proc, details=False):
    out = {}
    pending = [proc.pid]
    while pending:
        parent = pending.pop()
        for file in Path(f"/proc/{parent}/task").glob("*/children"):
            try:
                ids = file.read_text().split()
            except (FileNotFoundError, ProcessLookupError):
                continue
            for pid in map(int, ids):
                if pid not in out and (entry := task(pid, details)) is not None:
                    out[pid] = entry
                    pending.append(pid)
    return out


def frame_inodes(pid):
    # wlroots can unmap its pool between reads; its FD still refers to the
    # same inode as the mappings in paperx and Xvfb.
    inodes = {int(line.split()[4]) for line in Path(f"/proc/{pid}/maps").read_text().splitlines()
              if "/memfd:paperx-frames (deleted)" in line}
    for fd in Path(f"/proc/{pid}/fd").iterdir():
        with contextlib.suppress(FileNotFoundError):
            if os.readlink(fd) == "/memfd:paperx-frames (deleted)":
                inodes.add(fd.stat().st_ino)
    return inodes


def buffer_commits(trace):
    attached = set()
    counts = Counter()
    for line in trace.splitlines():
        match = re.search(rb"-> wl_surface[@#](\d+)\.(attach|commit)\((.*)\)$", line)
        if not match:
            continue
        surface, method, args = match.groups()
        if method == b"attach":
            if args.startswith((b"wl_buffer@", b"wl_buffer#")):
                attached.add(surface)
            else:
                attached.discard(surface)
        elif surface in attached:
            counts[int(surface)] += 1
            attached.remove(surface)
    return counts


@contextlib.contextmanager
def process(*args, **kwargs):
    p = sp.Popen(args, **kwargs)
    try:
        yield p
    finally:
        if p.poll() is None:
            p.terminate()
            p.send_signal(signal.SIGCONT)
            try:
                p.wait(5)
            except sp.TimeoutExpired:
                p.kill()
                p.wait(5)
        for handle in [p.stdin, p.stdout, p.stderr]:
            if handle is not None:
                handle.close()


class Status:
    def __init__(self, fd):
        self.fd = fd
        self.buf = b""

    def read(self, timeout=12):
        end = time.monotonic() + timeout
        while b"\n" not in self.buf:
            if not select.select([self.fd], [], [], max(0, end - time.monotonic()))[0]:
                return None
            data = os.read(self.fd, 8192)
            assert data, "status pipe closed before reply"
            self.buf += data
        line, self.buf = self.buf.split(b"\n", 1)
        return line.decode()


def verify_bar_cycle(wallpaper, screenshot, seen_pids, ids_2d, attempt, *, follow_bars):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    allowed = {"xmatrix", "phosphor"}
    exclude = ",".join(h for h in ids_2d if h not in allowed)
    def now():
        return time.clock_gettime(time.CLOCK_BOOTTIME)

    started = now()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as tx, \
         wallpaper("--hack", "bsod", "--category", "2d", "--exclude-hacks", exclude,
                   "--beat-clock", str(port), "--cycle-bars", "1", "--output", "HEADLESS-1") as (p, status):
        def snapshot():
            snap = descendants(p, details=True)
            seen_pids.update(snap)
            return snap

        def record(phase, snap):
            elapsed = now() - started
            print("cycle diagnostic " + json.dumps(dict(attempt=attempt, phase=phase, paperx_pid=p.pid,
                  elapsed_s=elapsed, descendants=[dict(pid=pid, ppid=e.parent, exe=e.exe,
                  cmdline=e.args, state=e.state, start_ticks=e.start_ticks) for pid, e in sorted(snap.items())])), flush=True)
            return elapsed

        def producers(snap):
            # Only direct producers count. BSOD can launch and reap a short-lived
            # xscreensaver-getimage helper without changing wallpaper sessions.
            return {pid: (e.start_ticks, e.exe, tuple(e.args)) for pid, e in snap.items()
                    if e.parent == p.pid and e.exe and Path(e.exe).name == e.name and
                    ((e.name == "Xvfb" and "-displayfd" in e.args) or
                     (Path(e.exe).parent.name == "xscreensaver" and e.args[1:] == ["--root"]))}

        def send(beat, playing, seq):
            when = now() - started
            tx.sendto(f"PAPERBEAT/1 120 {beat:.3f} 4 {playing} {seq} verify".encode(), ("127.0.0.1", port))
            print(f"cycle packet: attempt {attempt}, elapsed {when:.6f}s, beat {beat}, playing {playing}", flush=True)
            return when

        assert status.read() == "READY"
        before = snapshot()
        record("ready-before-packets", before)
        active = producers(before)
        assert sorted(Path(exe).name for _, exe, _ in active.values()) == ["Xvfb", "bsod"], before
        assert screenshot("HEADLESS-1")[0]

        # Keep the original stop, beat-zero, and mid-bar stimulus. The running
        # oscillator can legitimately reach beat 4 on its own at 120 BPM.
        send(0, 0, 1)
        time.sleep(.05)
        at_zero = send(0, 1, 2)
        time.sleep(.15)
        at_two = send(2, 1, 3)
        time.sleep(.15)
        after = snapshot()
        elapsed = record("before-bar-one", after)
        earliest = min(at_zero + 2, at_two + 1)
        assert elapsed < earliest, ("fixture overshot earliest predicted bar 1", elapsed, earliest)
        assert producers(after) == active, "producer changed before bar 1; see cycle diagnostic snapshots"
        print(f"cycle pre-boundary PASS {attempt}: elapsed {elapsed:.6f}s, earliest bar {earliest:.6f}s, "
              f"all-descendant PID set changed={before.keys() != after.keys()}", flush=True)
        assert screenshot("HEADLESS-1")[0]
        if not follow_bars:
            p.terminate()
            assert p.wait(5) == 0
            return

        def swapped(previous, wanted, bar):
            deadline = now() + 12
            samples = 0
            while now() < deadline:
                assert screenshot("HEADLESS-1")[0], f"blank frame during PAPERBEAT/1 bar-{bar} warm-swap"
                samples += 1
                snap = snapshot()
                current = producers(snap)
                if previous.keys().isdisjoint(snap) and len(current) == 2:
                    names = {Path(exe).name for _, exe, _ in current.values()}
                    if "Xvfb" in names and (names & wanted):
                        record(f"after-bar-{bar}", snap)
                        return current, next(iter(names & wanted)), samples
                time.sleep(.03)
            raise AssertionError(f"PAPERBEAT/1 bar {bar} did not switch to a distinct allowed 2d hack")

        send(4, 1, 4)
        active, first, samples1 = swapped(active, allowed, 1)
        send(5, 1, 5)
        time.sleep(.05)
        send(8, 1, 6)
        _, second, samples2 = swapped(active, allowed - {first}, 2)
        assert p.poll() is None and screenshot("HEADLESS-1")[0]
        p.terminate()
        assert p.wait(5) == 0
    print(f"Sway PAPERBEAT/1 --beat-clock {port} --cycle-bars 1 --category 2d: "
          f"bsod -> {first} ({samples1} nonblank samples) -> {second} ({samples2} nonblank samples), same PID")


def run(exe, cycle_repeats=1):
    tools = {name: shutil.which(name) for name in ("sway", "swaymsg", "grim", "xdpyinfo", "wtype")}
    assert all(tools.values()), f"missing fixture tools: {[n for n, path in tools.items() if not path]}"
    # PID 1 in a container need not reap orphans. Adopt them in this fixture
    # to distinguish a live leak from the zombies that the OS must reap.
    libc = ctypes.CDLL(None, use_errno=True)
    assert libc.prctl(36, 1, 0, 0, 0) == 0  # PR_SET_CHILD_SUBREAPER
    with tempfile.TemporaryDirectory(prefix="paperx-test-") as scratch:
        root = Path(scratch)
        for name in ("home", "private", "runtime"):
            (root / name).mkdir(mode=0o700)
        clean = {"HOME": str(root / "home"), "PATH": "/usr/bin:/bin", "TMPDIR": str(root / "private"), "LC_ALL": "C"}
        assert not {"DISPLAY", "WAYLAND_DISPLAY"} & clean.keys()
        seen_pids = set()

        def cleanup(label):
            assert not list((root / "private").iterdir()), label
            survivors = {pid: (entry.state, entry.parent, entry.name) for pid in seen_pids if (entry := task(pid))}
            assert not survivors, (label, survivors)

        listing = sp.check_output([exe, "--list-hacks"], env=clean, timeout=3).decode()
        assert listing.endswith("\n")
        rows = [line.split("\t") for line in listing.splitlines()]
        assert all(len(row) == 3 and all(row) for row in rows)
        ids = [row[0] for row in rows]
        assert ids == sorted(set(ids)) and all(re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", id) for id in ids)
        assert not set("vidwhacker webcollage xscreensaver-gfx mapscroller sonar carousel distort glslideshow "
                       "jigsaw photopile ripples rotzoomer slidescreen slip spotlight twang zoom".split()) & set(ids)
        assert all(not unicodedata.category(ch).startswith("C") for row in rows for field in row for ch in field)
        id_set = set(ids)
        json_all_raw = sp.check_output([exe, "--list-hacks-json"], env=clean, timeout=3).decode()
        assert json_all_raw.endswith("\n")
        json_all = json.loads(json_all_raw)
        assert len(json_all) == len(rows) == 242, len(json_all)
        for row, entry in zip(rows, json_all):
            assert list(entry.keys()) == ["id", "label", "description", "category"], entry
            assert [entry["id"], entry["label"], entry["description"]] == row
            assert entry["category"] in {"2d", "gl"}
        json_2d = json.loads(sp.check_output([exe, "--list-hacks-json", "--category", "2d"], env=clean, timeout=3).decode())
        json_gl = json.loads(sp.check_output([exe, "--list-hacks-json", "--category", "gl"], env=clean, timeout=3).decode())
        ids_2d = [e["id"] for e in json_2d]
        ids_gl = [e["id"] for e in json_gl]
        assert len(ids_2d) == 113 and len(ids_gl) == 129 and len(ids_2d) + len(ids_gl) == len(ids), (len(ids_2d), len(ids_gl))
        assert all(e["category"] == "2d" for e in json_2d) and all(e["category"] == "gl" for e in json_gl)
        assert set(ids_2d).isdisjoint(ids_gl) and set(ids_2d) | set(ids_gl) == id_set
        assert "xmatrix" in ids_2d and "glmatrix" in ids_gl
        assert json.loads(sp.check_output([exe, "--list-hacks-json", "--category", "all"], env=clean, timeout=3).decode()) == json_all

        for bad_args in (
            ["--list-hacks", "--fps", "8"],
            ["--list-hacks", "--category", "gl"],
            ["--list-hacks", "--list-hacks-json"],
            ["--list-hacks-json", "--category", "3d"],
            ["--list-hacks-json", "--exclude-hacks", "xmatrix"],
            ["--random-hack", "--hack", "xmatrix"],
            ["--category", "gl"],
            ["--exclude-hacks", "xmatrix"],
            ["--random-hack", "--exclude-hacks", ""],
            ["--random-hack", "--exclude-hacks", "xmatrix,"],
            ["--random-hack", "--exclude-hacks", "xmatrix,unknown"],
            ["--random-hack", "--category", "gl", "--exclude-hacks", ",".join(ids_gl)],
            ["--random-hack", "--category", "gl", "--exclude-hacks", ",".join(h for h in ids_gl if h != "glmatrix"), "--cycle-seconds", "10"],
            ["--cycle-seconds", "4"],
            ["--cycle-seconds", "86401"],
            ["--cycle-seconds", "10", "--live-control", "--status-fd", "3"],
            ["--preview-live", "--cycle-seconds", "10"],
            ["--cycle-bars", "4"],
            ["--beat-clock", "80", "--cycle-bars", "4"],
            ["--beat-clock", "--cycle-bars", "0"],
            ["--beat-clock", "--cycle-bars", "65"],
            ["--beat-clock", "--cycle-bars", "4", "--cycle-seconds", "10"],
            ["--beat-clock", "--cycle-bars", "4", "--live-control", "--status-fd", "3"],
            ["--preview-live", "--beat-clock", "--cycle-bars", "4"],
            ["--transition-ms"],
            ["--transition-ms", "-1"],
            ["--transition-ms", "2001"],
            ["--transition-ms", "10.5"],
            ["--list-hacks", "--transition-ms", "200"],
            ["--list-hacks-json", "--transition-ms", "200"],
            ["--preview-live", "--transition-ms", "200"],
            ["--export-still-png", str(root / "bad-transition.png"), "--transition-ms", "200"],
            ["--render-frames", "64x64", "--frames", "1", "--transition-ms", "200"],
        ):
            assert sp.run([exe, *bad_args], env=clean, capture_output=True).returncode != 0, bad_args
        cleanup("catalog")
        print(f"catalog: {len(ids)} sorted records ({len(ids_2d)} 2d + {len(ids_gl)} gl JSON); excluded utilities; conflicting flags rejected")

        spec = importlib.util.spec_from_file_location("paperx_catalog", Path(__file__).resolve().parents[1] / "tools/catalog.py")
        builder = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(builder)
        catalog_fixture = root / "catalog-fixture"
        xml = catalog_fixture / "share/xscreensaver/config"
        elf = catalog_fixture / "libexec/xscreensaver"
        xml.mkdir(parents=True)
        elf.mkdir(parents=True)
        for name in ("native", "elf_link", "xml_link"):
            path = xml / f"{name}.xml"
            path.write_text(f'<screensaver name="{name}" _label="test"><_description>test</_description></screensaver>')
            (elf / name).write_bytes(b"\x7fELF")
            (elf / name).chmod(0o700)
        (elf / "elf_link").unlink()
        (elf / "elf_link").symlink_to("native")
        (xml / "xml_link.xml").rename(xml / "hidden")
        (xml / "xml_link.xml").symlink_to("hidden")
        assert [row[0] for row in builder.catalog(catalog_fixture)] == ["native"]
        for name, gl_attr in (("gl_yes", ' gl="yes"'), ("gl_no", ' gl="no"'), ("gl_bad", ' gl="maybe"')):
            (xml / f"{name}.xml").write_text(f'<screensaver name="{name}" _label="test"{gl_attr}><_description>test</_description></screensaver>')
            (elf / name).write_bytes(b"\x7fELF")
            (elf / name).chmod(0o700)
        assert [(row[0], row[3]) for row in builder.catalog(catalog_fixture)] == [
            ("gl_no", False), ("gl_yes", True), ("native", False)
        ]
        print("catalog generator: rejected symlinks & invalid gl attribute; classified 2d vs gl")

        # Verify --random-hack with --category gl and --exclude-hacks selects the sole remaining GL hack.
        only_glmatrix = ",".join(h for h in ids_gl if h != "glmatrix")
        gl_png = root / "only-glmatrix.png"
        gl_res = sp.run([exe, "--export-still-png", str(gl_png), "--random-hack", "--category", "gl",
                         "--exclude-hacks", only_glmatrix, "--frames", "5"], env=clean, capture_output=True, timeout=14)
        assert gl_res.returncode == 0, gl_res.stderr.decode()
        with Image.open(gl_png) as im:
            assert im.size == (640, 360) and im.convert("RGB").getbbox()
        cleanup("category gl exclude")
        print("category + exclude-hacks: --random-hack --category gl --exclude-hacks <128 GL hacks> rendered glmatrix cleanly")

        with process(exe, "--preview-live", "--hack", "xmatrix", env=clean, stdout=sp.DEVNULL) as p:
            def session():
                seen_pids.update(descendants(p))
                return next((d for d in (root / "private").iterdir()
                             if (d / "client.auth").is_file() and (d / "client.auth").stat().st_size > 44), None)

            d = eventually(session)
            record = (d / "client.auth").read_bytes()
            address_len = int.from_bytes(record[2:4], "big")
            offset = 4 + address_len
            n = int.from_bytes(record[offset:offset + 2], "big")
            display = ":" + record[offset + 2:offset + 2 + n].decode()
            assert d.stat().st_mode & 0o777 == 0o700
            for path in (d / "client.auth", d / "server.auth"):
                assert path.stat().st_mode & 0o777 == 0o600
            query = [tools["xdpyinfo"], "-display", display]
            good = sp.run(query, env={**clean, "XAUTHORITY": str(d / "client.auth")}, capture_output=True, timeout=3)
            bad = sp.run(query, env={**clean, "XAUTHORITY": str(root / "absent")}, capture_output=True, timeout=3)
            assert good.returncode == 0 and b"dimensions:" in good.stdout
            assert bad.returncode != 0 and b"unable to open display" in bad.stderr
            seen_pids.update(descendants(p))
            p.terminate()
            assert p.wait(5) == 0
        cleanup("authentication")
        print("Xvfb auth: correct cookie accepted, no cookie rejected, modes 0700/0600")

        for hack in ("bsod", "xmatrix", "phosphor", "starfish", "glmatrix", "flurry", "sproingies"):
            file = root / f"{hack}.png"
            cmd = [exe, "--export-still-png", str(file), "--hack", hack]
            result = sp.run(cmd, env=clean, capture_output=True, timeout=14)
            assert result.returncode == 0, (hack, result.stderr.decode())
            assert b"using GetImage" not in result.stderr, result.stderr.decode()
            with Image.open(file) as im:
                assert im.size == (640, 360)
                assert im.convert("RGB").getbbox() and any(lo < hi for lo, hi in im.convert("RGB").getextrema()), hack
            cleanup(hack)
            print(f"PNG: {hack} 640x360, nonblank, MIT-SHM FD path")

        preview = [exe, "--preview-live", "--hack", "glmatrix"]
        data = sp.check_output([*preview, "--frames", "6"], env=clean, timeout=12)
        header, data = data.split(b"\n", 1)
        frame = 384 * 216 * 4
        assert header == b"paperx-live/1 384 216 rgba8" and len(data) == 6 * frame
        assert data[3::4] == b"\xff" * (6 * frame // 4)
        unique = len({sha256(data[i:i + frame]).digest() for i in range(0, len(data), frame)})
        assert unique == 6, unique
        print(f"preview: {header.decode()}; {len(data)} bytes, {unique}/6 distinct opaque frames")

        for mode in ("closed pipe", "SIGPIPE", "SIGINT", "SIGTERM"):
            with process(*preview, env=clean, stdout=sp.PIPE) as p:
                assert read_exact(p.stdout, len(header) + 1) == header + b"\n"
                read_exact(p.stdout, frame)  # Stop after renderer is genuinely running.
                seen_pids.update(descendants(p))
                if mode == "closed pipe":
                    p.stdout.close()
                else:
                    p.send_signal(getattr(signal, mode))
                assert p.wait(5) == 0, mode
            cleanup(mode)
            print(f"preview teardown: {mode}, exit 0, no live children or private directories")

        for hack, sig in (("xmatrix", signal.SIGKILL), ("phosphor", signal.SIGTERM), ("phosphor", signal.SIGKILL)):
            with process(exe, "--preview-live", "--hack", hack, env=clean, stdout=sp.PIPE) as p:
                assert read_exact(p.stdout, len(header) + 1) == header + b"\n"
                tracked = {}
                # Keep the pipe flowing through phosphor's text-helper startup.
                for _ in range(30 if hack == "phosphor" else 1):
                    read_exact(p.stdout, frame)
                    tracked.update(descendants(p))
                assert {"Xvfb", hack} <= {entry.name for entry in tracked.values()}
                seen_pids.update(tracked)
                p.send_signal(sig)
                assert p.wait(3) == (-sig if sig == signal.SIGKILL else 0)
                if sig == signal.SIGKILL:
                    def adopted_reaped():
                        while True:
                            try:
                                adopted, _ = os.waitpid(-1, os.WNOHANG)
                            except ChildProcessError:
                                return all(task(pid) is None for pid in tracked)
                            if adopted == 0:
                                return False
                            seen_pids.add(adopted)

                    eventually(adopted_reaped, timeout=3)
                    leftovers = list((root / "private").iterdir())
                    assert len(leftovers) == 1 and (leftovers[0] / "server.auth").is_file()
                    shutil.rmtree(leftovers[0])  # Simulate service-manager RuntimeDirectory cleanup.
            cleanup(f"{hack} {sig.name}")
            print(f"preview teardown: {hack} {sig.name}, no surviving tracked descendants or zombies"
                  + (" after fixture adoption/reaping and private-directory removal" if sig == signal.SIGKILL else ""))

        def export_cleanup(label):
            cleanup(label)
            # No compositor or other fixture children are running yet. Check
            # even helpers we didn't see before they were orphaned.
            try:
                adopted = os.waitid(os.P_ALL, 0, os.WNOHANG | os.WEXITED | os.WNOWAIT)
            except ChildProcessError:
                return
            raise AssertionError((label, "unreaped or live adopted child", adopted))

        export = [exe, "--render-frames", "640x360", "--hack", "xmatrix"]
        frame_bytes = 640 * 360 * 4
        for label, flags, prefix, min_span in (
            ("10 raw frames", ["--raw-rgba", "--fps", "30", "--frames", "10"], b"", .24),
            ("1 second at 10 fps", ["--duration", "1", "--fps", "10"], b"paperx-live/1 640 360 rgba8\n", .80),
        ):
            with process(*export, *flags, env=clean, stdout=sp.PIPE, stderr=sp.PIPE) as p:
                if prefix:
                    assert read_exact(p.stdout, len(prefix)) == prefix
                received = []
                for i in range(10):
                    rgba = read_exact(p.stdout, frame_bytes)
                    received.append(time.monotonic())
                    if i == 0:
                        tracked = descendants(p)
                        seen_pids.update(tracked)
                        assert {entry.name for entry in tracked.values()} >= {"Xvfb", "xmatrix"}
                        xvfb = next(pid for pid, entry in tracked.items() if entry.name == "Xvfb")
                        shared = frame_inodes(p.pid)
                        assert len(shared) == 1 and shared == frame_inodes(xvfb), "export did not use FD-backed MIT-SHM"
                    assert rgba[3::4] == b"\xff" * (frame_bytes // 4), (label, i)
                    assert Image.frombytes("RGBA", (640, 360), bytes(rgba)).convert("RGB").getbbox(), (label, i)
                extra, stderr = p.communicate(timeout=5)
                assert not extra and p.returncode == 0 and b"using GetImage" not in stderr, (label, len(extra), stderr)
                span = received[-1] - received[0]
                assert min_span <= span <= 3, (label, span)
            export_cleanup(label)
            print(f"render frames: {label}, {10 * frame_bytes} opaque nonblank bytes over {span:.2f}s, exit 0, no leaks")

        for mode, hack in (("closed pipe", "xmatrix"), ("SIGPIPE", "xmatrix"), ("SIGTERM", "phosphor")):
            with contextlib.ExitStack() as resources, process(
                exe, "--render-frames", "640x360", "--hack", hack, "--raw-rgba", "--fps", "30",
                "--frames", "100000", env=clean, stdout=sp.PIPE,
            ) as p:
                read_exact(p.stdout, frame_bytes)
                tracked = descendants(p)
                assert {entry.name for entry in tracked.values()} >= {"Xvfb", hack}
                seen_pids.update(tracked)
                if hack == "phosphor":
                    # The default date helper can exit between frame samples.
                    # A real helper on its next launch reads this test-owned
                    # FIFO instead. Keep the writer open without sending data
                    # so the helper is still alive when we terminate paperx.
                    fifo = root / "phosphor-text"
                    os.mkfifo(fifo, mode=0o600)
                    (next((root / "private").iterdir()) / "home" / ".xscreensaver").write_text(
                        f"textMode: file\ntextFile: {fifo}\n"
                    )
                    deadline = time.monotonic() + 30
                    while True:
                        assert time.monotonic() < deadline, "phosphor text helper did not open the FIFO"
                        read_exact(p.stdout, frame_bytes)
                        try:
                            writer = os.open(fifo, os.O_WRONLY | os.O_NONBLOCK)
                        except OSError as err:
                            if err.errno == errno.ENXIO:  # No reader yet.
                                continue
                            raise
                        resources.callback(os.close, writer)
                        break
                    live = descendants(p)
                    seen_pids.update(live)

                    def from_phosphor(entry):
                        # Upstream launches the helper through a shell.
                        while entry.parent in live:
                            entry = live[entry.parent]
                            if entry.name == "phosphor" and entry.parent == p.pid:
                                return True
                        return False

                    assert any(any(Path(arg).name == "xscreensaver-text" for arg in entry.args)
                               and from_phosphor(entry) for entry in live.values()), "did not observe live phosphor text helper"
                # Leave unread bytes in the pipe to exercise a blocked writer.
                assert select.select([p.stdout], [], [], 3)[0], "next frame didn't begin"
                if mode == "closed pipe":
                    p.stdout.close()
                else:
                    p.send_signal(getattr(signal, mode))
                assert p.wait(5) == 0, mode
            export_cleanup(f"export {mode}")
            print(f"render frames teardown: {hack} {mode}, exit 0, no live children, zombies or private directories")

        read, write = os.pipe()
        os.close(read)
        try:
            early = sp.run([*export, "--raw-rgba", "--frames", "1"], env=clean, stdout=write, timeout=3)
            assert early.returncode == 0
            assert os.get_blocking(write), "export changed the caller's stdout flags before startup"
        finally:
            os.close(write)
        export_cleanup("export reader closed before startup")
        print("render frames teardown: reader closed before startup, exit 0, no leaks")

        no_stdout = sp.run([sys.executable, "-c", "import os, sys; os.close(1); os.execv(sys.argv[1], sys.argv[1:])",
                            *export, "--raw-rgba", "--frames", "1"], env=clean, timeout=3)
        assert no_stdout.returncode == 0
        export_cleanup("export stdout fd closed before startup")
        print("render frames teardown: stdout fd closed before startup, exit 0, no leaks")

        for blocking in (True, False):
            for mode in ("success", "closed pipe", "SIGTERM"):
                read, write = os.pipe()
                with os.fdopen(read, "rb") as reader:
                    try:
                        os.set_blocking(write, blocking)
                        with process(*export, "--raw-rgba", "--frames", "1" if mode == "success" else "100000",
                                     env=clean, stdout=write) as p:
                            read_exact(reader, frame_bytes)
                            if mode != "success":
                                seen_pids.update(descendants(p))
                                assert select.select([reader], [], [], 3)[0], "next frame didn't begin"
                                if mode == "closed pipe":
                                    reader.close()
                                else:
                                    p.terminate()
                            assert p.wait(5) == 0, mode
                        # Popen duplicated our write end onto stdout. Keep our
                        # copy open to check the same open file description.
                        assert os.get_blocking(write) == blocking, (mode, blocking)
                    finally:
                        os.close(write)
                export_cleanup(f"export stdout flags: {mode}, blocking={blocking}")
        print("render frames: preserved blocking and nonblocking stdout on success, closed pipe and SIGTERM")

        config = root / "sway.conf"
        config.write_text("output HEADLESS-1 mode 640x360 pos 0 0\n"
                          "output HEADLESS-2 mode 360x640 pos 640 0\n"
                          "seat seat0 fallback true\n")
        sway_env = {**clean, "PATH": os.environ["PATH"], "XDG_RUNTIME_DIR": str(root / "runtime"),
                    "WLR_BACKENDS": "headless", "WLR_HEADLESS_OUTPUTS": "2", "WLR_RENDERER": "pixman",
                    "WLR_LIBINPUT_NO_DEVICES": "1", "XKB_DEFAULT_LAYOUT": "us"}
        with (root / "sway.log").open("w+") as log, process(tools["sway"], "--config", str(config), env=sway_env, stdout=log, stderr=log) as sway:
            def wayland_socket():
                if sway.poll() is not None:
                    log.seek(0)
                    raise AssertionError(f"Sway exited: {log.read()}")
                return next((p for p in (root / "runtime").glob("wayland-*") if p.is_socket()), None)

            name = eventually(wayland_socket).name
            ipc = eventually(lambda: next(iter((root / "runtime").glob("sway-ipc.*.sock")), None))
            sway_pid = int(ipc.name.split(".")[2])
            display_env = {**clean, "XDG_RUNTIME_DIR": sway_env["XDG_RUNTIME_DIR"], "WAYLAND_DISPLAY": name, "SWAYSOCK": str(ipc)}
            outputs = json.loads(sp.check_output([tools["swaymsg"], "-t", "get_outputs"], env=display_env, timeout=5))
            expected = {"HEADLESS-1": (640, 360), "HEADLESS-2": (360, 640)}
            assert {o["name"]: (o["rect"]["width"], o["rect"]["height"]) for o in outputs if o["active"]} == expected

            def screenshot(output):
                png = sp.check_output([tools["grim"], "-o", output, "-"], env=display_env, timeout=3)
                with Image.open(io.BytesIO(png)) as im:
                    rgb = im.convert("RGB")
                    assert rgb.size == expected[output]
                    return rgb.getbbox() is not None, sha256(rgb.tobytes()).digest()

            assert not any(screenshot(out)[0] for out in expected), "compositor baseline is not black"

            @contextlib.contextmanager
            def wallpaper(*flags, stdin=None, fill_status=False, trace=None):
                read, write = os.pipe()
                with contextlib.ExitStack() as stack:
                    stack.callback(os.close, read)
                    try:
                        if fill_status:
                            duplicate = os.dup(write)
                            stack.callback(os.close, duplicate)
                        stderr = None if trace is None else stack.enter_context(trace.open("wb"))
                        env = display_env if trace is None else {**display_env, "WAYLAND_DEBUG": "client"}
                        p = stack.enter_context(process(exe, *flags, "--status-fd", str(write), pass_fds=(write,),
                                                        env=env, stdin=stdin, stderr=stderr))
                    finally:
                        os.close(write)
                    if fill_status:
                        os.set_blocking(duplicate, False)
                        yield p, Status(read), duplicate
                        return
                    yield p, Status(read)

            reader, writer = socket.socketpair()
            fps_trace = root / "fps-client.trace"
            with reader, writer, wallpaper("--hack", "xmatrix", "--live-control", stdin=reader, trace=fps_trace) as (p, status):
                assert status.read() == "READY"
                old = descendants(p)
                seen_pids.update(old)
                xvfb = [pid for pid, entry in old.items() if entry.name == "Xvfb"]
                assert len(xvfb) == 2
                before = {out: eventually(lambda: (lambda shot: shot[1] if shot[0] else None)(screenshot(out))) for out in expected}
                shared = frame_inodes(p.pid)
                assert len(shared) == 2 and shared == set().union(*(frame_inodes(pid) for pid in xvfb))
                got = frame_inodes(sway_pid)
                assert shared <= got, (shared, got)
                print("Sway zero-conversion path: both Xvfb processes and Sway use the same two paperx memfd inodes")

                def swap(seq, hack, previous_children, previous_frames):
                    writer.sendall(f"HACK {seq} {hack}\n".encode())
                    samples = 0
                    while True:
                        for out in expected:
                            assert screenshot(out)[0], f"blank {out} during swap"
                            samples += 1
                        seen_pids.update(descendants(p))
                        reply = status.read(0)
                        if reply is not None:
                            assert reply == f"OK {seq}", reply
                            break
                        assert samples < 1000, "swap never acknowledged"
                    new_children = descendants(p)
                    seen_pids.update(new_children)
                    assert p.poll() is None and previous_children.keys().isdisjoint(new_children)
                    assert sum(entry.name == hack for entry in new_children.values()) == 2
                    for out in expected:
                        nonblank, digest = screenshot(out)
                        assert nonblank and digest != previous_frames[out]
                    return new_children, samples

                new, samples = swap(1, "flurry", old, before)

                writer.sendall(b"HACK 2 unknown\n")
                assert status.read() == "ERR 2 UnknownHack"
                assert descendants(p).keys() == new.keys() and all(screenshot(out)[0] for out in expected)
                print(f"Sway: READY on 640x360 and 360x640; OK 1, same PID, changed frames, {samples} nonblank swap samples; ERR 2 UnknownHack kept both sessions")

                writer.sendall(b"HACK 3 sproingies\n")
                def replacement():
                    snapshot = descendants(p)
                    seen_pids.update(snapshot)
                    return next((pid for pid, entry in snapshot.items() if pid not in new and entry.name == "Xvfb"), None)

                os.kill(eventually(replacement), signal.SIGTERM)
                failure = status.read()
                assert failure in {"ERR 3 XvfbExited", "ERR 3 XConnection", "ERR 3 XCapture"}, failure
                assert descendants(p).keys() == new.keys() and all(screenshot(out)[0] for out in expected)
                print(f"Sway recovery: {failure}; both active flurry sessions survived")
                after_reverse, samples = swap(7, "xmatrix", new, {out: screenshot(out)[1] for out in expected})
                print(f"Sway reverse swap: OK 7, GLX to 2D, same PID, {samples} nonblank samples")

                def xvfb_screens(snapshot):
                    return {entry.args[entry.args.index("-screen") + 2] for entry in snapshot.values() if entry.name == "Xvfb"}

                def measure_pacing(output, window=2.0):
                    # Count this client's buffer commits, not distinct XMatrix
                    # images. The hack can repaint slower than PaperX captures.
                    start = fps_trace.stat().st_size
                    digests = set()
                    end = time.monotonic() + window
                    while time.monotonic() < end:
                        nonblank, digest = screenshot(output)
                        assert nonblank, f"blank {output} during FPS pacing measurement"
                        digests.add(digest)
                    stop = fps_trace.stat().st_size
                    with fps_trace.open("rb") as stream:
                        stream.seek(start)
                        counts = buffer_commits(stream.read(stop - start))
                    assert len(digests) >= 2, f"{output} did not animate during FPS measurement"
                    assert len(counts) == len(expected), f"missing buffer commits: {counts}"
                    return counts, len(digests)

                writer.sendall(b"FPS 8 2\n")
                assert status.read() == "OK 8"
                assert p.poll() is None and descendants(p).keys() == after_reverse.keys()
                low_commits, low_images = measure_pacing("HEADLESS-1")
                assert all(2 <= n <= 6 for n in low_commits.values()), f"expected ~4 commits/output at FPS 2: {low_commits}"
                assert p.poll() is None and descendants(p).keys() == after_reverse.keys()
                for cmd, err in ((b"FPS 9 0\n", "ERR 9 OutOfRange"), (b"FPS 10 61\n", "ERR 10 OutOfRange"),
                                 (b"FPS 11 nope\n", "ERR 11 InvalidNumber")):
                    writer.sendall(cmd)
                    assert status.read() == err
                    assert descendants(p).keys() == after_reverse.keys() and all(screenshot(out)[0] for out in expected)
                writer.sendall(b"FPS 12 30\n")
                assert status.read() == "OK 12"
                assert p.poll() is None and descendants(p).keys() == after_reverse.keys()
                high_commits, high_images = measure_pacing("HEADLESS-1")
                assert high_commits.keys() == low_commits.keys(), (low_commits, high_commits)
                assert all(high_commits[s] >= max(10, low * 2) for s, low in low_commits.items()), (low_commits, high_commits)
                assert descendants(p).keys() == after_reverse.keys()
                print(f"Sway live FPS: OK 8/12, same PIDs, per-surface commits over 2s: "
                      f"{dict(low_commits)} @ 2 fps vs {dict(high_commits)} @ 30 fps; "
                      f"{low_images}/{high_images} distinct sampled images, invalid FPS rejected, no blank samples")

                assert xvfb_screens(after_reverse) == {"480x270x24", "270x480x24"}

                def swap_scale(seq, scale, previous_children, wanted_screens):
                    writer.sendall(f"SCALE {seq} {scale}\n".encode())
                    scale_samples = 0
                    while True:
                        for out in expected:
                            assert screenshot(out)[0], f"blank {out} during SCALE {scale}"
                            scale_samples += 1
                        seen_pids.update(descendants(p))
                        reply = status.read(0)
                        if reply is not None:
                            assert reply == f"OK {seq}", reply
                            break
                        assert scale_samples < 1000, f"SCALE {scale} never acknowledged"
                    new_children = descendants(p)
                    seen_pids.update(new_children)
                    assert p.poll() is None and previous_children.keys().isdisjoint(new_children)
                    assert xvfb_screens(new_children) == wanted_screens, (xvfb_screens(new_children), wanted_screens)
                    assert sum(entry.name == "xmatrix" for entry in new_children.values()) == 2
                    new_xvfb = [pid for pid, entry in new_children.items() if entry.name == "Xvfb"]
                    new_shared = frame_inodes(p.pid)
                    assert len(new_shared) == 2 and new_shared == set().union(*(frame_inodes(pid) for pid in new_xvfb))
                    assert new_shared <= frame_inodes(sway_pid)
                    assert all(screenshot(out)[0] for out in expected)
                    return new_children, scale_samples

                scaled_half, samples = swap_scale(13, "0.5", after_reverse, {"320x180x24", "180x320x24"})
                for cmd, err in ((b"SCALE 14 0.1\n", "ERR 14 OutOfRange"), (b"SCALE 15 1.5\n", "ERR 15 OutOfRange"),
                                 (b"SCALE 16 nan\n", "ERR 16 InvalidNumber")):
                    writer.sendall(cmd)
                    assert status.read() == err
                    assert descendants(p).keys() == scaled_half.keys() and all(screenshot(out)[0] for out in expected)

                writer.sendall(b"SCALE 17 1.0\n")
                def scale_replacement():
                    snapshot = descendants(p)
                    seen_pids.update(snapshot)
                    return next((pid for pid, entry in snapshot.items() if pid not in scaled_half and entry.name == "Xvfb"), None)

                os.kill(eventually(scale_replacement), signal.SIGTERM)
                scale_fail = status.read()
                assert scale_fail in {"ERR 17 XvfbExited", "ERR 17 XConnection", "ERR 17 XCapture"}, scale_fail
                assert descendants(p).keys() == scaled_half.keys()
                assert xvfb_screens(descendants(p)) == {"320x180x24", "180x320x24"}
                assert all(screenshot(out)[0] for out in expected)

                _, samples_full = swap_scale(18, "1.0", scaled_half, {"640x360x24", "360x640x24"})
                print(f"Sway live SCALE: OK 13 (0.5 -> 320x180/180x320, {samples} nonblank samples), "
                      f"recovery {scale_fail}, OK 18 (1.0 -> 640x360/360x640, {samples_full} nonblank samples), same PID")
                p.terminate()
                assert p.wait(5) == 0
            cleanup("Sway SIGTERM")
            print("Sway teardown: SIGTERM, exit 0, no surviving Xvfb/hack PIDs or private directories")

            def stall_setup(p, writer, seq):
                old = descendants(p)
                seen_pids.update(old)
                writer.sendall(f"HACK {seq} flurry\n".encode())
                deadline = time.monotonic() + 3
                while time.monotonic() < deadline:
                    candidates = descendants(p).keys() - old.keys()
                    if candidates:
                        pid = min(candidates)
                        break
                    time.sleep(.001)
                else:
                    raise AssertionError("candidate was not forked")
                seen_pids.add(pid)
                # Hold the event loop until the real server has published its
                # display, then suspend just that Xvfb before XCB can connect.
                p.send_signal(signal.SIGSTOP)
                try:
                    eventually(lambda: task(p.pid).state == "T", timeout=1)

                    def published():
                        entry = task(pid)
                        if not entry or entry.name != "Xvfb":
                            return None
                        path = Path(entry.args[entry.args.index("-auth") + 1])
                        assert not (path.parent / "client.auth").exists(), "missed Xvfb startup boundary"
                        # Inspect available bytes without consuming them.
                        # The only read-side pipe belongs to -displayfd; the
                        # status pipe is write-only and stdin is a socket.
                        proc = Path(f"/proc/{p.pid}")
                        for fd in (proc / "fd").iterdir():
                            with contextlib.suppress(FileNotFoundError):
                                if not os.readlink(fd).startswith("pipe:"):
                                    continue
                                flags = (proc / "fdinfo" / fd.name).read_text().splitlines()
                                access = int(next(line.split()[1] for line in flags if line.startswith("flags:")), 8)
                                if access & os.O_ACCMODE != os.O_RDONLY:
                                    continue
                                probe = os.open(fd, os.O_RDONLY | os.O_NONBLOCK)
                                try:
                                    available = array("i", [0])
                                    fcntl.ioctl(probe, termios.FIONREAD, available, True)
                                finally:
                                    os.close(probe)
                                if 2 <= available[0] <= 7:
                                    return path.parent / "client.auth"
                        return None

                    client_auth = eventually(published, timeout=3)
                    os.kill(pid, signal.SIGSTOP)
                    eventually(lambda: task(pid).state == "T", timeout=1)
                finally:
                    p.send_signal(signal.SIGCONT)
                eventually(client_auth.is_file, timeout=1)
                eventually(lambda: len(list(Path(f"/proc/{p.pid}/task").iterdir())) > 1, timeout=1)
                return old, pid

            for mode in ("timeout", "SIGTERM", "half-close"):
                reader, writer = socket.socketpair()
                with reader, writer, wallpaper("--hack", "xmatrix", "--output", "HEADLESS-1", "--live-control",
                                               stdin=reader) as (p, status):
                    assert status.read() == "READY"
                    old, stalled = stall_setup(p, writer, 20)
                    start = time.monotonic()
                    if mode == "SIGTERM":
                        p.terminate()
                        assert p.wait(2) == 0
                    else:
                        if mode == "half-close":
                            writer.shutdown(socket.SHUT_WR)
                        digests = set()
                        while time.monotonic() - start < 2.5:
                            reply = status.read(0)
                            if reply is not None:
                                break
                            nonblank, digest = screenshot("HEADLESS-1")
                            if not nonblank and mode == "half-close":
                                reply = status.read(0)
                                if reply is not None:
                                    break
                            assert nonblank
                            digests.add(digest)
                        else:
                            raise AssertionError("stalled XCB setup did not time out")
                        assert reply == "ERR 20 XSetupTimeout" and len(digests) >= 3, (reply, len(digests))
                        assert task(stalled) is None
                        if mode == "half-close":
                            assert p.wait(1) == 0
                        else:
                            assert descendants(p).keys() == old.keys()
                    elapsed = time.monotonic() - start
                    assert elapsed < (1.0 if mode == "SIGTERM" else 2.5), elapsed
                cleanup(f"stalled setup {mode}")
                print(f"Sway suspended Xvfb: {mode} finished in {elapsed:.2f}s"
                      + (f"; {reply}, {len(digests)} distinct active frames" if mode != "SIGTERM" else ""))

            for dead in ("xmatrix", "Xvfb"):
                with wallpaper("--hack", "xmatrix", "--output", "HEADLESS-1") as (p, status):
                    assert status.read() == "READY"
                    old = descendants(p)
                    seen_pids.update(old)
                    os.kill(next(pid for pid, entry in old.items() if entry.name == dead), signal.SIGTERM)
                    excluded = set(old)

                    def next_server():
                        snapshot = descendants(p)
                        seen_pids.update(snapshot)
                        return next((pid for pid, entry in snapshot.items() if pid not in excluded and entry.name == "Xvfb"), None)

                    held = None
                    for _ in range(2):
                        failing = eventually(next_server, timeout=4)
                        assert all(task(pid) is None for pid in excluded), "old producer not reaped promptly"
                        os.kill(failing, signal.SIGTERM)
                        excluded.add(failing)
                        eventually(lambda: task(failing) is None, timeout=1)
                        shot = screenshot("HEADLESS-1")
                        assert shot[0] and (held is None or shot[1] == held), "last frame not preserved"
                        held = shot[1]
                    eventually(next_server, timeout=4)
                    eventually(lambda: (shot := screenshot("HEADLESS-1"))[0] and shot[1] != held, timeout=4)
                    seen_pids.update(descendants(p))
                cleanup(f"active {dead} death")
                print(f"Sway active {dead} death: immediately reaped old PIDs, held last frame across 2 failed recoveries, resumed")

            reader, writer = socket.socketpair()
            with reader, writer, wallpaper("--hack", "xmatrix", "--output", "HEADLESS-1", "--live-control", stdin=reader) as (p, status):
                assert status.read() == "READY"
                seen_pids.update(descendants(p))
                writer.sendall(b"HACK 4 unknown\nHACK 5 unknown\n")
                writer.shutdown(socket.SHUT_WR)
                assert [status.read(), status.read()] == ["ERR 4 UnknownHack", "ERR 5 UnknownHack"]
                assert p.wait(3) == 0
            cleanup("half close")
            print("control: socket half-close drained both replies and exited 0")

            reader, writer = socket.socketpair()
            with reader, writer, wallpaper("--hack", "xmatrix", "--output", "HEADLESS-1", "--live-control",
                                           stdin=reader, fill_status=True) as (p, status, fill):
                assert status.read() == "READY"
                seen_pids.update(descendants(p))
                with contextlib.suppress(BlockingIOError):
                    while True:
                        os.write(fill, b"x" * 4096)
                writer.sendall(b"HACK 6 unknown\n")
                start = time.monotonic()
                writer.shutdown(socket.SHUT_WR)
                assert p.wait(3) == 0
                elapsed = time.monotonic() - start
                assert 1.8 <= elapsed <= 2.8, elapsed
            cleanup("blocked half close")
            print(f"control: half-close with a full reply pipe exited 0 after {elapsed:.2f}s")

            with wallpaper("--output", "ABSENT-OUTPUT") as (p, status):
                assert status.read() == "WAITING_FOR_OUTPUT" and not descendants(p)
                def switches():
                    fields = Path(f"/proc/{p.pid}/status").read_text().splitlines()
                    return int(next(line.split()[1] for line in fields if line.startswith("voluntary_ctxt_switches:")))
                idle = switches()
                time.sleep(.25)
                assert switches() - idle <= 2, "no-output event loop is polling periodically"
                p.terminate()
                assert p.wait(5) == 0
            cleanup("missing output")
            print("Sway output filter: WAITING_FOR_OUTPUT, no Xvfb started")

            with wallpaper("--hack", "xmatrix", "--screensaver", "--dismiss-on-input") as (p, status):
                assert status.read() == "READY"
                seen_pids.update(descendants(p))
                sp.run([tools["wtype"], "-s", "250", "-k", "Escape", "-s", "100"],
                       env=display_env, check=True, timeout=4)
                assert p.wait(5) == 0
            cleanup("screensaver")
            print("screensaver: virtual Escape dismissed overlay, exit 0, no live children or private directories")

            # Exercise random startup and replacement without relying on every
            # upstream hack to stay lit during its own fades or scene changes.
            cycle_allowed = {"xmatrix", "glmatrix", "flurry"}
            cycle_excluded = ",".join(sorted(id_set - cycle_allowed))
            with wallpaper("--random-hack", "--exclude-hacks", cycle_excluded,
                           "--cycle-seconds", "5", "--output", "HEADLESS-1") as (p, status):
                assert status.read() == "READY"
                first_children = descendants(p)
                seen_pids.update(first_children)
                first_hacks = [entry.name for entry in first_children.values()
                               if entry.parent == p.pid and entry.name != "Xvfb"]
                assert len(first_hacks) == 1 and first_hacks[0] in cycle_allowed, first_hacks
                assert screenshot("HEADLESS-1")[0], f"blank initial --random-hack {first_hacks[0]}"
                cycle_samples = 0
                cycle_deadline = time.monotonic() + 18
                second_hacks = None
                while time.monotonic() < cycle_deadline:
                    assert screenshot("HEADLESS-1")[0], "blank frame during --cycle-seconds auto-swap"
                    cycle_samples += 1
                    snap = descendants(p)
                    seen_pids.update(snap)
                    if first_children.keys().isdisjoint(snap):
                        hacks = [entry.name for entry in snap.values()
                                 if entry.parent == p.pid and entry.name != "Xvfb"]
                        if len(hacks) == 1 and hacks[0] in cycle_allowed and hacks[0] != first_hacks[0]:
                            second_hacks = hacks
                            break
                    time.sleep(.05)
                assert second_hacks is not None, "auto-cycle did not swap to a distinct random hack"
                assert p.poll() is None, f"PaperX exited after {first_hacks[0]} -> {second_hacks[0]}"
                assert screenshot("HEADLESS-1")[0], f"blank after {first_hacks[0]} -> {second_hacks[0]}"
                p.terminate()
                assert p.wait(5) == 0
            cleanup("random-hack cycle")
            print(f"Sway --random-hack --cycle-seconds 5: {first_hacks[0]} -> {second_hacks[0]}, "
                  f"same PID, {cycle_samples} nonblank samples")

            with wallpaper("--hack", "xmatrix", "--cycle-seconds", "5", "--output", "HEADLESS-1") as (p, status):
                def initial_xvfb():
                    snap = descendants(p)
                    seen_pids.update(snap)
                    return next((pid for pid, entry in snap.items() if entry.name == "Xvfb"), None)

                first_xvfb = eventually(initial_xvfb, timeout=5)
                os.kill(first_xvfb, signal.SIGTERM)
                assert status.read(0) is None, "initial hack reached READY before simulated warmup failure"
                assert status.read(timeout=15) == "READY"
                fallback_children = descendants(p)
                seen_pids.update(fallback_children)
                fallback_hacks = [entry.name for entry in fallback_children.values()
                                  if entry.parent == p.pid and entry.name != "Xvfb"]
                assert len(fallback_hacks) == 1 and fallback_hacks[0] in id_set, fallback_hacks
                assert fallback_hacks[0] != "xmatrix", "initial cycle failure did not fall back to a distinct hack"
                assert p.poll() is None and screenshot("HEADLESS-1")[0]
                p.terminate()
                assert p.wait(5) == 0
            cleanup("initial cycle fallback")
            print(f"Sway initial cycle fallback: killed warming xmatrix Xvfb before READY -> fell back to {fallback_hacks[0]}, reached READY")

            with wallpaper("--hack", "xmatrix", "--cycle-seconds", "5", "--output", "HEADLESS-1") as (p, status):
                assert status.read() == "READY"
                active_children = descendants(p)
                seen_pids.update(active_children)
                assert sum(entry.name == "xmatrix" for entry in active_children.values()) == 1
                assert screenshot("HEADLESS-1")[0]

                def cycle_candidate(excluded):
                    snap = descendants(p)
                    seen_pids.update(snap)
                    return next((pid for pid, entry in snap.items()
                                 if pid not in excluded and entry.name == "Xvfb"), None)

                candidate1 = eventually(lambda: cycle_candidate(active_children), timeout=9)
                kill_at = time.monotonic()
                os.kill(candidate1, signal.SIGTERM)
                eventually(lambda: task(candidate1) is None, timeout=2)
                assert descendants(p).keys() == active_children.keys()

                # (a) Active wallpaper and PIDs survive uninterrupted while (b) waiting for retry candidate.
                excluded = set(active_children) | {candidate1}
                active_digests = set()
                candidate2 = None
                retry_deadline = time.monotonic() + 6
                while time.monotonic() < retry_deadline:
                    nonblank, digest = screenshot("HEADLESS-1")
                    assert nonblank, "blank frame after auto-cycle candidate failure"
                    active_digests.add(digest)
                    snap = descendants(p)
                    seen_pids.update(snap)
                    assert p.poll() is None and active_children.keys() <= snap.keys(), "active session disrupted during cycle recovery"
                    candidate2 = next((pid for pid, entry in snap.items()
                                       if pid not in excluded and entry.name == "Xvfb"), None)
                    if candidate2 is not None:
                        break
                    time.sleep(.02)
                retry_delay = time.monotonic() - kill_at
                assert candidate2 is not None, "no retry candidate started after auto-cycle failure"
                assert retry_delay >= 1.5, f"auto-cycle retried too soon ({retry_delay:.2f}s)"
                assert len(active_digests) >= 2, f"active wallpaper stopped animating during retry delay ({len(active_digests)} digests)"

                # (c) SIGTERM while the retry candidate is warming leaves zero leaked children or dirs.
                seen_pids.update(descendants(p))
                p.terminate()
                assert p.wait(5) == 0
            cleanup("auto-cycle candidate failure and SIGTERM during warmup")
            print(f"Sway auto-cycle recovery: killed candidate Xvfb, active xmatrix survived ({len(active_digests)} live frames), "
                  f"retry candidate started after {retry_delay:.2f}s, SIGTERM during warmup exited 0 cleanly")

            for attempt in range(1, cycle_repeats + 1):
                # Repeat the pre-boundary checkpoint on fresh sessions. Keep
                # the original two-bar smoke test on the final session.
                verify_bar_cycle(wallpaper, screenshot, seen_pids, ids_2d, attempt,
                                 follow_bars=attempt == cycle_repeats)
                cleanup("PAPERBEAT/1 bar-synced auto-cycle")
            print(f"cycle result: {cycle_repeats}/{cycle_repeats} pre-boundary checks and two-bar smoke test passed", flush=True)

            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe_sock:
                probe_sock.bind(("127.0.0.1", 0))
                beat_port = probe_sock.getsockname()[1]
            beat_exclude = ",".join(h for h in ids_2d if h not in {"xmatrix", "phosphor"})

            def set_clock_output(enabled):
                action = "enable" if enabled else "disable"
                reply = json.loads(sp.check_output([tools["swaymsg"], "output", "HEADLESS-1", action],
                                                   env=display_env, timeout=3))
                assert reply and all(item["success"] for item in reply), reply

            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as beat_tx, \
                 wallpaper("--hack", "bsod", "--category", "2d", "--exclude-hacks", beat_exclude,
                           "--beat-clock", str(beat_port), "--cycle-bars", "2", "--output", "HEADLESS-1") as (p, status):
                def reconnect_tick(beat):
                    beat_tx.sendto(f"PAPERBEAT/1 20 {beat} 4 1 0".encode(), ("127.0.0.1", beat_port))

                def slow_tick(beat):
                    # Let the app handle one position at a time. At 20 BPM
                    # extrapolation won't produce the next bar within these checks.
                    reconnect_tick(beat)
                    time.sleep(.08)

                def direct_children(snap):
                    # Compare direct paperx children so short-lived BSOD helper
                    # grandchildren (e.g. xscreensaver-getimage) do not flake.
                    return {pid: entry for pid, entry in snap.items() if entry.parent == p.pid}

                def ready_bsod():
                    assert status.read() == "READY"
                    snap = descendants(p)
                    seen_pids.update(snap)
                    direct = direct_children(snap)
                    assert [entry.name for entry in direct.values() if entry.name != "Xvfb"] == ["bsod"]
                    assert screenshot("HEADLESS-1")[0]
                    return direct

                def freeze_candidate(active):
                    def freeze():
                        snap = descendants(p)
                        seen_pids.update(snap)
                        direct = direct_children(snap)
                        assert active.keys() <= direct.keys(), "replacement promoted before its warmup could be interrupted"
                        for pid, entry in direct.items():
                            if pid not in active and entry.name == "Xvfb":
                                os.kill(pid, signal.SIGSTOP)
                                return pid

                    candidate = eventually(freeze, timeout=3)
                    eventually(lambda: (entry := task(candidate)) and entry.state == "T", timeout=1)
                    assert active.keys() <= direct_children(descendants(p)).keys()
                    return candidate

                def trigger_candidate(active, first):
                    slow_tick(first)
                    slow_tick(first + 4)
                    assert direct_children(descendants(p)).keys() == active.keys(), "cycle fired before two fresh bars"
                    # Do not sleep after the trigger; catch Xvfb before it can promote.
                    reconnect_tick(first + 8)
                    return freeze_candidate(active)

                active = ready_bsod()
                removed_candidate = trigger_candidate(active, 0)
                try:
                    set_clock_output(False)
                    assert status.read() == "WAITING_FOR_OUTPUT"
                    eventually(lambda: not descendants(p), timeout=3)
                    assert task(removed_candidate) is None
                    for beat in (40, 44, 48):
                        slow_tick(beat)
                        assert not descendants(p), "transport while disconnected started a renderer"
                    assert status.read(0) is None
                finally:
                    set_clock_output(True)
                active = ready_bsod()
                shutdown_candidate = trigger_candidate(active, 48)

                # A separate sender continues even as paperx is shutting down.
                flood_script = """
import socket, sys, time
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as tx:
    dest = ('127.0.0.1', int(sys.argv[1]))
    while True:
        for _ in range(4096):
            tx.sendto(b'PAPERBEAT/1 20 56 4 0 0 flood', dest)
        print(time.monotonic_ns(), flush=True)
"""
                with process(sys.executable, "-c", flood_script, str(beat_port), stdout=sp.PIPE) as flood:
                    progress = Status(flood.stdout.fileno())
                    assert progress.read(timeout=2) is not None, "UDP flood didn't start"
                    assert (entry := task(shutdown_candidate)) and entry.state == "T"
                    assert active.keys() <= direct_children(descendants(p)).keys()
                    shutdown = time.monotonic_ns()
                    p.terminate()
                    assert p.wait(3) == 0
                    exited = time.monotonic_ns()
                    while True:
                        marker = progress.read(timeout=2)
                        assert marker is not None, "UDP sender stopped making progress during shutdown"
                        if int(marker) > exited:
                            break
            cleanup("PAPERBEAT/1 output reconnect and flooded warmup shutdown")
            print("Sway PAPERBEAT/1 output disable/re-enable: interrupted candidate reaped, same PID restored bsod, "
                  f"two fresh bars started next candidate; SIGTERM during warmup and continuous UDP exited 0 in "
                  f"{(exited - shutdown) / 1e9:.3f}s with no leaks")

            def capture_rgb(output):
                png = sp.check_output([tools["grim"], "-o", output, "-"], env=display_env, timeout=3)
                with Image.open(io.BytesIO(png)) as im:
                    rgb = im.convert("RGB")
                    assert rgb.size == expected[output]
                    return rgb.getbbox() is not None, rgb.tobytes()

            reader, writer = socket.socketpair()
            with reader, writer, wallpaper("--hack", "bsod", "--render-scale", "1.0", "--transition-ms", "400",
                                           "--output", "HEADLESS-1", "--live-control", stdin=reader) as (p, status):
                assert status.read() == "READY"
                seen_pids.update(descendants(p))
                nonblank1, pre1_rgb = capture_rgb("HEADLESS-1")
                assert nonblank1
                time.sleep(.05)
                nonblank2, pre2_rgb = capture_rgb("HEADLESS-1")
                assert nonblank2

                writer.sendall(b"HACK 1 xmatrix\n")
                last_pre_ok = pre2_rgb
                warmup_samples = 0
                while True:
                    reply = status.read(0)
                    if reply is not None:
                        assert reply == "OK 1", reply
                        break
                    ok_shot, rgb = capture_rgb("HEADLESS-1")
                    assert ok_shot, "blank HEADLESS-1 while warming replacement hack for crossfade"
                    last_pre_ok = rgb
                    warmup_samples += 1
                    seen_pids.update(descendants(p))
                    assert warmup_samples < 1000, "crossfade swap never acknowledged"

                t_ok = time.monotonic()
                timeline = []
                while time.monotonic() - t_ok < 0.70:
                    ok_shot, rgb = capture_rgb("HEADLESS-1")
                    elapsed_s = time.monotonic() - t_ok
                    assert ok_shot, f"blank HEADLESS-1 during --transition-ms 400 crossfade at {elapsed_s:.3f}s"
                    timeline.append((elapsed_s, rgb))

                mid_frames = [rgb for t_s, rgb in timeline if 0.04 <= t_s <= 0.34]
                post_frames = [rgb for t_s, rgb in timeline if t_s >= 0.50]
                assert mid_frames and len(post_frames) >= 2, (len(mid_frames), len(post_frames))

                # Bytes steady and bright in bsod (R or B channels never collide with green xmatrix)
                # that settle to 0 once the 400ms crossfade finishes must show attenuated intermediate
                # values 0 < mid < orig during the blend window, then return to 0 after snapshot release.
                post_a, post_b = post_frames[-2], post_frames[-1]
                probes = [idx for idx in range(len(pre1_rgb))
                          if pre1_rgb[idx] == last_pre_ok[idx] >= 64 and post_a[idx] == 0 and post_b[idx] == 0]
                assert len(probes) >= 20, f"expected steady nonblack bsod probe channels, got {len(probes)}"
                if len(probes) > 4096:
                    probes = probes[::len(probes) // 4096]
                blended_frames = sum(
                    sum(0 < mid[idx] < last_pre_ok[idx] for idx in probes) >= len(probes) * 0.7
                    for mid in mid_frames
                )
                assert blended_frames >= 1, "did not observe intermediate alpha-blended pixel intensities during 400ms crossfade"

                cur_children = descendants(p)
                seen_pids.update(cur_children)
                cur_xvfb = [pid for pid, entry in cur_children.items() if entry.name == "Xvfb"]
                assert len(cur_xvfb) == 1
                cur_shared = frame_inodes(p.pid)
                assert len(cur_shared) == 1 and cur_shared == frame_inodes(cur_xvfb[0]) and cur_shared <= frame_inodes(sway_pid)

                for cmd, err in ((b"TRANSITION 2 -1\n", "ERR 2 InvalidNumber"),
                                 (b"TRANSITION 3 2001\n", "ERR 3 OutOfRange"),
                                 (b"TRANSITION 4\n", "ERR 4 MissingTransition"),
                                 (b"TRANSITION 5 100 extra\n", "ERR 5 ExtraArguments")):
                    writer.sendall(cmd)
                    assert status.read() == err
                    assert screenshot("HEADLESS-1")[0]

                # Live TRANSITION update, rapid back-to-back swap before first fade expires,
                # live TRANSITION 0 cancelling an in-flight fade, and mid-fade SCALE cancel.
                writer.sendall(b"TRANSITION 6 1800\n")
                assert status.read() == "OK 6"
                writer.sendall(b"HACK 7 bsod\n")
                while (reply := status.read(0)) is None:
                    assert screenshot("HEADLESS-1")[0], "blank during bsod warmup"
                    seen_pids.update(descendants(p))
                assert reply == "OK 7", reply
                t_ok7 = time.monotonic()
                assert screenshot("HEADLESS-1")[0], "blank mid-fade before rapid rebase swap"

                # Trigger back-to-back swap and verify it promotes while HACK 7's 1800ms fade is still in-flight.
                writer.sendall(b"HACK 8 xmatrix\n")
                while (reply := status.read(0)) is None:
                    assert screenshot("HEADLESS-1")[0], "blank during rapid back-to-back rebase warmup"
                    seen_pids.update(descendants(p))
                assert reply == "OK 8", reply
                t_ok8 = time.monotonic()
                assert t_ok8 - t_ok7 < 1.6, f"rapid rebase swap did not complete inside 1800ms fade ({t_ok8 - t_ok7:.3f}s)"
                assert screenshot("HEADLESS-1")[0], "blank immediately after rapid rebase promotion"

                # Cancel HACK 8's actively in-flight 1800ms fade directly via TRANSITION 0 (before any SCALE).
                writer.sendall(b"TRANSITION 9 0\n")
                assert status.read() == "OK 9"
                assert time.monotonic() - t_ok8 < 1.5, "TRANSITION 0 did not run while fade was still in-flight"
                assert screenshot("HEADLESS-1")[0], "blank after in-flight TRANSITION 0 cancellation"

                # Re-enable fade, retune nonzero duration mid-fade, then trigger SCALE 0.5 while fade is in-flight.
                writer.sendall(b"TRANSITION 10 1800\n")
                assert status.read() == "OK 10"
                writer.sendall(b"HACK 11 flurry\n")
                while (reply := status.read(0)) is None:
                    assert screenshot("HEADLESS-1")[0], "blank during flurry warmup"
                    seen_pids.update(descendants(p))
                assert reply == "OK 11", reply
                t_ok11 = time.monotonic()
                writer.sendall(b"TRANSITION 12 1400\n")
                assert status.read() == "OK 12"
                assert screenshot("HEADLESS-1")[0], "blank after mid-fade nonzero TRANSITION retune"

                writer.sendall(b"SCALE 13 0.5\n")
                while (reply := status.read(0)) is None:
                    assert screenshot("HEADLESS-1")[0], "blank during mid-transition SCALE 0.5"
                    seen_pids.update(descendants(p))
                assert reply == "OK 13", reply
                assert time.monotonic() - t_ok11 < 1.6, "SCALE 0.5 did not promote while fade was in-flight"
                assert screenshot("HEADLESS-1")[0]
                scaled_children = descendants(p)
                seen_pids.update(scaled_children)
                assert {e.args[e.args.index("-screen") + 2] for e in scaled_children.values() if e.name == "Xvfb"} == {"320x180x24"}

                writer.sendall(b"TRANSITION 14 0\n")
                assert status.read() == "OK 14"
                writer.sendall(b"HACK 15 xmatrix\n")
                while (reply := status.read(0)) is None:
                    assert screenshot("HEADLESS-1")[0], "blank during TRANSITION 0 swap"
                    seen_pids.update(descendants(p))
                assert reply == "OK 15", reply
                assert screenshot("HEADLESS-1")[0]
                p.terminate()
                assert p.wait(5) == 0
            cleanup("Sway crossfade transitions")
            print(f"Sway --transition-ms 400 + TRANSITION: {blended_frames}/{len(mid_frames)} intermediate blended samples "
                  f"across {len(probes)} probe channels, zero blank frames, rapid rebase + mid-fade SCALE + TRANSITION 0 clean")

            scales = {"HEADLESS-1": 1.25, "HEADLESS-2": 1.5}
            for output, factor in scales.items():
                sp.run([tools["swaymsg"], "output", output, "scale", str(factor)], env=display_env,
                       check=True, capture_output=True, timeout=3)
            info = json.loads(sp.check_output([tools["swaymsg"], "-t", "get_outputs"], env=display_env, timeout=3))
            assert {o["name"]: o["scale"] for o in info if o["active"]} == scales
            wanted = {f"{int(o['rect']['width'] * scales[o['name']] * .75 + .5)}x"
                      f"{int(o['rect']['height'] * scales[o['name']] * .75 + .5)}x24"
                      for o in info if o["active"]}
            with wallpaper("--hack", "xmatrix") as (p, status):
                assert status.read() == "READY"

                def dimensions():
                    snapshot = descendants(p)
                    seen_pids.update(snapshot)
                    actual = {entry.args[entry.args.index("-screen") + 2] for entry in snapshot.values() if entry.name == "Xvfb"}
                    return actual if actual == wanted else None

                print(f"Sway fractional scale: 1.25/1.5 produced Xvfb screens {', '.join(sorted(eventually(dimensions)))}")
            cleanup("fractional scale")


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    parser = argparse.ArgumentParser()
    parser.add_argument("exe", type=Path)
    parser.add_argument("--cycle-repeats", type=int, default=1)
    args = parser.parse_args()
    if args.cycle_repeats < 1:
        parser.error("--cycle-repeats must be positive")
    run(str(args.exe.resolve(strict=True)), args.cycle_repeats)
