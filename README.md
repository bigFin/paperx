# paperx

Run upstream XScreenSaver 6.15 hacks as Wayland wallpaper. `paperx` needs
`wlr-layer-shell` and `wp_viewporter` for wallpaper, but not for PNG export,
live preview, or video frame export. It targets Linux (including `close_range`,
available since 5.9).

```sh
nix build . -L
./result/bin/paperx --list-hacks
./result/bin/paperx --list-hacks-json --category gl
./result/bin/paperx --hack xmatrix --output DP-1
./result/bin/paperx --random-hack --category 2d --exclude-hacks bsod --cycle-seconds 60 --transition-ms 400
./result/bin/paperx --random-hack --beat-clock --cycle-bars 4 --transition-ms 400
./result/bin/paperx --hack glmatrix --test-beat --beat-pulse 0.6 --beat-glow 0.4 --vignette 0.5
./result/bin/paperx --hack glmatrix --audio --audio-app 'Firefox' --beat-pulse 0.6
./result/bin/paperx --screensaver --dismiss-on-input --hack flurry
./result/bin/paperx --export-still-png still.png --hack bsod
./result/bin/paperx --preview-live --hack glmatrix --frames 6 > preview.rgba
./result/bin/paperx --render-frames 1920x1080 --hack xmatrix --fps 30 --duration 10 --raw-rgba \
  | ffmpeg -f rawvideo -pixel_format rgba -video_size 1920x1080 -framerate 30 -i - -pix_fmt yuv420p export.mp4
```

`glmatrix` is the default hack, or pass `--random-hack` to pick a random entry
from the immutable catalog (mutually exclusive with `--hack`). Use
`--category all|2d|gl` (default `all`, derived from upstream XScreenSaver XML
`<screensaver gl="yes">`) to filter `--random-hack`, auto-cycling, and
`--list-hacks-json`, and `--exclude-hacks ID[,ID...]` to exclude validated
catalog IDs from `--random-hack` and auto-cycling (at least one eligible hack
must remain for `--random-hack`, and at least two for auto-cycling).

In wallpaper or screensaver mode, auto-cycling automatically warm-swaps to a
new distinct random hack without blank frames, and is mutually exclusive with
`--live-control`:

- `--cycle-seconds N` (`5` to `86400`) rotates on a wall-clock interval.
- `--beat-clock [PORT] --cycle-bars N` (mutually exclusive with
  `--cycle-seconds`) listens on IPv4 loopback UDP `127.0.0.1:<port>` (default
  `41920`, unprivileged ports `1024..65535`) for `PAPERBEAT/1` text or JSON
  transport packets from Artery / Ableton Live and rotates every `N` bars
  (`1` to `64`). Reaching the bar boundary starts warming the replacement hack
  in the background and switches cleanly once every selected output has a ready
  replacement frame. Receiver locks use kernel `SO_TIMESTAMPNS` timestamps and
  `CLOCK_BOOTTIME` suspend-aware 2-second expiry, so stale packets or system
  resume never trigger phantom swaps.

Pass `--transition-ms 0..2000` (default `0`) in wallpaper or screensaver mode
to crossfade hack swaps smoothly over the given duration in milliseconds. Right
before activating a warmed replacement hack (from `--live-control` `HACK`,
`--cycle-seconds`, or `--cycle-bars`), `paperx` snapshots each output's
outgoing frame, alpha-blends from that snapshot into incoming frames using
monotonic `CLOCK_BOOTTIME` progress, and frees the snapshot once the transition
finishes to return to the unmodified presentation path when FX are off. Output resizes and `SCALE`
changes switch directly at the new resolution, and rapid back-to-back hack
swaps rebase cleanly from the current blended frame. With the default `0`,
swaps switch immediately with zero snapshot or blend overhead.

Wallpaper renders at up to 30 fps and 75% of
the output's pixel size by default. It uses the preferred fractional scale
when available, otherwise the output's integer scale, and waits for compositor
frame callbacks before requesting another frame. With no `--output`, each
output gets its own renderer and aspect ratio. Screensaver mode is a visual
overlay, **not** a lock screen or an X11 security sandbox. The dismissal option
ends the process when its overlay receives keyboard, pointer, or touch input.

`--list-hacks` writes sorted `id<TAB>label<TAB>description` records without
starting Xvfb or connecting to Wayland, and `--list-hacks-json [--category all|2d|gl]`
writes a JSON array of `{"id","label","description","category"}` objects
(`"2d"` or `"gl"`) without starting Xvfb or Wayland. The immutable catalog accepts only native
executables with matching metadata in the pinned upstream package. It excludes
utility and known network/camera programs, and effects that ask
`xscreensaver-getimage` for a desktop or configured image source the private
environment does not provide. Each renderer receives only `--root`
and a small environment with an isolated home and software Mesa driver path.
Xvfb listens locally and requires a fresh per-session cookie. This protects
against clients without the cookie, not against another process running as the
same Unix user.

With normal shutdown, including `SIGTERM`, paperx stops and reaps its Xvfb and
hack groups and adopted helpers and removes the private session directories. If paperx itself is
sent `SIGKILL`, Linux `PR_SET_PDEATHSIG` kills its direct children; their new
parent is responsible for reaping them. Standalone paperx cannot promise to
kill arbitrary grandchildren or remove session directories after `SIGKILL`.
For supervised use, put paperx in a systemd service with
`KillMode=control-group`, `RuntimeDirectory=paperx`, and
`Environment=TMPDIR=%t/paperx`. This lets systemd stop all processes in the
service and remove the private runtime directory even after a hard kill.

