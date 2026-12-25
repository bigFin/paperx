# SPDX-License-Identifier: GPL-3.0-only
"""Exercise native capture on isolated PipeWire graphs, adapted from PaperPipes."""
import contextlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import struct
import subprocess as sp
import time
import wave

A, B = "app-fixture-a", "app-fixture-b"
MIC, SINK, COLLISION = "app-fixture-mic", "app-fixture-sink", "app-fixture-collision"
CAPTURE = "paper-app-capture"
DEVICE_CAPTURE = "paperx-device-capture"


def until(description, probe, timeout=8):
    end = time.monotonic() + timeout
    while True:
        result = probe()
        if result:
            return result
        assert time.monotonic() < end, description
        time.sleep(0.05)


class Rig:
    def __init__(self, root, inherited, evidence):
        self.root = root
        root.mkdir()
        self.runtime = root / "run"
        self.runtime.mkdir(mode=0o700)
        self.config = root / "cfg" / "pipewire" / "pipewire.conf.d"
        self.config.mkdir(parents=True)
        self.logs = evidence or root
        self.logs.mkdir(parents=True, exist_ok=True)
        self.settings = dict(PIPEWIRE_RUNTIME_DIR=str(self.runtime), PIPEWIRE_REMOTE="pipewire-0",
                             PIPEWIRE_CORE="pipewire-0", XDG_CONFIG_HOME=str(root / "cfg"),
                             XDG_STATE_HOME=str(root / "state"), GIO_USE_VFS="local")
        self.env = {**inherited, **self.settings}
        for key in ("WIREPLUMBER_CONFIG_DIR", "PIPEWIRE_CONFIG_DIR", "PULSE_SERVER", "PIPEWIRE_NODE",
                    "PIPEWIRE_AUTOCONNECT", "PIPEWIRE_PROPS"):
            self.env.pop(key, None)
        self.lib = (Path(shutil.which("pw-record")).resolve().parent.parent / "lib/libpipewire-0.3.so.0").resolve(strict=True)
        self.shim = root / "test-interposer.so"
        sp.run(["cc", "-fPIC", "-shared", Path(__file__).with_name("pipewire_interpose.c"), "-ldl", "-o", self.shim], check=True)
        for node, amplitude in ((A, 22000), (B, 0)):
            with wave.open(str(root / (node + ".wav")), "wb") as wav:
                wav.setparams((2, 2, 48000, 0, "NONE", "not compressed"))
                period = b"".join(struct.pack("<hh", sample, sample) for sample in
                                  (int(amplitude * math.sin(math.tau * i / 800)) for i in range(800)))
                for _ in range(120):
                    wav.writeframesraw(period * 60)

    def call(self, *cmd):
        return sp.check_output(cmd, env=self.env, timeout=5, stderr=sp.DEVNULL, text=True)

    def nodes(self):
        return {obj["info"]["props"].get("node.name"): obj for obj in json.loads(self.call("pw-dump", "Node"))}

    def properties(self, name):
        return self.nodes()[name]["info"]["props"]

    @contextlib.contextmanager
    def process(self, label, *cmd):
        with (self.logs / (label + ".log")).open("wb") as log, sp.Popen(cmd, env=self.env, stdout=log, stderr=log) as proc:
            try:
                yield proc
            finally:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=3)
                    except sp.TimeoutExpired:
                        proc.kill()
                        proc.wait(timeout=3)

    @contextlib.contextmanager
    def running(self, label, *cmd):
        with self.process(label, *cmd) as proc:
            yield proc
            assert proc.poll() is None, (label, proc.returncode, self.logs)

    @staticmethod
    def device(name, cls):
        return ("{ factory.name = support.null-audio-sink "
                f"node.name = {name} media.class = {cls} audio.position = [ FL FR ] object.linger = true }}")

    @contextlib.contextmanager
    def server(self, label, kind=None, pads=0, include_sink=True, *, hidden=False):
        runtime = self.runtime
        if hidden:
            runtime = self.root / f"staged-{label}"
            runtime.mkdir(mode=0o700)
        previous = self.env
        self.env = {**previous, "PIPEWIRE_RUNTIME_DIR": str(runtime)}
        try:
            with self._server(label, runtime / "pipewire-0", kind, pads, include_sink) as server:
                yield server
        finally:
            self.env = previous

    @contextlib.contextmanager
    def _server(self, label, sock, kind, pads, include_sink):
        sock.unlink(missing_ok=True)
        startup = [f"{{ factory = metadata args = {{ metadata.name = pad-{n} }} }}" for n in range(pads)]
        if kind:
            startup.append("{ factory = adapter args = " + self.device(COLLISION, kind) + " }")
        devices = [(SINK, "Audio/Sink")] if include_sink else []
        devices.append((MIC, "Audio/Source/Virtual"))
        startup += ["{ factory = adapter args = " + self.device(name, cls) + " }" for name, cls in devices]
        (self.config / "fixture.conf").write_text("context.objects = [\n" + "\n".join(startup) + "\n]\n")
        with self.process(label + "-pipewire", "pipewire") as server:
            until("private PipeWire socket", sock.is_socket)
            with self.process(label + "-policy", "wireplumber", "--profile=policy") as policy:
                def policy_ready():
                    try:
                        return "Settings" in self.call("wpctl", "status")
                    except sp.CalledProcessError:
                        return False

                until("WirePlumber policy", policy_ready)
                nodes = self.nodes()
                for name, _ in devices:
                    def set_default():
                        try:
                            self.call("wpctl", "set-default", str(nodes[name]["id"]))
                            return True
                        except sp.CalledProcessError:
                            return False

                    until(f"WirePlumber default {name}", set_default)
                assert policy.poll() is None and server.poll() is None, label
                yield server
                # The fault cases explicitly stop and reap the daemon.
                if server.poll() is None:
                    assert policy.poll() is None, (label, "WirePlumber exited")
                else:
                    assert server.returncode == -9, (label, server.returncode)
        sock.unlink(missing_ok=True)

    @contextlib.contextmanager
    def publish(self, watch):
        # PaperX always uses the original socket name. The monitor and fixture
        # tools connect directly to the staged daemon before it is reachable.
        socket_path = self.runtime / "pipewire-0"
        staged = Path(self.env["PIPEWIRE_RUNTIME_DIR"]) / "pipewire-0"
        assert staged != socket_path and staged.is_socket()
        assert not os.path.lexists(socket_path) and watch.fences > 0
        watch.alive()
        socket_path.symlink_to(staged)
        print(f"{watch.label}: socket published after monitor fence", flush=True)
        try:
            yield
        finally:
            socket_path.unlink()

    def play(self, label, name, *, daemon_can_die=False):
        app_name = "Paper App A" if name == A else "Paper App B"
        supervise = self.process if daemon_can_die else self.running
        return supervise(label, "pw-play", "--target", SINK, "-P",
                         f'{{ node.name = {name} application.name = "{app_name}" }}', self.root / (name + ".wav"))

    def prove_collision_is_linkable(self, label, serial):
        # This disposable control deliberately exercises the outdated numeric
        # target against the second daemon, not through either renderer.
        props = "{ node.name = collision-canary stream.capture.sink = false node.dont-fallback = true }"
        with self.running(label + "-canary", "pw-record", "--target", str(serial), "-P", props,
                          "--raw", "--rate", "48000", "--channels", "2", "--format", "s16", "/dev/null"):
            def linked():
                origin, edges = "", set()
                for line in self.call("pw-link", "-lo").splitlines():
                    if not line.startswith(" "):
                        origin = line
                    if origin.startswith(COLLISION + ":") and "|-> collision-canary:input_" in line:
                        edges.add(line.strip())
                return edges

            edges = until("collision endpoint can accept an unsafe numeric target", linked)
            # Even a single channel proves the stale serial is routable.
            print(f"{label} race control: disposable numeric target made {len(edges)} link(s)", flush=True)

    @contextlib.contextmanager
    def watch(self, label):
        with self.process(label + "-links", "stdbuf", "-oL", "pw-link", "-lom") as monitor:
            watch = LinkWatch(self, label, self.logs / (label + "-links.log"), monitor)
            watch.fence()
            yield watch
            if not watch.daemon_crashed:
                watch.phase(f"{label}: final monitor fence after client shutdown")
                assert not ({CAPTURE, DEVICE_CAPTURE} & self.nodes().keys()), (label, "capture survived shutdown")
                watch.stop("after final fence")


