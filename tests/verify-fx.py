#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Exercise live and headless FX against the packaged executable."""
import argparse
import contextlib
import os
from pathlib import Path
import signal
import socket
import subprocess as sp
import tempfile
import time

from PIL import Image, ImageGrab

from sway_fixture import client, delta, sway
from verify import descendants, eventually, interrupted, process, read_exact, task


def signal_floor(reference):
    visible = delta(reference.convert("RGB"), Image.new("RGB", reference.size))
    return max(8, min(100, visible // 10))


def measure(c, reference, seconds, label, tick=lambda: None):
    start, distances = time.monotonic(), []
    while time.monotonic() - start < seconds:
        tick()
        distances.append(delta(reference, c.image()))
        time.sleep(.024)
    print(f"{label}: {len(distances)} samples, changed pixels {min(distances)}..{max(distances)}", flush=True)
    return distances


def source_image(pid):
    env = dict(pair.split(b"=", 1) for pair in Path(f"/proc/{pid}/environ").read_bytes().split(b"\0") if b"=" in pair)
    old = os.environ.get("XAUTHORITY")
    try:
        os.environ["XAUTHORITY"] = os.fsdecode(env[b"XAUTHORITY"])
        return ImageGrab.grab(xdisplay=os.fsdecode(env[b"DISPLAY"])).convert("RGB")
    finally:
        if old is None:
            del os.environ["XAUTHORITY"]
        else:
            os.environ["XAUTHORITY"] = old


def free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as reservation:
        reservation.bind(("127.0.0.1", 0))
        return reservation.getsockname()[1]


def live(exe, env, sway_pid, evidence):
    for label, flags in (("default-zero", ()), ("explicit-zero", ("--beat-pulse", "0.0", "--beat-glow", "0.0", "--vignette", "0.0"))):
        with client(exe, env, evidence / f"{label}.log", *flags) as c:
            pid = c.freeze()
            src = source_image(pid)
            inode = c.shared_buffer(sway_pid)
            assert not any(measure(c, src, .25, label)), "compositor bytes differ from X11"
            print(f"{label}: Xvfb and Sway share memfd {inode}", flush=True)

    with client(exe, env, evidence / "test-beat.log", "--screensaver", "--test-beat", "--transition-ms", "600") as c:
        pid = c.freeze()
        producers = c.healthy().keys()
        reference = c.image()
        c.command("FX 1 pulse=1 glow=1", "OK 1")
        ds = measure(c, reference, 1.2, "test beat")
        assert min(ds) == 0 and max(ds) >= signal_floor(reference), ds
        c.command("FX 2 pulse=0 glow=0 vignette=1", "OK 2")
        # Replies acknowledge settings, not the compositor's next frame.
        # Wait for the vignette-only output before taking the rollback baseline.
        time.sleep(.17)
        shaded = c.image()
        assert delta(reference, shaded) >= signal_floor(reference)
        assert not any(measure(c, shaded, .22, "vignette stable"))
        c.command("FX 3 vignette=0 glow=1.25", "ERR 3 OutOfRange")
        c.command("FX 4 vignette=0 mystery=1", "ERR 4 UnknownFxKey")
        assert not any(measure(c, shaded, .28, "invalid FX rollback"))
        assert c.healthy().keys() == producers and task(pid).state == "T", "FX restarted a producer"
        c.command("FX 5 vignette=0", "OK 5")
        eventually(lambda: delta(reference, c.image()) == 0)
        assert not any(measure(c, reference, .22, "return to exact zero"))
        c.shared_buffer(sway_pid)

        c.command("FX 6 pulse=0.5 glow=0.7 vignette=0.5", "OK 6")
        c.control.sendall(b"HACK 7 xmatrix\n")
        deadline = time.monotonic() + 10
        while (reply := c.status.read(0)) is None:
            assert time.monotonic() < deadline, "HACK reply timed out"
            c.image()
        assert reply == "OK 7", reply
        start = time.monotonic()
        ramp = []
        while time.monotonic() - start < .83:
            frame = c.image()
            ramp.append((time.monotonic() - start, frame.tobytes()))
        settled = ramp[-1][1]
        outgoing = reference.tobytes()
        probes = [i for i in range(len(settled)) if i % 3 != 1 and outgoing[i] > 64 and settled[i] == 0]
        assert len(probes) > 20, len(probes)
        blended = [sum(0 < rgb[i] < outgoing[i] for i in probes) for t, rgb in ramp if .12 <= t <= .48]
        assert blended and max(blended) > len(probes) // 2, blended
        c.command("SCALE 8 0.5", "OK 8")
        assert any("160x120x24" in v.args for v in c.healthy().values() if v.name == "Xvfb")
        c.image()
        print(f"active FX with crossfade and SCALE: {len(ramp)} nonblank samples, {max(blended)}/{len(probes)} blend probes", flush=True)

    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as tx:
        port = free_port()
        with client(exe, env, evidence / "beat-clock.log", "--beat-clock", str(port), "--beat-pulse", "1", "--beat-glow", "1") as c:
            c.freeze()
            reference = c.image()
            epoch = time.monotonic()

            def tick(playing=True):
                beat = (time.monotonic() - epoch) * 2
                tx.sendto(f"PAPERBEAT/1 120 {beat:.6f} 4 {int(playing)} 0 verify".encode(), ("127.0.0.1", port))

            distances = measure(c, reference, 1.3, "locked beat clock (no cycle-bars)", tick)
            assert min(distances) == 0 and max(distances) >= signal_floor(reference), distances
            c.healthy()
            for _ in range(4):
                tick(False)
                time.sleep(.035)
            assert not any(measure(c, reference, .25, "stopped beat clock"))
            tick()
            distances = measure(c, reference, .7, "beat clock relock", tick)
            assert max(distances) >= signal_floor(reference), distances
            time.sleep(2.1)
            assert not any(measure(c, reference, .25, "expired beat clock"))


def headless(exe, env, root, evidence):
    w, h, fps = 320, 240, 30
    size = w * h * 4
    for label, flags, header in (
        ("preview", ["--preview-live", "--width", str(w), "--height", str(h)], b"paperx-live/1 320 240 rgba8\n"),
        ("render", ["--render-frames", f"{w}x{h}", "--raw-rgba"], b""),
    ):
        with (evidence / f"{label}.log").open("wb") as log, process(
            exe, *flags, "--fps", str(fps), "--hack", "bsod", "--frames", "50", "--test-beat", "--beat-pulse", "1", "--beat-glow", "1",
            env=env, stdout=sp.PIPE, stderr=log,
        ) as p:
            if header:
                assert read_exact(p.stdout, len(header)) == header
            read_exact(p.stdout, size)
            hack = next(pid for pid, v in descendants(p).items() if v.name == "bsod")
            os.kill(hack, signal.SIGSTOP)
            try:
                frames = [read_exact(p.stdout, size) for _ in range(49)]
            finally:
                with contextlib.suppress(ProcessLookupError):
                    os.kill(hack, signal.SIGCONT)
            assert p.wait(5) == 0 and not p.stdout.read(1)
            assert all(frame[3::4] == b"\xff" * (w * h) for frame in frames)
            quiet, peak = frames[9], frames[16]  # frame indices 10 and 17
            assert quiet == frames[10] and quiet != peak, label
            base = Image.frombytes("RGBA", (w, h), quiet)
            changed = delta(base, Image.frombytes("RGBA", (w, h), peak))
            assert changed >= signal_floor(base), changed
            print(f"headless {label}: 50 opaque frames, {changed} pixels differ between quiet and peak", flush=True)

    port = free_port()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as tx, (evidence / "render-clock.log").open("wb") as log, process(
        exe, "--render-frames", f"{w}x{h}", "--raw-rgba", "--frames", "56", "--hack", "bsod",
        "--beat-clock", str(port), "--beat-pulse", "1", "--beat-glow", "1", env=env, stdout=sp.PIPE, stderr=log,
    ) as p:
        read_exact(p.stdout, size)
        hack = next(pid for pid, v in descendants(p).items() if v.name == "bsod")
        os.kill(hack, signal.SIGSTOP)
        try:
            base = Image.frombytes("RGBA", (w, h), read_exact(p.stdout, size))
            distances = []
            epoch = time.monotonic()
            for i in range(54):
                beat = 2 * (time.monotonic() - epoch)
                tx.sendto(f"PAPERBEAT/1 120 {beat:.6f} 4 {int(i < 44)} 0 verify".encode(), ("127.0.0.1", port))
                distances.append(delta(base, Image.frombytes("RGBA", (w, h), read_exact(p.stdout, size))))
        finally:
            with contextlib.suppress(ProcessLookupError):
                os.kill(hack, signal.SIGCONT)
        assert p.wait(5) == 0 and not p.stdout.read(1)
        assert min(distances[:44]) == 0 and max(distances[:44]) >= signal_floor(base) and not any(distances[-6:]), distances
        print(f"headless render with beat clock: 56 frames, {max(distances)} changed pixels at peak, final 6 stopped frames exact", flush=True)

    output = evidence / "fx-still.png"
    with (evidence / "still.log").open("wb") as log, process(
        exe, "--export-still-png", output, "--width", str(w), "--height", str(h), "--frames", "31",
        "--hack", "bsod", "--test-beat", "--beat-pulse", "1", "--beat-glow", "1", "--vignette", ".4", env=env, stderr=log,
    ) as p:
        hack = eventually(lambda: next((pid for pid, v in descendants(p).items() if v.name == "bsod"), None))

        def drawn():
            image = source_image(hack)
            return image if image.getbbox() else None

        eventually(drawn)
        time.sleep(.12)
        os.kill(hack, signal.SIGSTOP)
        try:
            raw = source_image(hack)
            assert p.wait(5) == 0
        finally:
            with contextlib.suppress(ProcessLookupError):
                os.kill(hack, signal.SIGCONT)
    with Image.open(output) as image:
        assert image.size == (w, h) and image.mode == "RGBA" and image.convert("RGB").getbbox()
        difference = delta(raw.convert("RGBA"), image)
        visible = delta(raw, Image.new("RGB", raw.size))
        # Some randomly chosen BSOD scenes have only a few lines of text.
        assert difference >= max(1, min(100, visible // 4)), (difference, visible)
    assert not list((root / "private").iterdir())
    print(f"headless still: nonblank 320x240 RGBA PNG, {difference} pixels changed from X11", flush=True)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("--evidence", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="paperx-fx-") as scratch:
        root = Path(scratch)
        evidence = args.evidence or root / "evidence"
        evidence.mkdir(parents=True, exist_ok=True)
        exe = args.exe.resolve(strict=True)
        print(f"Testing {exe}", flush=True)
        with sway(root, evidence) as (env, sway_pid):
            live(exe, env, sway_pid, evidence)
            headless(exe, {k: v for k, v in env.items() if k != "WAYLAND_DISPLAY"}, root, evidence)
        print("ROUND 9 FX PASS", flush=True)
