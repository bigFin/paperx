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
const fx = @import("fx.zig");
const audio = @import("audio.zig");
const catalog = @import("catalog.zig");
const shm = @import("shm.zig");
const control = @import("control.zig");
const session = @import("session.zig");
const supervisor = @import("supervisor.zig");
const Session = session.Session;
const Options = @import("cli.zig").Options;

pub fn transitionProgress(start_ns: u64, now_ns: u64, duration_ms: u16) f64 {
    if (duration_ms == 0) return 1.0;
    const duration_ns = @as(u64, duration_ms) * std.time.ns_per_ms;
    const elapsed_ns = now_ns -| start_ns;
    if (elapsed_ns >= duration_ns) return 1.0;
    return @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(duration_ns));
}

pub fn blendFrames(
    dst: []u8,
    dst_size: shm.Size,
    old: []const u8,
    old_size: shm.Size,
    new: []const u8,
    new_size: shm.Size,
    t: f64,
) error{DimensionMismatch}!void {
    if (dst_size.w != old_size.w or dst_size.h != old_size.h or
        dst_size.w != new_size.w or dst_size.h != new_size.h or
        dst.len != dst_size.frame or old.len != old_size.frame or new.len != new_size.frame)
    {
        return error.DimensionMismatch;
    }
    const clamped = if (std.math.isNan(t)) 1.0 else std.math.clamp(t, 0.0, 1.0);
    const w_new: u32 = @intFromFloat(@round(clamped * 65536.0));
    if (w_new == 0) {
        if (dst.ptr != old.ptr) @memcpy(dst, old);
        return;
    }
    if (w_new >= 65536) {
        if (dst.ptr != new.ptr) @memcpy(dst, new);
        return;
    }
    if (old.ptr == new.ptr) {
        if (dst.ptr != old.ptr) @memcpy(dst, old);
        return;
    }
    const w_old: u32 = 65536 - w_new;
    for (0..dst.len) |i| {
        dst[i] = @intCast((@as(u32, old[i]) * w_old + @as(u32, new[i]) * w_new + 32768) >> 16);
    }
}

const Transition = struct {
    from: []u8,
    size: shm.Size,
    anchor_ns: u64 = 0,
    duration_ms: u16,
    base_progress: f64 = 0.0,
    started: bool = false,

    fn init(allocator: std.mem.Allocator, reuse: ?[]u8, src: []const u8, size: shm.Size, duration_ms: u16) ?Transition {
        if (duration_ms == 0 or src.len != size.frame) {
            if (reuse) |old| allocator.free(old);
            return null;
        }
        const buf: []u8 = if (reuse) |old| blk: {
            if (old.len == size.frame) break :blk old;
            allocator.free(old);
            break :blk allocator.alloc(u8, size.frame) catch return null;
        } else (allocator.alloc(u8, size.frame) catch return null);
        @memcpy(buf, src);
        return .{
            .from = buf,
            .size = size,
            .duration_ms = duration_ms,
        };
    }

    fn deinit(tr: *Transition, allocator: std.mem.Allocator) void {
        allocator.free(tr.from);
        tr.* = undefined;
    }

    fn start(tr: *Transition, now_ns: u64) void {
        if (!tr.started) {
            tr.anchor_ns = now_ns;
            tr.started = true;
        }
    }

    fn progress(tr: Transition, now_ns: u64) f64 {
        if (tr.duration_ms == 0) return 1.0;
        if (!tr.started) return tr.base_progress;
        if (tr.base_progress >= 1.0) return 1.0;
        const duration_ns = @as(f64, @floatFromInt(tr.duration_ms)) * std.time.ns_per_ms;
        const elapsed_ns = @as(f64, @floatFromInt(now_ns -| tr.anchor_ns));
        const p = tr.base_progress + (elapsed_ns / duration_ns);
        return if (p >= 1.0) 1.0 else p;
    }

    fn remainingMs(tr: Transition, now_ns: u64) ?i64 {
        if (!tr.started) return 0;
        const p = tr.progress(now_ns);
        if (p >= 1.0) return 0;
        const rem_ns = (1.0 - p) * @as(f64, @floatFromInt(tr.duration_ms)) * std.time.ns_per_ms;
        const rem_ms = @ceil(rem_ns / std.time.ns_per_ms);
        return @max(1, @as(i64, @intFromFloat(rem_ms)));
    }

    fn retune(tr: *Transition, new_ms: u16, now_ns: u64) bool {
        if (new_ms == 0) return false;
        if (!tr.started) {
            tr.duration_ms = new_ms;
            return true;
        }
        const cur = tr.progress(now_ns);
        if (cur >= 1.0) return false;
        tr.base_progress = cur;
        tr.anchor_ns = now_ns;
        tr.duration_ms = new_ms;
        return true;
    }
};