class MonitorFailure(AssertionError):
    pass


class LinkWatch:
    def __init__(self, rig, label, log, monitor):
        self.rig, self.label, self.log, self.monitor = rig, label, log, monitor
        self.position = 0
        self.fences = 0
        self.daemon_crashed = False
        self.origin = None

    def alive(self):
        if (code := self.monitor.poll()) is not None:
            raise MonitorFailure(f"{self.label}: monitor exited early ({code}); see {self.log}")

    def crash_daemon(self, daemon):
        self.phase(f"{self.label}: final fence before intentional daemon crash")
        self.alive()
        daemon.kill()
        assert daemon.wait(timeout=3) == -signal.SIGKILL
        # pw-link keeps running after its server disconnects. Stop it only
        # after the daemon is gone, so no live graph is left unmonitored.
        self.stop("after intentional daemon crash")
        self.daemon_crashed = True

    def stop(self, reason):
        self.alive()
        self.monitor.send_signal(signal.SIGINT)
        code = self.monitor.wait(timeout=3)
        if code != 0:
            raise MonitorFailure(f"{self.label}: monitor did not exit cleanly after SIGINT: {code}")
        print(f"{self.label}: monitor exited 0 {reason}", flush=True)

    def fence(self):
        # A new port is sent after all earlier link events on this connection.
        self.alive()
        name = f"app-fixture-fence-{self.fences}"
        self.fences += 1
        self.rig.call("pw-cli", "create-node", "adapter", self.rig.device(name, "Audio/Sink"))
        def saw_fence(prefix):
            self.alive()
            return f"{prefix}{name}:monitor_FL\n" in self.log.read_text()

        until("link subscription fence", lambda: saw_fence("+"))
        self.rig.call("pw-cli", "destroy", str(self.rig.nodes()[name]["id"]))
        until("link subscription fence removal", lambda: saw_fence("-"))
        self.alive()

    def phase(self, label, allowed=None, capture=CAPTURE, port="output"):
        self.fence()
        text = self.log.read_text()
        end = text.rfind("\n") + 1
        edges = set()
        for line in text[self.position:end].splitlines():
            if line.startswith(("+", "-", "*")) and not line[1:].startswith(" "):
                self.origin = line[1:]
            match = re.match(r"^\+\s+\|-> (.+)$", line)
            if match and match[1].startswith((CAPTURE + ":", DEVICE_CAPTURE + ":", "pw-record:")):
                edges.add((self.origin, match[1]))
        self.position = end
        expected = {(f"{allowed}:{port}_{ch}", f"{capture}:input_{ch}") for ch in ("FL", "FR")} if allowed else set()
        assert edges == expected, (label, edges, expected, self.log)
        print(f"{label}: {sorted(edges)}", flush=True)


