#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Run under dbus-run-session with a private Wayland and synthetic PipeWire graph."""
import argparse
import contextlib
import os
from pathlib import Path
import signal
import tempfile

from PIL import Image

import app_capture_fixture
from sway_fixture import client, delta, sway
from verify import interrupted


class Probe:
    def __init__(self, renderer):
        self.renderer = renderer
        self.reference = renderer.image()
        visible = delta(self.reference, Image.new("RGB", self.reference.size))
        # BSOD may draw a full-color background or just a few lines.
        self.threshold = max(8, min(100, visible // 10))

    def logs(self):
        return self.renderer.logs()

    def quiet(self):
        return delta(self.reference, self.renderer.image()) == 0

    def loud(self):
        changed = delta(self.reference, self.renderer.image())
        return changed if changed >= self.threshold else False


def run(exe, root, evidence):
    with sway(root, evidence) as (env, _):
        @contextlib.contextmanager
        def launch(label, name, extra, flags=()):
            if name is not None:
                flags += ("--audio", "--audio-app", name)
            with client(exe, {**env, **extra}, evidence / f"{label}-paperx.log", *flags) as c:
                c.freeze()
                probe = Probe(c)
                c.command("FX 1 pulse=1 glow=1", "OK 1")
                yield probe

        app_capture_fixture.verify(root / "pw", env, launch, evidence=evidence)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("--evidence", type=Path)
    args = parser.parse_args()
    assert os.environ.get("DBUS_SESSION_BUS_ADDRESS"), "run under dbus-run-session"
    with tempfile.TemporaryDirectory(prefix="paperx-pw-") as scratch:
        root = Path(scratch)
        evidence = args.evidence or root / "evidence"
        evidence.mkdir(parents=True, exist_ok=True)
        exe = args.exe.resolve(strict=True)
        print(f"Testing {exe}", flush=True)
        run(exe, root, evidence)
        print("ROUND 9 PIPEWIRE PASS", flush=True)