The X11 and Wayland buffers share one two-slot memfd per renderer when MIT-SHM
1.2 is available. With FX off and no active crossfade, `paperx` presents the
captured bytes unchanged, without a pixel pass. It waits for the
compositor's `wl_buffer.release` before reusing each slot. Without FD-backed
MIT-SHM, it copies `GetImage` bytes into the same presentation buffers instead.

## Beat effects and optional audio

Wallpaper, screensaver, live preview, PNG export, and video frame export
accept these effects. Each takes a decimal from `0.0` to `1.0` and defaults to
`0.0` (off):

- `--beat-pulse` softly zooms toward the center as the energy rises.
- `--beat-glow` lifts highlights as the energy rises.
- `--vignette` darkens the edges independently of the beat.

Use one source for pulse and glow. Without a source, their energy is zero.
`--test-beat` generates a repeatable 124 BPM envelope, using frame time for
headless output. `--beat-clock [PORT]` follows a playing `PAPERBEAT/1` clock on
loopback and falls silent when it stops or loses lock. It does not rotate hacks
unless you also pass `--cycle-bars N` in Wayland mode. Neither beat source
opens PipeWire.

`--audio` is available only in live Wayland modes. It captures the default
desktop sink's monitor. `--audio --audio-source mic` explicitly captures the
default microphone. PaperX never falls back from another source to the mic.
`--audio --audio-app NAME` listens to one playback stream, not the whole
desktop. It matches the application name, process binary, or node name
case-insensitively, preferring exact matches, then those same fields in order,
then the lowest serial. It stays silent when the app is absent and can follow
the app when it returns. `--audio` cannot be combined with either beat source,
and `--audio-app` cannot be combined with microphone capture.

The default package does not link or ship PipeWire. Only `--audio` loads
`libpipewire-0.3.so.0`, first by soname and then from `../lib` next to the
resolved `pw-record` on `PATH`. Capture needs a running PipeWire server and
session manager. If the library is unavailable, PaperX continues without
audio. It refuses capture if `PIPEWIRE_NODE` or `PIPEWIRE_AUTOCONNECT` is set
(even to an empty value), or if `PIPEWIRE_PROPS` is nonempty, because those
variables can override stream routing.

## Control and headless output

Use `--status-fd FD` (FD must be at least 3) for `READY` after the first
Wayland commits, or `WAITING_FOR_OUTPUT` when no output matches. With
`--live-control`, send newline-delimited commands on stdin:

- `HACK <seq> <id>` swaps to another catalog hack after every selected output
  has a usable replacement frame.
- `FPS <seq> <1..60>` updates frame pacing immediately with no Xvfb or hack
  restart.
- `SCALE <seq> <0.25..1.0>` performs a transactional warm-swap to the new
  render scale, keeping the old wallpaper visible until new scaled frames are
  ready on every selected output.
- `TRANSITION <seq> <0..2000>` updates the hack crossfade duration in
  milliseconds live. Passing `0` cancels any in-flight fade immediately and
  releases its snapshot; nonzero values preserve any in-flight fade's current
  progress without rewinding and finish the remaining blend at the new rate.
- `FX <seq> pulse=<0..1> glow=<0..1> vignette=<0..1>` updates any nonempty subset
  of those settings without restarting Xvfb or the hack. An unknown or repeated
  key, or an invalid value, rejects the entire update.

The status stream replies `OK <seq>\n` or `ERR <seq> <reason>\n`. Closing or
half-closing stdin gives the engine up to two seconds to finish pending replies.

Still PNG export defaults to 640×360 and saves the last nonblack image from
20 captured frames, so a blink on the final frame does not yield an empty
PNG. Live preview
defaults to 384×216 at 20 fps and runs until interrupted unless `--frames N`
is given. The preview stream is a single ASCII header
`paperx-live/1 <width> <height> rgba8\n` followed by packed, opaque RGBA8
frames. Accept dimensions from 1 to 8192, fps from 1 to 60, and wallpaper
render scale from 0.25 to 1.0.

For video export, use
`--render-frames WxH [--hack ID | --random-hack [--category all|2d|gl] [--exclude-hacks ID[,ID...]]] [--fps 1..60] [--raw-rgba]`
with exactly one of `--duration SECONDS` or `--frames N`. Export defaults to
`glmatrix` at 30 fps (or picks a filtered random catalog hack when
`--random-hack` is passed, optionally narrowed with `--category` and
`--exclude-hacks`), accepts dimensions from 1 to 8192, and waits for a
nonblack first frame. Duration accepts whole or decimal seconds from 1 to 600
and rounds up to a whole frame. Use `--frames` to request an exact count from
1 to 100,000. Like preview, it writes the `paperx-live/1` header followed by
packed, opaque RGBA8; `--raw-rgba` omits the header for tools such as `ffmpeg`.
No Wayland connection is needed. Closing the reader or sending `SIGTERM`
stops the export and cleans up its private Xvfb session.

## Verification

```sh
nix develop -c zig build test --summary all
pkg=$(nix build --no-link --print-out-paths .)
nix flake check
nix develop -c python3 tests/verify.py "$pkg/bin/paperx"
nix develop -c python3 tests/verify-fx.py "$pkg/bin/paperx"
nix develop -c dbus-run-session -- python3 tests/verify-pipewire.py "$pkg/bin/paperx"
```

Licensed GPL-3.0-only. Vendored Wayland protocol XML preserves its own notices.