def quiet_for(client, seconds=0.65):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        assert client.quiet(), "audio was not silent"
        time.sleep(0.06)


def check_monitor_failure(rig):
    with rig.server("monitor-negative"):
        try:
            with rig.watch("monitor-negative") as watch:
                watch.monitor.kill()
                assert watch.monitor.wait(timeout=3) == -signal.SIGKILL
        except MonitorFailure as err:
            assert "monitor exited early" in str(err), err
            print("monitor negative self-check: early monitor death rejected at final fence", flush=True)
        else:
            raise AssertionError("an early monitor death passed the fixture")


def routing_overrides(rig, watch, launch):
    called = rig.logs / "routing-override-connect.log"
    called.unlink(missing_ok=True)
    env = {**rig.settings, "LD_PRELOAD": str(rig.shim), "PAPER_TEST_REAL_LIBRARY": str(rig.lib),
           "LD_LIBRARY_PATH": str(rig.lib.parent), "PAPER_TEST_CONNECT_CALLED": str(called)}
    with rig.play("override-loud-a", A):
        for label, key, value in (
            ("node-mic", "PIPEWIRE_NODE", str(rig.properties(MIC)["object.serial"])),
            ("node-sink", "PIPEWIRE_NODE", str(rig.properties(SINK)["object.serial"])),
            ("props-mic", "PIPEWIRE_PROPS", f'{{ target.object = "{MIC}" node.dont-fallback = false }}'),
            ("props-sink", "PIPEWIRE_PROPS", f'{{ target.object = "{SINK}" node.dont-fallback = false }}'),
            ("empty-node", "PIPEWIRE_NODE", ""),
            ("autoconnect", "PIPEWIRE_AUTOCONNECT", "false"),
            ("empty-autoconnect", "PIPEWIRE_AUTOCONNECT", ""),
        ):
            with launch(label, "paper app a", {**env, key: value}) as client:
                quiet_for(client, 1.1)
                assert CAPTURE not in rig.nodes(), (label, "unexpected capture node")
            assert not called.exists(), (label, "called pw_stream_connect")
            warning = f"per-app PipeWire capture refused: {key} can override stream routing".encode()
            stderr = client.logs()
            (rig.logs / (label + "-renderer.log")).write_bytes(stderr)
            assert stderr.count(warning) == 1, (label, stderr)
            watch.phase(f"{label} ({key}={value!r}): silent, zero connect calls, one warning, clean exit")

        # Empty PROPS applies no properties. A successful call also proves
        # that the connect interposer was active for the refused launches.
        with launch("empty-props", "paper app a", {**env, "PIPEWIRE_PROPS": "", "PIPEWIRE_LATENCY": "480/48000"}) as client:
            until("capture recovers with routing overrides removed", client.loud)
        assert called.read_text().splitlines()[0] == "pw_stream_connect"
        assert b"capture refused" not in client.logs()
        watch.phase("empty PROPS and latency only: connect detected, selected app audible", A)