fn expireTransitionState(slot: *?Transition, allocator: std.mem.Allocator, now_ns: u64) bool {
    const tr = &(slot.* orelse return false);
    if (tr.progress(now_ns) >= 1.0) {
        tr.deinit(allocator);
        slot.* = null;
        return true;
    }
    return false;
}

pub fn shouldProtectPresented(transition_ms: u16, has_active_transition: bool) bool {
    return transition_ms > 0 or has_active_transition;
}

pub fn chooseSlot(busy: [2]bool, presented: ?u1, protect_presented: bool) ?u1 {
    if (protect_presented) if (presented) |p| {
        const other: u1 = p ^ 1;
        if (!busy[other]) return other;
        if (!busy[p]) return p;
        return null;
    };
    if (!busy[0]) return 0;
    if (!busy[1]) return 1;
    return null;
}

const PreservedFrame = struct {
    bytes: ?[]u8 = null,
    valid: bool = false,

    fn clear(pf: *PreservedFrame) void {
        pf.valid = false;
    }

    fn deinit(pf: *PreservedFrame, allocator: std.mem.Allocator) void {
        if (pf.bytes) |buf| allocator.free(buf);
        pf.* = .{};
    }

    fn saveBeforeCapture(
        pf: *PreservedFrame,
        allocator: std.mem.Allocator,
        memory: shm.Memory,
        presented: ?u1,
        capture_slot: u1,
        protect_presented: bool,
    ) bool {
        if (!protect_presented) {
            pf.valid = false;
            return true;
        }
        const p = presented orelse return true;
        if (capture_slot != p) return true;
        const src = memory.frame(p);
        const buf: []u8 = if (pf.bytes) |existing| blk: {
            if (existing.len == src.len) break :blk existing;
            allocator.free(existing);
            pf.bytes = null;
            break :blk allocator.alloc(u8, src.len) catch return false;
        } else (allocator.alloc(u8, src.len) catch return false);
        pf.bytes = buf;
        @memcpy(buf, src);
        pf.valid = true;
        return true;
    }

    fn snapshotSource(
        pf: PreservedFrame,
        memory: shm.Memory,
        presented: ?u1,
        in_flight_slot: ?u1,
    ) ?[]const u8 {
        const p = presented orelse return null;
        if (pf.valid) return pf.bytes;
        if (in_flight_slot) |req_slot| if (req_slot == p) return null;
        return memory.frame(p);
    }
};

