// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const wayland = @import("wayland").client;
const wl = wayland.wl;
const zwlr = wayland.zwlr;
const wp = wayland.wp;
const os = @import("os.zig");
const c = os.c;
const a = os.alloc;
const beat_clock = @import("beat_clock.zig");
const catalog = @import("catalog.zig");
const shm = @import("shm.zig");
const control = @import("control.zig");
const session = @import("session.zig");
const supervisor = @import("supervisor.zig");
const Session = session.Session;
const Options = @import("cli.zig").Options;

const Render = struct {
    session: Session,
    buffers: [2]?*wl.Buffer = @splat(null),
    busy: [2]bool = @splat(false),

    fn create(size: shm.Size, hack: *const catalog.Hack, way_shm: *wl.Shm) !*Render {
        const r = try a.create(Render);
        errdefer a.destroy(r);
        r.* = .{ .session = try Session.init(size, hack) };
        errdefer r.session.deinit();
        const pool = try way_shm.createPool(r.session.memory.fd, @intCast(size.total));
        defer pool.destroy();
        errdefer for (r.buffers) |b| {
            if (b) |buf| buf.destroy();
        };
        for (&r.buffers, 0..) |*b, i| {
            b.* = try pool.createBuffer(@intCast(r.session.memory.offset(@intCast(i))), size.w, size.h, @intCast(size.stride), .xrgb8888);
            b.*.?.setListener(*Render, released, r);
        }
        return r;
    }

    fn released(buffer: *wl.Buffer, _: wl.Buffer.Event, r: *Render) void {
        const slot: usize = if (r.buffers[0] == buffer) 0 else 1;
        r.busy[slot] = false;
    }

    fn free(r: *const Render) ?u1 {
        if (!r.busy[0]) return 0;
        if (!r.busy[1]) return 1;
        return null;
    }

    fn deinit(r: *Render) void {
        for (r.buffers) |b| if (b) |buf| buf.destroy();
        r.session.deinit();
        a.destroy(r);
    }
};

