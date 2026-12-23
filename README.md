# paperx

Run upstream XScreenSaver 6.15 hacks as Wayland wallpaper. `paperx` needs
`wlr-layer-shell` and `wp_viewporter` for wallpaper, but not for PNG export or
live preview. It targets Linux (including `close_range`, available since 5.9).

```sh
nix build . -L
./result/bin/paperx --list-hacks
./result/bin/paperx --hack xmatrix --output DP-1
./result/bin/paperx --screensaver --dismiss-on-input --hack flurry
./result/bin/paperx --export-still-png still.png --hack bsod
./result/bin/paperx --preview-live --hack glmatrix --frames 6 > preview.rgba
```

`glmatrix` is the default hack. Wallpaper renders at up to 30 fps and 75% of
the output's pixel size by default. It uses the preferred fractional scale
when available, otherwise the output's integer scale, and waits for compositor
frame callbacks before requesting another frame. With no `--output`, each
output gets its own renderer and aspect ratio. Screensaver mode is a visual
overlay, **not** a lock screen or an X11 security sandbox. The dismissal option
ends the process when its overlay receives keyboard, pointer, or touch input.

`--list-hacks` writes sorted `id<TAB>label<TAB>description` records without
starting Xvfb or connecting to Wayland. The immutable catalog accepts only native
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
1.2 is available. `paperx` never converts wallpaper pixels and waits for the
compositor's `wl_buffer.release` before reusing each slot. Without FD-backed
MIT-SHM, it copies `GetImage` bytes into the same presentation buffers instead.

## Control and headless output

Use `--status-fd FD` (FD must be at least 3) for `READY` after the first
Wayland commits, or `WAITING_FOR_OUTPUT` when no output matches. With
`--live-control`, send `HACK <seq> <id>\n` on stdin. The replacement must have a
usable frame for each selected output before it replaces the current hack.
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

## Verification

```sh
nix develop -c zig build test --summary all
nix build . -L
nix flake check
nix develop -c python3 tests/verify.py ./result/bin/paperx
```

Licensed GPL-3.0-only. Vendored Wayland protocol XML preserves its own notices.