const Render = struct {
    session: Session,
    buffers: [2]?*wl.Buffer = @splat(null),
    busy: [2]bool = @splat(false),
    presented: ?u1 = null,
    preserved: PreservedFrame = .{},
    effects: fx.Processor = .{},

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

    fn free(r: *const Render, protect_presented: bool) ?u1 {
        return chooseSlot(r.busy, r.presented, protect_presented);
    }

    fn inFlightSlot(r: *const Render) ?u1 {
        if (r.session.capture) |x| if (x.request) |req| return req.slot;
        return null;
    }

    fn snapshotSource(r: *const Render) ?[]const u8 {
        return r.preserved.snapshotSource(r.session.memory, r.presented, r.inFlightSlot());
    }

    const CaptureGuard = struct {
        render: *Render,
        protect: bool,

        fn onBeforeStart(ctx: *anyopaque, slot: u1) bool {
            const g: *const CaptureGuard = @ptrCast(@alignCast(ctx));
            return g.render.preserved.saveBeforeCapture(a, g.render.session.memory, g.render.presented, slot, g.protect);
        }
    };

    fn deinit(r: *Render) void {
        r.effects.deinit(a);
        r.preserved.deinit(a);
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
    transition: ?Transition = null,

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
        r.presented = slot;
        r.preserved.clear();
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

    fn clearTransition(o: *Output) void {
        if (o.transition) |*tr| {
            tr.deinit(a);
            o.transition = null;
        }
    }

    fn expireTransition(o: *Output, now_ns: u64) bool {
        return expireTransitionState(&o.transition, a, now_ns);
    }

    fn applyTransition(o: *Output, r: *Render, slot: u1, now_ns: u64) void {
        const tr = o.transition orelse return;
        const t = tr.progress(now_ns);
        if (t >= 1.0) {
            o.clearTransition();
            return;
        }
        const dst = r.session.memory.frame(slot);
        const dst_size = r.session.memory.size;
        blendFrames(dst, dst_size, tr.from, tr.size, dst, dst_size, t) catch {
            o.clearTransition();
        };
    }

    fn presentFrame(o: *Output, r: *Render, slot: u1, app: *const App, fade_ns: u64) !void {
        // The captured slot remains the Wayland buffer. Process the incoming
        // side only: the fade snapshot already contains the last visible FX.
        if (app.effects.enabled()) try r.effects.apply(a, r.session.memory.frame(slot), r.session.memory.size, app.effects, app.energy());
        if (o.transition != null) o.applyTransition(r, slot, fade_ns);
        try o.present(r, slot);
    }

    fn promote(o: *Output, crossfade: bool, app: *const App) !void {
        const transition_ms = app.transition_ms;
        const r = o.warm.?;
        const slot = r.session.first.?;
        const new_size = r.session.memory.size;
        var next_transition: ?Transition = null;
        if (crossfade and transition_ms > 0) {
            if (o.active) |prev| {
                const old_size = prev.session.memory.size;
                if (old_size.w == new_size.w and old_size.h == new_size.h) {
                    if (prev.snapshotSource()) |src| if (session.nonblack(src)) {
                        const reuse: ?[]u8 = if (o.transition) |tr| blk: {
                            o.transition = null;
                            break :blk tr.from;
                        } else null;
                        next_transition = Transition.init(a, reuse, src, new_size, transition_ms);
                    };
                }
            }
        }
        o.clearTransition();
        o.transition = next_transition;
        o.presentFrame(r, slot, app, 0) catch |err| {
            o.clearTransition();
            return err;
        };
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
        o.clearTransition();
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
    crossfade: bool,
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
    transition_ms: u16,
    effects: fx.Settings,
    beat_epoch: u64 = 0,
    audio_input: audio.Input = .{},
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
        app.audio_input.deinit();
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

    fn energy(app: *const App) f32 {
        if (app.opts.test_beat) return fx.testBeat(@as(f64, @floatFromInt(os.boottimeNs() -| app.beat_epoch)) / std.time.ns_per_s);
        if (app.beat_receiver) |*rx| return fx.clockBeat(rx, os.boottimeNs());
        return if (app.opts.audio) app.audio_input.energy() else 0;
    }

    fn outputSelected(app: *const App, o: Output) bool {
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

    fn setTransitionMs(app: *App, ms: u16) void {
        app.transition_ms = ms;
        if (ms == 0) {
            const now_ms = os.now();
            for (app.outputs.items) |o| {
                const had_transition = o.transition != null;
                o.clearTransition();
                if (o.active) |r| {
                    r.preserved.deinit(a);
                    if (had_transition and !r.session.stopped) r.session.due = @min(r.session.due, now_ms);
                }
            }
            return;
        }
        const now_ns = os.boottimeNs();
        const now_ms = os.now();
        for (app.outputs.items) |o| {
            if (o.transition) |*tr| {
                if (!tr.retune(ms, now_ns)) {
                    o.clearTransition();
                    if (o.active) |r| if (!r.session.stopped) {
                        r.session.due = @min(r.session.due, now_ms);
                    };
                }
            }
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
            if (!forced) try o.promote(false, app);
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
            const armed = app.opts.cycle_bars != null and any_selected and app.ready == true;
            if (try rx.pollCycle(&app.beat_cycler, armed, app.swap != null)) {
                if (app.swap == null) {
                    if (app.opts.filter.random(app.current)) |next| {
                        app.swap = .{
                            .hack = next,
                            .scale = app.scale,
                            .until = os.now() + session.warm_ms,
                            .control = false,
                            .crossfade = true,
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
                        .crossfade = true,
                    };
                }
            } else {
                app.cycle_at = null;
            }
        };

        var expire_ns: ?u64 = null;
        for (app.outputs.items) |o| {
            if (o.transition != null) {
                const ns = expire_ns orelse blk: {
                    const now = os.boottimeNs();
                    expire_ns = now;
                    break :blk now;
                };
                if (o.expireTransition(ns)) {
                    if (o.active) |r| if (!r.session.stopped) {
                        r.session.due = @min(r.session.due, os.now());
                    };
                }
            }
        }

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
                    const protect = shouldProtectPresented(app.transition_ms, o.transition != null);
                    if (!protect and r.preserved.bytes != null) r.preserved.deinit(a);
                    const capture_slot = if (o.frame == null) r.free(protect) else null;
                    var guard: Render.CaptureGuard = .{ .render = r, .protect = protect };
                    const result = r.session.tickGuarded(
                        capture_slot,
                        app.fps,
                        os.now(),
                        if (protect) .{ .ctx = &guard, .prepare = Render.CaptureGuard.onBeforeStart } else null,
                    );
                    if (result) |slot| {
                        if (slot) |s| {
                            try o.presentFrame(r, s, app, if (o.transition != null) os.boottimeNs() else 0);
                        }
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
                for (app.outputs.items) |o| if (app.outputSelected(o.*)) try o.promote(s.crossfade, app);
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
        // Anchor newly promoted transitions after synchronous retired-producer
        // teardown so SIGTERM wait time never consumes short fade durations.
        var anchor_ns: ?u64 = null;
        for (app.outputs.items) |o| {
            if (o.transition) |*tr| if (!tr.started) {
                const ns = anchor_ns orelse blk: {
                    const now = os.boottimeNs();
                    anchor_ns = now;
                    break :blk now;
                };
                tr.start(ns);
            };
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
                        app.swap = .{ .hack = hack, .scale = app.scale, .until = os.now() + session.warm_ms, .control = true, .crossfade = true };
                    },
                    .scale => |scale| {
                        @memcpy(app.seq[0..seq.len], seq);
                        app.seq_len = seq.len;
                        app.swap = .{ .hack = app.current, .scale = scale, .until = os.now() + session.warm_ms, .control = true, .crossfade = false };
                    },
                    .fps => |fps| {
                        app.setFps(fps);
                        try app.status.reply(seq, {});
                    },
                    .transition => |ms| {
                        app.setTransitionMs(ms);
                        try app.status.reply(seq, {});
                    },
                    .fx => |settings| {
                        app.effects = settings.applied(app.effects);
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
            if (try rx.nextDeadlineMs(app.beat_cycler, app.opts.cycle_bars != null and app.ready == true, app.swap != null, os.now())) |when| {
                session.sooner(&deadline, when);
            }
        }
        var poll_boottime_ns: ?u64 = null;
        const poll_now_ms = os.now();
        for (app.outputs.items) |o| {
            if (o.transition) |tr| {
                const ns = poll_boottime_ns orelse blk: {
                    const now = os.boottimeNs();
                    poll_boottime_ns = now;
                    break :blk now;
                };
                if (tr.remainingMs(ns)) |rem_ms| session.sooner(&deadline, poll_now_ms + rem_ms);
            }
            if (!app.outputSelected(o.*) or !o.configured) continue;
            const protect = shouldProtectPresented(app.transition_ms, o.transition != null);
            if (o.active) |r| try r.session.poll(&app.fds, &deadline, false, o.frame == null and r.free(protect) != null);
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
        .transition_ms = opts.transition_ms,
        .effects = opts.fx,
        .beat_epoch = if (opts.test_beat) os.boottimeNs() else 0,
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
    if (opts.audio) try app.audio_input.start(if (opts.audio_app != null) .app else if (opts.audio_source == .mic) .mic else .sink, opts.audio_app orelse "");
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

test "alpha-blend crossfade math covers t=0, t=0.5, t=1.0, in-place aliasing, and dimension mismatch guard" {
    const sz = try shm.Size.init(2, 1); // 8 bytes (2 pixels)
    const old_px = [8]u8{ 0, 100, 200, 255, 10, 50, 250, 255 };
    const new_px = [8]u8{ 255, 200, 100, 255, 30, 150, 50, 255 };
    var out: [8]u8 = undefined;

    // t = 0.0 (and negative clamping) preserves old frame exactly.
    try blendFrames(&out, sz, &old_px, sz, &new_px, sz, 0.0);
    try std.testing.expectEqualSlices(u8, &old_px, &out);
    try blendFrames(&out, sz, &old_px, sz, &new_px, sz, -0.25);
    try std.testing.expectEqualSlices(u8, &old_px, &out);

    // t = 0.5 produces exact rounded midpoints across all channels.
    try blendFrames(&out, sz, &old_px, sz, &new_px, sz, 0.5);
    try std.testing.expectEqualSlices(u8, &.{ 128, 150, 150, 255, 20, 100, 150, 255 }, &out);

    // t = 1.0 (and >1 / NaN clamping) produces new frame exactly.
    try blendFrames(&out, sz, &old_px, sz, &new_px, sz, 1.0);
    try std.testing.expectEqualSlices(u8, &new_px, &out);
    try blendFrames(&out, sz, &old_px, sz, &new_px, sz, 1.5);
    try std.testing.expectEqualSlices(u8, &new_px, &out);
    try blendFrames(&out, sz, &old_px, sz, &new_px, sz, std.math.nan(f64));
    try std.testing.expectEqualSlices(u8, &new_px, &out);

    // In-place blending (dst aliases new presentation slot) produces identical results.
    var inplace = new_px;
    try blendFrames(&inplace, sz, &old_px, sz, &inplace, sz, 0.5);
    try std.testing.expectEqualSlices(u8, &.{ 128, 150, 150, 255, 20, 100, 150, 255 }, &inplace);

    // Identical frames stay invariant for arbitrary t without rounding drift.
    for ([_]f64{ 0.01, 0.123, 0.333, 0.5, 0.75, 0.999 }) |t| {
        try blendFrames(&out, sz, &old_px, sz, &old_px, sz, t);
        try std.testing.expectEqualSlices(u8, &old_px, &out);
    }

    // Nonblack invariant: blending any two nonblack frames remains nonblack for every t in [0, 1].
    const dim_old = [8]u8{ 1, 0, 0, 0, 0, 0, 0, 0 };
    const dim_new = [8]u8{ 0, 0, 0, 0, 0, 1, 0, 0 };
    var step: usize = 0;
    while (step <= 100) : (step += 1) {
        const t = @as(f64, @floatFromInt(step)) / 100.0;
        try blendFrames(&out, sz, &dim_old, sz, &dim_new, sz, t);
        try std.testing.expect(session.nonblack(&out));
    }

    // Mismatched dimension guard rejects width/height/slice mismatches without writing dst.
    const other_w = try shm.Size.init(1, 2);
    const bigger = try shm.Size.init(2, 2);
    var big_buf: [16]u8 = @splat(99);
    const sentinel = [8]u8{ 7, 7, 7, 7, 7, 7, 7, 7 };
    out = sentinel;
    try std.testing.expectError(error.DimensionMismatch, blendFrames(&out, sz, &old_px, other_w, &new_px, sz, 0.5));
    try std.testing.expectEqualSlices(u8, &sentinel, &out);
    try std.testing.expectError(error.DimensionMismatch, blendFrames(&out, sz, &old_px, sz, &big_buf, bigger, 0.5));
    try std.testing.expectEqualSlices(u8, &sentinel, &out);
    try std.testing.expectError(error.DimensionMismatch, blendFrames(out[0..4], sz, &old_px, sz, &new_px, sz, 0.5));

    // Monotonic CLOCK_BOOTTIME progress calculation.
    const ms_ns = std.time.ns_per_ms;
    try std.testing.expectEqual(@as(f64, 1.0), transitionProgress(1000, 1000, 0));
    try std.testing.expectEqual(@as(f64, 0.0), transitionProgress(1000 * ms_ns, 1000 * ms_ns, 400));
    try std.testing.expectEqual(@as(f64, 0.0), transitionProgress(1000 * ms_ns, 900 * ms_ns, 400));
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), transitionProgress(1000 * ms_ns, 1200 * ms_ns, 400), 1e-12);
    try std.testing.expectEqual(@as(f64, 1.0), transitionProgress(1000 * ms_ns, 1400 * ms_ns, 400));
    try std.testing.expectEqual(@as(f64, 1.0), transitionProgress(1000 * ms_ns, 5000 * ms_ns, 400));
}

test "slot selection keeps slot-0 preference when transition_ms==0 and preserves last-presented frame on out-of-order release" {
    // When transition_ms == 0 and no transition is active (protect_presented = false),
    // chooseSlot strictly prefers slot 0 first, matching baseline zero-copy behavior.
    try std.testing.expectEqual(@as(?u1, 0), chooseSlot(.{ false, false }, null, false));
    try std.testing.expectEqual(@as(?u1, 0), chooseSlot(.{ false, false }, 0, false));
    try std.testing.expectEqual(@as(?u1, 0), chooseSlot(.{ false, false }, 1, false));
    try std.testing.expectEqual(@as(?u1, 1), chooseSlot(.{ true, false }, 0, false));
    try std.testing.expectEqual(@as(?u1, null), chooseSlot(.{ true, true }, 0, false));

    // When protecting the last-presented frame, chooseSlot prefers the opposite slot,
    // falling back to the presented slot only when the opposite slot is still held by Wayland.
    try std.testing.expectEqual(@as(?u1, 1), chooseSlot(.{ false, false }, 0, true));
    try std.testing.expectEqual(@as(?u1, 0), chooseSlot(.{ false, false }, 1, true));
    try std.testing.expectEqual(@as(?u1, 1), chooseSlot(.{ true, false }, 1, true));

    // Simulate out-of-order wl_buffer.release + promotion during an outstanding capture.
    const alloc = std.testing.allocator;
    const sz = try shm.Size.init(2, 1);
    const mem = try shm.Memory.init(sz);
    defer mem.deinit();
    var preserved: PreservedFrame = .{};
    defer preserved.deinit(alloc);

    const frame_1 = [8]u8{ 10, 20, 30, 255, 40, 50, 60, 255 };
    const frame_2 = [8]u8{ 110, 150, 210, 255, 220, 180, 90, 255 };
    const torn_capture = [8]u8{ 3, 3, 3, 0, 9, 9, 9, 0 };

    // Slot 0 presented frame_1, then slot 1 presented frame_2 (so slot 1 is last-presented).
    @memcpy(mem.frame(0), &frame_1);
    var presented: ?u1 = 0;
    preserved.clear();
    @memcpy(mem.frame(1), &frame_2);
    presented = 1;
    preserved.clear();

    // Out-of-order release: compositor keeps slot 0 busy (frame_1) and releases slot 1 first.
    const busy = [2]bool{ true, false };
    const capture_slot = chooseSlot(busy, presented, true).?;
    try std.testing.expectEqual(@as(u1, 1), capture_slot);

    // Save last-presented pixels before starting X11 capture into slot 1, then clobber slot 1
    // to simulate an in-flight XCB GetImage writing partial bytes.
    try std.testing.expect(preserved.saveBeforeCapture(alloc, mem, presented, capture_slot, true));
    @memcpy(mem.frame(1), &torn_capture);

    // Promotion occurs while capture on slot 1 is still outstanding: snapshot MUST equal frame_2
    // (the actual last-presented image), never rewinding to stale frame_1 in slot 0 or reading torn slot 1.
    const snap_src = preserved.snapshotSource(mem, presented, 1).?;
    try std.testing.expectEqualSlices(u8, &frame_2, snap_src);
    var tr = Transition.init(alloc, null, snap_src, sz, 400).?;
    defer tr.deinit(alloc);
    try std.testing.expectEqualSlices(u8, &frame_2, tr.from);

    // Once a new frame finishes and presents, preserved clears and steady-state reads memory.frame(presented) directly.
    const frame_3 = [8]u8{ 77, 88, 99, 255, 66, 55, 44, 255 };
    @memcpy(mem.frame(1), &frame_3);
    preserved.clear();
    try std.testing.expectEqualSlices(u8, &frame_3, preserved.snapshotSource(mem, presented, null).?);
}

test "transition expires in event loop without new frame callbacks and anchors after retired teardown" {
    const alloc = std.testing.allocator;
    const ms_ns = std.time.ns_per_ms;
    const sz = try shm.Size.init(1, 1);
    const pixels = [4]u8{ 12, 34, 56, 255 };

    var active_tr: ?Transition = Transition.init(alloc, null, &pixels, sz, 300).?;
    errdefer if (active_tr) |*tr| tr.deinit(alloc);

    // Simulate 180ms of synchronous retired-producer teardown before tr.start() is anchored.
    const t_promote: u64 = 1_000 * ms_ns;
    const t_after_teardown: u64 = 1_180 * ms_ns;
    try std.testing.expectEqual(@as(f64, 0.0), active_tr.?.progress(t_promote));
    try std.testing.expectEqual(@as(f64, 0.0), active_tr.?.progress(t_after_teardown));
    try std.testing.expect(!expireTransitionState(&active_tr, alloc, t_after_teardown));

    // Anchor after teardown: full 300ms fade budget remains intact.
    active_tr.?.start(t_after_teardown);
    try std.testing.expectEqual(@as(?i64, 300), active_tr.?.remainingMs(t_after_teardown));
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), active_tr.?.progress(t_after_teardown + 150 * ms_ns), 1e-12);
    try std.testing.expectEqual(@as(?i64, 150), active_tr.?.remainingMs(t_after_teardown + 150 * ms_ns));
    // Sub-millisecond remaining time rounds up to 1ms so poll wakes at/after expiry without busy-spinning.
    try std.testing.expectEqual(@as(?i64, 1), active_tr.?.remainingMs(t_after_teardown + 299 * ms_ns + 600_000));
    try std.testing.expect(!expireTransitionState(&active_tr, alloc, t_after_teardown + 299 * ms_ns));
    try std.testing.expect(active_tr != null);

    // Even with zero frame callbacks / presentations, event-loop expiry frees the snapshot at 300ms.
    try std.testing.expectEqual(@as(?i64, 0), active_tr.?.remainingMs(t_after_teardown + 300 * ms_ns));
    try std.testing.expect(expireTransitionState(&active_tr, alloc, t_after_teardown + 300 * ms_ns));
    try std.testing.expect(active_tr == null);
}

test "live TRANSITION duration changes preserve monotonic progress on both increase and decrease" {
    const alloc = std.testing.allocator;
    const ms_ns = std.time.ns_per_ms;
    const sz = try shm.Size.init(1, 1);
    const pixels = [4]u8{ 200, 100, 50, 255 };

    // Use a small start timestamp (100ms) to verify zero timestamp-underflow rewind when stretching duration.
    var tr = Transition.init(alloc, null, &pixels, sz, 400).?;
    defer tr.deinit(alloc);
    tr.start(100 * ms_ns);

    // At +200ms (t = 300ms), 400ms fade is at 0.50.
    const t1: u64 = 300 * ms_ns;
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), tr.progress(t1), 1e-12);

    // Increase duration mid-fade (400ms -> 1000ms): progress stays 0.50 (never rewinds to 0.20)
    // and advances remaining 0.50 over 500ms.
    try std.testing.expect(tr.retune(1000, t1));
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), tr.progress(t1), 1e-12);
    try std.testing.expectEqual(@as(?i64, 500), tr.remainingMs(t1));
    const t2: u64 = 550 * ms_ns; // +250ms at 1/1000ms rate -> 0.75
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), tr.progress(t2), 1e-12);

    // Decrease duration mid-fade (1000ms -> 200ms): progress stays 0.75 (never jumps or rewinds)
    // and finishes remaining 0.25 over 50ms.
    try std.testing.expect(tr.retune(200, t2));
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), tr.progress(t2), 1e-12);
    try std.testing.expectEqual(@as(?i64, 50), tr.remainingMs(t2));
    try std.testing.expectApproxEqAbs(@as(f64, 0.875), tr.progress(t2 + 25 * ms_ns), 1e-12);
    try std.testing.expectEqual(@as(f64, 1.0), tr.progress(t2 + 50 * ms_ns));

    // Retuning to 0 mid-fade cancels immediately.
    var tr_cancel = Transition.init(alloc, null, &pixels, sz, 800).?;
    defer tr_cancel.deinit(alloc);
    tr_cancel.start(1_000 * ms_ns);
    try std.testing.expect(!tr_cancel.retune(0, 1_200 * ms_ns));
}