const Output = struct {
    id: u32,
    proxy: *wl.Output,
    name: ?[:0]u8 = null,
    scale: u32 = 1,
    preferred_scale_120: u32 = 0,
    mode_w: u32 = 1280,
    mode_h: u32 = 720,
    rotated: bool = false,
    w: u32 = 0,
    h: u32 = 0,
    known: bool = false,
    removed: bool = false,
    closed: bool = false,
    configured: bool = false,
    retry: i64 = 0,
    surface: ?*wl.Surface = null,
    layer: ?*zwlr.LayerSurfaceV1 = null,
    viewport: ?*wp.Viewport = null,
    fractional: ?*wp.FractionalScaleV1 = null,
    frame: ?*wl.Callback = null,
    active: ?*Render = null,
    warm: ?*Render = null,
    retired: ?*Render = null,

    fn metadata(_: *wl.Output, event: wl.Output.Event, o: *Output) void {
        switch (event) {
            .name => |n| {
                if (o.name) |old| a.free(old);
                o.name = a.dupeZ(u8, std.mem.span(n.name)) catch null;
            },
            .done => o.known = true,
            .scale => |s| o.scale = @intCast(@max(1, s.factor)),
            .mode => |m| if (m.flags.current and m.width > 0 and m.height > 0) {
                o.mode_w = @intCast(m.width);
                o.mode_h = @intCast(m.height);
            },
            .geometry => |g| o.rotated = switch (g.transform) {
                .@"90", .@"270", .flipped_90, .flipped_270 => true,
                else => false,
            },
            else => {},
        }
    }

    fn layerEvent(layer: *zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event, o: *Output) void {
        switch (event) {
            .closed => o.closed = true,
            .configure => |cfg| {
                layer.ackConfigure(cfg.serial);
                o.w = cfg.width;
                o.h = cfg.height;
                o.configured = true;
                o.retry = 0;
            },
        }
    }

    fn logical(o: Output) [2]u32 {
        const units = o.scale120();
        return .{
            if (o.w != 0) o.w else logicalAxis(if (o.rotated) o.mode_h else o.mode_w, units),
            if (o.h != 0) o.h else logicalAxis(if (o.rotated) o.mode_w else o.mode_h, units),
        };
    }

    fn logicalAxis(pixels: u32, units: u64) u32 {
        return @intCast(@min(std.math.maxInt(u32), @max(1, (@as(u64, pixels) * 120 + units / 2) / units)));
    }

    fn scale120(o: Output) u64 {
        return if (o.preferred_scale_120 != 0) o.preferred_scale_120 else @as(u64, o.scale) * 120;
    }

    fn preferredScale(_: *wp.FractionalScaleV1, event: wp.FractionalScaleV1.Event, o: *Output) void {
        if (event.preferred_scale.scale != 0) o.preferred_scale_120 = event.preferred_scale.scale;
        o.retry = 0;
    }

    fn size(o: Output, scale: f64) !shm.Size {
        const l = o.logical();
        if (l[0] > std.math.maxInt(i32) or l[1] > std.math.maxInt(i32)) return error.InvalidDimensions;
        const factor = @as(f64, @floatFromInt(o.scale120())) / 120 * scale;
        const w = @round(@as(f64, @floatFromInt(l[0])) * factor);
        const h = @round(@as(f64, @floatFromInt(l[1])) * factor);
        if (w > 8192 or h > 8192) return error.InvalidDimensions;
        return shm.Size.init(@intFromFloat(@max(1, w)), @intFromFloat(@max(1, h)));
    }

    fn open(o: *Output, app: *App) !void {
        const surface = try app.compositor.?.createSurface();
        o.surface = surface;
        if (!app.opts.dismiss) {
            const region = try app.compositor.?.createRegion();
            defer region.destroy();
            surface.setInputRegion(region);
        }
        const layer = try app.shell.?.getLayerSurface(surface, o.proxy, if (app.opts.screensaver) .overlay else .background, "paperx");
        o.layer = layer;
        layer.setListener(*Output, layerEvent, o);
        layer.setExclusiveZone(-1);
        layer.setSize(0, 0);
        layer.setAnchor(.{ .top = true, .bottom = true, .left = true, .right = true });
        if (app.opts.dismiss) layer.setKeyboardInteractivity(1);
        o.viewport = try app.viewporter.?.getViewport(surface);
        if (app.fractional) |manager| {
            o.fractional = try manager.getFractionalScale(surface);
            o.fractional.?.setListener(*Output, preferredScale, o);
        }
        surface.commit();
    }

    fn frameDone(cb: *wl.Callback, _: wl.Callback.Event, o: *Output) void {
        cb.destroy();
        o.frame = null;
    }

    fn present(o: *Output, r: *Render, slot: u1) !void {
        std.debug.assert(!r.busy[slot]);
        const surface = o.surface.?;
        if (o.frame == null) {
            o.frame = try surface.frame();
            o.frame.?.setListener(*Output, frameDone, o);
        }
        r.busy[slot] = true;
        const l = o.logical();
        o.viewport.?.setDestination(@intCast(l[0]), @intCast(l[1]));
        surface.attach(r.buffers[slot], 0, 0);
        surface.damageBuffer(0, 0, r.session.memory.size.w, r.session.memory.size.h);
        surface.commit();
    }

    fn cancelWarm(o: *Output) void {
        if (o.warm) |r| r.deinit();
        o.warm = null;
    }

    fn promote(o: *Output) !void {
        const r = o.warm.?;
        try o.present(r, r.session.first.?);
        o.warm = null;
        r.session.first = null;
        o.retired = o.active;
        o.active = r;
    }

    fn destroy(o: *Output) void {
        if (o.frame) |p| p.destroy();
        if (o.fractional) |p| p.destroy();
        if (o.viewport) |v| v.destroy();
        if (o.layer) |p| p.destroy();
        if (o.surface) |p| p.destroy();
        o.cancelWarm();
        if (o.active) |r| r.deinit();
        if (o.retired) |r| r.deinit();
        if (o.proxy.getVersion() >= 3) o.proxy.release() else o.proxy.destroy();
        if (o.name) |name| a.free(name);
        a.destroy(o);
    }
};