def verify(root, env, launch, faults=True, evidence=None):
    rig = Rig(root, env, evidence)
    with rig.server("selection"), rig.watch("selection") as watch:
        with rig.play("quiet-b", B):
            with launch("app-a", "paper app a", rig.settings) as a:
                quiet_for(a)
                watch.phase("App A absent before playback, no capture")
                with rig.play("loud-a", A):
                    before = until("app A tone", a.loud)
                    watch.phase(f"App A captured ({before} changed pixels); simultaneous B excluded", A)
                until("app A exact silence after stop", a.quiet)
                watch.phase("App A stopped, returned to exact silence")
                with rig.play("loud-a-restarted", A):
                    after = until("app A tone after restart", a.loud)
                    watch.phase(f"App A restart recovered ({after} changed pixels)", A)
            with rig.play("loud-a-control", A):
                with launch("app-b", "APP B", rig.settings) as b:
                    until("native recorder for B", lambda: CAPTURE in rig.nodes())
                    quiet_for(b)
                    watch.phase("App B quiet while loud A also plays", B)
                with launch("missing", "missing-app", rig.settings) as missing:
                    quiet_for(missing)
                    assert CAPTURE not in rig.nodes()
                watch.phase("missing app, no capture")
        routing_overrides(rig, watch, launch)
        with rig.play("desktop-loud-a", A):
            with launch("desktop", None, rig.settings, ("--audio",)) as desktop:
                changed = until("default sink monitor energy", desktop.loud)
                watch.phase(f"default sink monitor ({changed} changed pixels)", SINK, DEVICE_CAPTURE, "monitor")
            with launch("mic", None, rig.settings, ("--audio", "--audio-source", "mic")) as mic:
                until("explicit microphone native recorder", lambda: DEVICE_CAPTURE in rig.nodes())
                quiet_for(mic)
                watch.phase("explicit microphone only, loud desktop excluded", MIC, DEVICE_CAPTURE, "capture")
    with rig.server("no-sink", include_sink=False), rig.watch("no-sink") as watch:
        with launch("no-default-sink", None, rig.settings, ("--audio",)) as desktop:
            quiet_for(desktop, 1.1)
            assert MIC in rig.nodes() and DEVICE_CAPTURE not in rig.nodes()
        # The subscription is continuous. Fence after PaperX exits so the
        # synthetic fence's own sink cannot become the default during the test.
        watch.phase("default sink missing with microphone available, no fallback")
    if not faults:
        return

    check_monitor_failure(rig)
    with contextlib.ExitStack() as replacement:
        with launch("unavailable", "paper app a", rig.settings) as client:
            quiet_for(client)
            with rig.server("crash", hidden=True) as daemon, rig.watch("crash") as watch, \
                 rig.publish(watch), rig.play("before-crash", A, daemon_can_die=True) as player:
                until("recover from missing socket", client.loud)
                watch.phase("unavailable socket recovered", A)
                assert player.poll() is None
                watch.crash_daemon(daemon)
                until("crash clears energy", client.quiet)
            replacement.enter_context(rig.server("restarted", hidden=True))
            watch = replacement.enter_context(rig.watch("restarted"))
            replacement.enter_context(rig.publish(watch))
            replacement.enter_context(rig.play("after-crash", A))
            until("recover after crash", client.loud)
            watch.phase("daemon crash recovered", A)

    blocker = root / "library-blocked"
    with rig.server("blocked"), rig.watch("blocked") as watch, rig.play("blocked-loud", A):
        settings = {**rig.settings, "LD_PRELOAD": str(rig.shim), "PAPER_TEST_BLOCK_LIBRARY": str(blocker)}
        with launch("silent-default", None, settings) as client:
            quiet_for(client)
            assert not blocker.exists(), "the silent default tried to dlopen PipeWire"
        watch.phase("silent default never tried to load PipeWire")
        with launch("missing-library", "paper app a", settings) as client:
            until("loader and PATH fallback attempted", lambda: blocker.exists() and len(blocker.read_text().splitlines()) >= 2)
            soname, fallback = blocker.read_text().splitlines()
            assert soname == "libpipewire-0.3.so.0" and Path(fallback).resolve() == rig.lib, (soname, fallback)
            quiet_for(client)
            watch.phase("missing native library: soname then resolved pw-record fallback, no capture")

    for label, kind in (("mic", "Audio/Source"), ("sink", "Audio/Sink")):
        with rig.server(label + "-calibrate", kind):
            first_serial = rig.properties(COLLISION)["object.serial"]
        entered, release, returned = (root / f"{label}-{name}" for name in ("entered", "release", "returned"))
        settings = {**rig.settings, "LD_PRELOAD": str(rig.shim), "LD_LIBRARY_PATH": str(rig.lib.parent),
                    "PAPER_TEST_REAL_LIBRARY": str(rig.lib), "PAPER_TEST_ENTERED": str(entered),
                    "PAPER_TEST_RELEASE": str(release), "PAPER_TEST_RETURNED": str(returned)}
        with contextlib.ExitStack() as replacement, contextlib.ExitStack() as old:
            daemon = old.enter_context(rig.server(label + "-old"))
            watch = old.enter_context(rig.watch(label + "-old"))
            player = old.enter_context(rig.play(label + "-old-app", A, daemon_can_die=True))
            with launch(label + "-stale-serial", "paper app a", settings) as client:
                try:
                    serial = until("interposed pw_stream_connect reached", lambda: int(entered.read_text() or 0) if entered.exists() else 0)
                    assert serial == rig.properties(A)["object.serial"] and serial >= first_serial
                    watch.phase(f"{label} race: paused before stream connect")
                    assert player.poll() is None
                    watch.crash_daemon(daemon)
                    old.close()
                    replacement.enter_context(rig.server(label + "-replacement", kind, serial - first_serial, hidden=True))
                    new = replacement.enter_context(rig.watch(label + "-replacement"))
                    props = rig.properties(COLLISION)
                    assert (props["object.serial"], props["media.class"]) == (serial, kind), props
                    rig.prove_collision_is_linkable(label, serial)
                    replacement.enter_context(rig.publish(new))
                    release.touch()
                    until("real pw_stream_connect returned on the old connection", lambda: returned.exists() and returned.read_text())
                    quiet_for(client, 1.2)
                    assert CAPTURE not in rig.nodes()
                    new.phase(f"{label} race: exact stale serial {serial} now {kind}, no links")
                    replacement.enter_context(rig.play(label + "-fresh-app", A))
                    until("app recovered after exact serial collision", client.loud)
                    new.phase(f"{label} race: recovery with collision endpoint still present", A)
                finally:
                    release.touch()