test "disabled transition_ms==0 never enables protection during swap warmup and single-timestamp capture decision never skips preservation" {
    const alloc = std.testing.allocator;
    const sz = try shm.Size.init(2, 1);
    const mem = try shm.Memory.init(sz);
    defer mem.deinit();
    var preserved: PreservedFrame = .{};
    defer preserved.deinit(alloc);

    const frame_0 = [8]u8{ 21, 42, 63, 255, 84, 105, 126, 255 };
    const frame_1 = [8]u8{ 200, 190, 180, 255, 170, 160, 150, 255 };
    @memcpy(mem.frame(0), &frame_0);
    @memcpy(mem.frame(1), &frame_1);

    // 1. Even while a hack swap is warming, transition_ms == 0 with no active fade
    // keeps protect = false, preserves slot-0 preference, and never allocates a backup snapshot.
    const disabled_protect = shouldProtectPresented(0, false);
    try std.testing.expect(!disabled_protect);
    try std.testing.expectEqual(@as(?u1, 0), chooseSlot(.{ false, false }, 0, disabled_protect));
    try std.testing.expect(preserved.saveBeforeCapture(alloc, mem, 0, 0, disabled_protect));
    try std.testing.expect(preserved.bytes == null and !preserved.valid);

    // Protection activates strictly when transition_ms > 0 or an existing fade is still active.
    try std.testing.expect(shouldProtectPresented(400, false));
    try std.testing.expect(shouldProtectPresented(0, true));

    // 2. Single-timestamp capture decision (session.readyCaptureSlot + BeforeStart hook):
    // preservation runs from the exact same deadline check that starts capture, so
    // clock advancement between checks cannot start capture without preserving presented.
    const enabled_protect = shouldProtectPresented(400, false);
    const free_slot = chooseSlot(.{ true, false }, 1, enabled_protect); // out-of-order release -> slot 1 (presented)
    try std.testing.expectEqual(@as(?u1, 1), free_slot);

    const due_ms: i64 = 1_000;
    // Before deadline (now = 999) or while a request is already in flight: no capture and no allocation.
    try std.testing.expectEqual(@as(?u1, null), session.readyCaptureSlot(false, free_slot, 999, due_ms));
    try std.testing.expectEqual(@as(?u1, null), session.readyCaptureSlot(true, free_slot, 1_000, due_ms));
    try std.testing.expect(preserved.bytes == null and !preserved.valid);

    // At deadline (now = 1000): the single readyCaptureSlot decision triggers both preservation and capture together.
    const start_slot = session.readyCaptureSlot(false, free_slot, 1_000, due_ms).?;
    try std.testing.expectEqual(@as(u1, 1), start_slot);
    try std.testing.expect(preserved.saveBeforeCapture(alloc, mem, 1, start_slot, enabled_protect));
    try std.testing.expect(preserved.valid);
    @memcpy(mem.frame(1), &([8]u8{ 0, 0, 0, 0, 0, 0, 0, 0 }));
    try std.testing.expectEqualSlices(u8, &frame_1, preserved.snapshotSource(mem, 1, 1).?);
}