const Seat = struct {
    app: *App,
    id: u32,
    proxy: *wl.Seat,
    keyboard: ?*wl.Keyboard = null,
    pointer: ?*wl.Pointer = null,
    touch: ?*wl.Touch = null,
    removed: bool = false,

    fn event(_: *wl.Seat, e: wl.Seat.Event, s: *Seat) void {
        switch (e) {
            .capabilities => |caps| {
                if (caps.capabilities.keyboard and s.keyboard == null) {
                    s.keyboard = s.proxy.getKeyboard() catch return;
                    s.keyboard.?.setListener(*Seat, key, s);
                } else if (!caps.capabilities.keyboard) s.dropKeyboard();
                if (caps.capabilities.pointer and s.pointer == null) {
                    s.pointer = s.proxy.getPointer() catch return;
                    s.pointer.?.setListener(*Seat, mouse, s);
                } else if (!caps.capabilities.pointer) s.dropPointer();
                if (caps.capabilities.touch and s.touch == null) {
                    s.touch = s.proxy.getTouch() catch return;
                    s.touch.?.setListener(*Seat, finger, s);
                } else if (!caps.capabilities.touch) s.dropTouch();
            },
            else => {},
        }
    }
    fn key(_: *wl.Keyboard, e: wl.Keyboard.Event, s: *Seat) void {
        switch (e) {
            .keymap => |m| std.posix.close(m.fd),
            .key => s.app.dismissed = true,
            else => {},
        }
    }
    fn mouse(_: *wl.Pointer, e: wl.Pointer.Event, s: *Seat) void {
        switch (e) {
            .motion, .button, .axis => s.app.dismissed = true,
            else => {},
        }
    }
    fn finger(_: *wl.Touch, e: wl.Touch.Event, s: *Seat) void {
        if (e == .down) s.app.dismissed = true;
    }
    fn dropKeyboard(s: *Seat) void {
        if (s.keyboard) |p| {
            if (p.getVersion() >= 3) p.release() else p.destroy();
        }
        s.keyboard = null;
    }
    fn dropPointer(s: *Seat) void {
        if (s.pointer) |p| {
            if (p.getVersion() >= 3) p.release() else p.destroy();
        }
        s.pointer = null;
    }
    fn dropTouch(s: *Seat) void {
        if (s.touch) |p| {
            if (p.getVersion() >= 3) p.release() else p.destroy();
        }
        s.touch = null;
    }
    fn deinit(s: *Seat) void {
        s.dropKeyboard();
        s.dropPointer();
        s.dropTouch();
        if (s.proxy.getVersion() >= 5) s.proxy.release() else s.proxy.destroy();
        a.destroy(s);
    }
};

const Pipe = struct {
    fd: ?i32,
    bytes: [control.limit + 128]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    fn pending(p: Pipe) bool {
        return p.start < p.end;
    }

    fn reply(p: *Pipe, seq: []const u8, result: anyerror!void) !void {
        if (p.fd == null) return;
        const line = if (result) |_| try std.fmt.bufPrint(p.bytes[p.end..], "OK {s}\n", .{seq}) else |err| try std.fmt.bufPrint(p.bytes[p.end..], "ERR {s} {s}\n", .{ seq, @errorName(err) });
        p.end += line.len;
    }

    fn note(p: *Pipe, text: []const u8) bool {
        if (p.fd == null) return true;
        if (p.pending()) return false;
        @memcpy(p.bytes[0..text.len], text);
        p.end = text.len;
        return true;
    }

    fn flush(p: *Pipe) !void {
        if (!p.pending()) return;
        const n = std.posix.write(p.fd.?, p.bytes[p.start..p.end]) catch |err| switch (err) {
            error.WouldBlock => return,
            error.BrokenPipe => {
                p.fd = null;
                p.start = 0;
                p.end = 0;
                return;
            },
            else => return err,
        };
        if (n == 0) return error.WriteZero;
        p.start += n;
        if (!p.pending()) {
            p.start = 0;
            p.end = 0;
        }
    }
};

const Swap = struct {
    hack: *const catalog.Hack,
    scale: f64,
    until: i64,
    control: bool,
};

fn fallbackHack(current: *const catalog.Hack, filter: catalog.Filter, cycling: bool, ready: ?bool) ?*const catalog.Hack {
    if (cycling and ready != true) return filter.random(current);
    return null;
}

const App = struct {
    opts: Options,
    display: *wl.Display,
    compositor: ?*wl.Compositor = null,
    shell: ?*zwlr.LayerShellV1 = null,
    way_shm: ?*wl.Shm = null,
    viewporter: ?*wp.Viewporter = null,
    fractional: ?*wp.FractionalScaleManagerV1 = null,
    outputs: std.ArrayList(*Output) = .empty,
    seats: std.ArrayList(*Seat) = .empty,
    registry_error: bool = false,
    dismissed: bool = false,
    current: *const catalog.Hack,
    fps: u8,
    scale: f64,
    swap: ?Swap = null,
    cycle_at: ?i64 = null,
    beat_receiver: ?beat_clock.Receiver = null,
    beat_cycler: beat_clock.Cycler = .{},
    awaiting_flush: bool = false,
    seq: [control.limit]u8 = undefined,
    seq_len: usize = 0,
    status: Pipe,
    ready: ?bool = null,
    reader: control.Reader = .{},
    eof: bool = false,
    drain_until: ?i64 = null,
    fds: std.ArrayList(c.struct_pollfd) = .empty,

    fn globals(reg: *wl.Registry, e: wl.Registry.Event, app: *App) void {
        app.handleGlobal(reg, e) catch {
            app.registry_error = true;
        };
    }

    fn handleGlobal(app: *App, reg: *wl.Registry, event: wl.Registry.Event) !void {
        const eq = std.mem.eql;
        switch (event) {
            .global => |g| {
                const name = std.mem.span(g.interface);
                if (eq(u8, name, std.mem.span(wl.Compositor.interface.name))) {
                    if (app.compositor == null and g.version >= 4) app.compositor = try reg.bind(g.name, wl.Compositor, 4);
                } else if (eq(u8, name, std.mem.span(zwlr.LayerShellV1.interface.name))) {
                    if (app.shell == null) app.shell = try reg.bind(g.name, zwlr.LayerShellV1, 1);
                } else if (eq(u8, name, std.mem.span(wl.Shm.interface.name))) {
                    if (app.way_shm == null) {
                        app.way_shm = try reg.bind(g.name, wl.Shm, 1);
                        app.way_shm.?.setListener(*App, shmFormat, app);
                    }
                } else if (eq(u8, name, std.mem.span(wp.Viewporter.interface.name))) {
                    if (app.viewporter == null) app.viewporter = try reg.bind(g.name, wp.Viewporter, 1);
                } else if (eq(u8, name, std.mem.span(wp.FractionalScaleManagerV1.interface.name))) {
                    if (app.fractional == null) app.fractional = try reg.bind(g.name, wp.FractionalScaleManagerV1, 1);
                } else if (eq(u8, name, std.mem.span(wl.Output.interface.name))) {
                    const o = try a.create(Output);
                    errdefer a.destroy(o);
                    o.* = .{ .id = g.name, .proxy = try reg.bind(g.name, wl.Output, @min(g.version, 4)), .known = g.version < 2 };
                    try app.outputs.append(a, o);
                    o.proxy.setListener(*Output, Output.metadata, o);
                } else if (app.opts.dismiss and eq(u8, name, std.mem.span(wl.Seat.interface.name))) {
                    const seat = try a.create(Seat);
                    errdefer a.destroy(seat);
                    seat.* = .{ .app = app, .id = g.name, .proxy = try reg.bind(g.name, wl.Seat, @min(g.version, 5)) };
                    try app.seats.append(a, seat);
                    seat.proxy.setListener(*Seat, Seat.event, seat);
                }
            },
            .global_remove => |g| {
                for (app.outputs.items) |o| if (o.id == g.name) {
                    o.removed = true;
                };
                for (app.seats.items) |s| if (s.id == g.name) {
                    s.removed = true;
                };
            },
        }
    }

    fn shmFormat(_: *wl.Shm, _: wl.Shm.Event, _: *App) void {}

    fn deinit(app: *App) void {
        if (app.beat_receiver) |r| r.deinit();
        for (app.outputs.items) |o| o.destroy();
        for (app.seats.items) |s| s.deinit();
        app.outputs.deinit(a);
        app.seats.deinit(a);
        app.fds.deinit(a);
        if (app.viewporter) |p| p.destroy();
        if (app.fractional) |p| p.destroy();
        if (app.shell) |p| p.destroy();
        if (app.compositor) |p| p.destroy();
        if (app.way_shm) |p| p.destroy();
    }

    fn outputSelected(app: App, o: Output) bool {
        if (!o.known) return false;
        const name = app.opts.output orelse return true;
        return std.mem.eql(u8, name, o.name orelse return false);
    }

    fn setFps(app: *App, fps: u8) void {
        const old_interval = session.frameInterval(app.fps);
        const new_interval = session.frameInterval(fps);
        app.fps = fps;
        if (old_interval == new_interval) return;
        for (app.outputs.items) |o| {
            if (o.active) |r| if (!r.session.stopped and r.session.due != 0) {
                r.session.due = r.session.due - old_interval + new_interval;
            };
            if (o.warm) |r| if (!r.session.stopped and r.session.due != 0) {
                r.session.due = r.session.due - old_interval + new_interval;
            };
        }
    }

    fn fail(app: *App, err: anyerror) !void {
        for (app.outputs.items) |o| o.cancelWarm();
        const s = app.swap.?;
        app.swap = null;
        if (s.control) {
            try app.status.reply(app.seq[0..app.seq_len], err);
        } else {
            std.log.warn("auto-cycle to {s} failed: {s}", .{ s.hack.id, @errorName(err) });
            if (app.opts.cycle_seconds != null) {
                app.cycle_at = if (err == error.NoOutput) null else os.now() + 2000;
            } else if (err == error.NoOutput) {
                app.beat_cycler.reset();
            } else {
                app.beat_cycler.retryNextBar();
            }
        }
    }

    fn warm(app: *App, o: *Output, size: shm.Size, hack: *const catalog.Hack, forced: bool) !void {
        if (o.warm) |r| {
            const old = r.session.memory.size;
            if (old.w != size.w or old.h != size.h or r.session.hack != hack) o.cancelWarm();
        }
        if (o.warm == null) {
            if (!forced) if (o.active) |r| {
                const old = r.session.memory.size;
                if (!r.session.stopped and old.w == size.w and old.h == size.h and r.session.hack == hack) return;
            };
            o.warm = try Render.create(size, hack, app.way_shm.?);
        }
        if (try o.warm.?.session.warm(app.fps)) {
            try o.warm.?.session.server.check();
            if (!forced) try o.promote();
        }
    }

    fn update(app: *App) !void {
        if (app.registry_error) return error.Registry;
        var i: usize = 0;
        while (i < app.outputs.items.len) {
            const o = app.outputs.items[i];
            if (o.closed or o.removed) {
                _ = app.outputs.swapRemove(i);
                o.destroy();
            } else i += 1;
        }
        i = 0;
        while (i < app.seats.items.len) {
            const s = app.seats.items[i];
            if (s.removed) {
                _ = app.seats.swapRemove(i);
                s.deinit();
            } else i += 1;
        }
        var any_selected = false;
        for (app.outputs.items) |o| if (app.outputSelected(o.*)) {
            any_selected = true;
            break;
        };
        if (app.beat_receiver) |*rx| {
            const armed = any_selected and app.ready == true;
            if (try rx.pollCycle(&app.beat_cycler, armed, app.swap != null)) {
                if (app.swap == null) {
                    if (app.opts.filter.random(app.current)) |next| {
                        app.swap = .{
                            .hack = next,
                            .scale = app.scale,
                            .until = os.now() + session.warm_ms,
                            .control = false,
                        };
                    }
                }
            }
        }
        if (app.swap == null) if (app.cycle_at) |when| if (os.now() >= when) {
            if (any_selected) {
                if (app.opts.filter.random(app.current)) |next| {
                    app.swap = .{
                        .hack = next,
                        .scale = app.scale,
                        .until = os.now() + session.warm_ms,
                        .control = false,
                    };
                }
            } else {
                app.cycle_at = null;
            }
        };

        var selected: usize = 0;
        var active: usize = 0;
        var warmed: usize = 0;
        for (app.outputs.items) |o| {
            if (!app.outputSelected(o.*)) continue;
            selected += 1;
            if (o.surface == null) try o.open(app);
            if (!o.configured) continue;
            if (o.active) |r| {
                if (!r.session.stopped) {
                    const result = r.session.tick(if (o.frame == null) r.free() else null, app.fps);
                    if (result) |slot| {
                        if (slot) |s| try o.present(r, s);
                    } else |err| {
                        // Keep the Wayland buffers and their memfd, but tear
                        // down the producer now rather than after recovery.
                        r.session.stop();
                        std.log.warn("active hack stopped: {s}", .{@errorName(err)});
                    }
                }
            }
            if (app.swap != null or os.now() >= o.retry) {
                o.retry = 0;
                const target_hack = if (app.swap) |s| s.hack else app.current;
                const target_scale = if (app.swap) |s| s.scale else app.scale;
                const size = o.size(target_scale);
                const result = if (size) |sz| app.warm(o, sz, target_hack, app.swap != null) else |err| err;
                result catch |err| {
                    if (app.swap != null) {
                        try app.fail(err);
                        return;
                    }
                    if (fallbackHack(app.current, app.opts.filter, app.opts.cycling(), app.ready)) |next| {
                        std.log.warn("cannot start initial {s} on {s} ({s}); falling back to {s}", .{ app.current.id, o.name orelse "output", @errorName(err), next.id });
                        app.current = next;
                        for (app.outputs.items) |out| out.cancelWarm();
                        o.retry = os.now() + 2000;
                        return;
                    }
                    std.log.warn("cannot start {s} on {s}: {s}", .{ app.current.id, o.name orelse "output", @errorName(err) });
                    o.cancelWarm();
                    o.retry = os.now() + 2000;
                };
            }
            if (o.active) |r| if (!r.session.stopped) {
                active += 1;
            };
            if (o.warm) |r| if (r.session.first != null) {
                warmed += 1;
            };
        }
        if (app.swap) |s| {
            if (selected == 0) {
                try app.fail(error.NoOutput);
            } else if (warmed == selected) {
                // Present every replacement before destroying any old buffer.
                for (app.outputs.items) |o| if (app.outputSelected(o.*)) try o.promote();
                app.current = s.hack;
                app.scale = s.scale;
                app.swap = null;
                if (s.control) {
                    app.awaiting_flush = true;
                } else if (app.opts.cycle_seconds) |secs| {
                    app.cycle_at = os.now() + @as(i64, secs) * 1000;
                }
            } else if (os.now() >= s.until) {
                try app.fail(error.WarmupTimeout);
            }
        }
        for (app.outputs.items) |o| {
            if (o.retired) |r| {
                r.deinit();
                o.retired = null;
            }
        }
        if (selected == 0) {
            app.cycle_at = null;
            app.beat_cycler.reset();
        } else if (selected == active and app.swap == null and app.cycle_at == null) {
            if (app.opts.cycle_seconds) |secs| {
                app.cycle_at = os.now() + @as(i64, secs) * 1000;
            }
        }
        if (!app.awaiting_flush and (selected == 0 or selected == active)) {
            const is_ready = selected != 0;
            if (app.ready != is_ready and app.status.note(if (is_ready) "READY\n" else "WAITING_FOR_OUTPUT\n")) {
                app.ready = is_ready;
            }
        }
    }

    fn readControl(app: *App) !void {
        if (app.swap != null or app.awaiting_flush or app.status.pending() or app.eof) return;
        var i: usize = 0;
        while (i < 1024) : (i += 1) {
            var byte: [1]u8 = undefined;
            const n = std.posix.read(0, &byte) catch |err| switch (err) {
                error.WouldBlock => return,
                else => return err,
            };
            if (n == 0) {
                app.eof = true;
                return;
            }
            const line = app.reader.push(byte[0]) orelse continue;
            const seq = line.sequence() orelse continue;
            if (line.parse()) |cmd| {
                switch (cmd) {
                    .hack => |hack| {
                        @memcpy(app.seq[0..seq.len], seq);
                        app.seq_len = seq.len;
                        app.swap = .{ .hack = hack, .scale = app.scale, .until = os.now() + session.warm_ms, .control = true };
                    },
                    .scale => |scale| {
                        @memcpy(app.seq[0..seq.len], seq);
                        app.seq_len = seq.len;
                        app.swap = .{ .hack = app.current, .scale = scale, .until = os.now() + session.warm_ms, .control = true };
                    },
                    .fps => |fps| {
                        app.setFps(fps);
                        try app.status.reply(seq, {});
                    },
                }
                return;
            } else |err| {
                try app.status.reply(seq, err);
                return;
            }
        }
    }

    fn wait(app: *App) !void {
        if (!app.display.prepareRead()) return;
        var prepared = true;
        defer if (prepared) app.display.cancelRead();
        var way_events: c_short = c.POLLIN;
        switch (app.display.flush()) {
            .SUCCESS => if (app.awaiting_flush) {
                app.awaiting_flush = false;
                try app.status.reply(app.seq[0..app.seq_len], {});
            },
            .AGAIN => way_events |= c.POLLOUT,
            else => return error.WaylandFlush,
        }
        const can_read = app.swap == null and !app.awaiting_flush and !app.status.pending();
        const base = [_]c.struct_pollfd{
            .{ .fd = app.display.getFd(), .events = way_events, .revents = 0 },
            .{ .fd = if (app.opts.control and !app.eof and (can_read or app.drain_until == null)) 0 else -1, .events = (if (app.drain_until == null) @as(c_short, c.POLLRDHUP) else 0) | (if (can_read) @as(c_short, c.POLLIN) else 0), .revents = 0 },
            .{ .fd = if (app.status.pending()) app.status.fd.? else -1, .events = c.POLLOUT, .revents = 0 },
        };
        app.fds.clearRetainingCapacity();
        try app.fds.appendSlice(a, &base);
        try session.watch(&app.fds, os.signal_fd);
        if (app.beat_receiver) |rx| try session.watch(&app.fds, rx.fd);
        var deadline = app.drain_until;
        if (app.swap) |s| {
            session.sooner(&deadline, s.until);
        } else if (app.cycle_at) |when| {
            session.sooner(&deadline, when);
        }
        if (app.beat_receiver) |*rx| {
            if (try rx.nextDeadlineMs(app.beat_cycler, app.ready == true, app.swap != null, os.now())) |when| {
                session.sooner(&deadline, when);
            }
        }
        for (app.outputs.items) |o| {
            if (!app.outputSelected(o.*) or !o.configured) continue;
            if (o.active) |r| try r.session.poll(&app.fds, &deadline, false, o.frame == null and r.free() != null);
            if (o.warm) |r| {
                try r.session.poll(&app.fds, &deadline, true, true);
            } else if (o.retry != 0 or o.active == null or o.active.?.session.stopped) {
                session.sooner(&deadline, o.retry);
            }
        }
        const timeout: c_int = if (deadline) |when| @intCast(@min(std.math.maxInt(c_int), @max(0, when - os.now()))) else -1;
        const fds = app.fds.items;
        const rc = c.poll(fds.ptr, fds.len, timeout);
        if (rc < 0) {
            if (c.__errno_location().* == c.EINTR) return;
            return error.Poll;
        }
        if (fds[0].revents & (c.POLLNVAL | c.POLLERR | c.POLLHUP) != 0) return error.WaylandDisconnected;
        if (fds[0].revents & c.POLLIN != 0) {
            prepared = false;
            if (app.display.readEvents() != .SUCCESS) return error.WaylandRead;
        }
        if (fds[1].revents & (c.POLLNVAL | c.POLLERR) != 0) return error.ControlInput;
        if (fds[1].revents & (c.POLLRDHUP | c.POLLHUP) != 0 and app.drain_until == null) app.drain_until = os.now() + 2000;
        if (fds[2].revents & c.POLLNVAL != 0) return error.InvalidStatusFd;
        if (fds[2].revents != 0) try app.status.flush();
        if (fds[1].revents != 0 and !os.stopping()) try app.readControl();
    }
};

pub fn run(opts: Options) !void {
    if (opts.status) |fd| {
        const flags = c.fcntl(fd, c.F_GETFL);
        if (flags < 0 or flags & c.O_ACCMODE == c.O_RDONLY) return error.InvalidStatusFd;
        try os.nonblock(fd);
    }
    if (opts.control) try os.nonblock(0);
    var beat_receiver = if (opts.beat_clock) |port| try beat_clock.Receiver.init(port) else null;
    errdefer if (beat_receiver) |r| r.deinit();
    const display = try wl.Display.connect(null);
    defer display.disconnect();
    const registry = try display.getRegistry();
    defer registry.destroy();
    var app: App = .{
        .opts = opts,
        .display = display,
        .current = opts.hack,
        .fps = opts.fps,
        .scale = opts.scale,
        .beat_receiver = beat_receiver,
        .beat_cycler = beat_clock.Cycler.init(opts.cycle_bars orelse 1),
        .status = .{ .fd = opts.status },
    };
    beat_receiver = null;
    defer app.deinit();
    registry.setListener(*App, App.globals, &app);
    if (display.roundtrip() != .SUCCESS or app.registry_error) return error.WaylandRegistry;
    if (app.compositor == null or app.shell == null or app.way_shm == null or app.viewporter == null) return error.MissingWaylandGlobals;
    if (display.roundtrip() != .SUCCESS) return error.WaylandRegistry;
    while (!os.stopping() and !app.dismissed) {
        supervisor.collect();
        if (os.stopping()) break;
        if (display.dispatchPending() != .SUCCESS) return error.WaylandDispatch;
        if (app.dismissed) break;
        if (app.drain_until) |until| if (os.now() >= until) break;
        try app.update();
        try app.status.flush();
        if (opts.control and (app.status.fd == null or (app.eof and app.swap == null and !app.awaiting_flush and !app.status.pending()))) break;
        try app.wait();
    }
}

test "initial cycle fallback switches to a distinct catalog hack only before READY" {
    const start = catalog.find("xmatrix").?;
    try std.testing.expect(fallbackHack(start, .{}, false, null) == null);
    try std.testing.expect(fallbackHack(start, .{}, true, true) == null);
    for ([_]?bool{ null, false }) |ready| {
        for (0..16) |_| {
            const next = fallbackHack(start, .{}, true, ready).?;
            try std.testing.expect(catalog.find(next.id) == next);
            try std.testing.expect(next != start);
        }
    }
    const gl_only: catalog.Filter = .{ .category = .gl };
    for (0..16) |_| {
        const next = fallbackHack(start, gl_only, true, null).?;
        try std.testing.expect(next.category == .gl and next.gl);
    }
}
