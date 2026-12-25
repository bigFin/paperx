// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const os = @import("os.zig");
const catalog = @import("catalog.zig");
const Server = @import("supervisor.zig").Server;
const Capture = @import("xcapture.zig").Capture;
const Setup = @import("xcapture.zig").Setup;
const shm = @import("shm.zig");
const c = os.c;
pub const warm_ms = 7000;

pub const BeforeStart = struct {
    ctx: *anyopaque,
    prepare: *const fn (ctx: *anyopaque, slot: u1) bool,
};

pub fn readyCaptureSlot(has_request: bool, free: ?u1, now_ms: i64, due_ms: i64) ?u1 {
    if (!has_request and free != null and now_ms >= due_ms) return free;
    return null;
}

pub fn frameInterval(fps: u8) i64 {
    return @divFloor(999 + @as(i64, fps), @as(i64, fps));
}

pub fn sooner(deadline: *?i64, time: i64) void {
    deadline.* = if (deadline.*) |old| @min(old, time) else time;
}

pub fn watch(fds: *std.ArrayList(c.struct_pollfd), fd: c_int) !void {
    if (fd >= 0) try fds.append(os.alloc, .{ .fd = fd, .events = c.POLLIN, .revents = 0 });
}

pub const Session = struct {
    server: Server,
    memory: shm.Memory,
    capture: ?Capture = null,
    setup: ?*Setup = null,
    setup_until: i64 = 0,
    stopped: bool = false,
    hack: *const catalog.Hack,
    first: ?u1 = null,
    due: i64 = 0,

    pub fn init(size: shm.Size, hack: *const catalog.Hack) !Session {
        const memory = try shm.Memory.init(size);
        errdefer memory.deinit();
        return .{ .server = try Server.start(size.w, size.h), .memory = memory, .hack = hack };
    }

    pub fn deinit(s: *Session) void {
        s.stop();
        s.memory.deinit();
    }

    pub fn stop(s: *Session) void {
        if (s.stopped) return;
        s.stopped = true;
        if (s.setup) |pending| {
            if (pending.end(true)) |x| x.deinit() else |_| {}
            s.setup = null;
        }
        s.server.stopHack();
        if (s.capture) |x| x.deinit();
        s.capture = null;
        s.server.deinit();
    }

    pub fn warm(s: *Session, fps: u8) !bool {
        if (s.first != null) return true;
        if (os.now() >= s.server.since + warm_ms) return error.WarmupTimeout;
        try s.server.check();
        if (!try s.server.ready()) return false;
        if (s.capture == null) {
            if (s.setup == null) {
                s.setup = try Setup.start(&s.server, s.memory);
                s.setup_until = os.now() + 1500;
            }
            const pending = s.setup.?;
            if (!pending.done.load(.acquire)) {
                if (os.now() >= s.setup_until) return error.XSetupTimeout;
                return false;
            }
            s.setup = null;
            s.capture = try pending.end(false);
            if (s.capture.?.segment == null) std.log.warn("MIT-SHM FD capture unavailable; using GetImage", .{});
            try s.server.runHack(s.hack);
        }
        if (try s.tick(0, fps)) |slot| {
            if (nonblack(s.memory.frame(slot))) {
                s.first = slot;
                return true;
            }
        }
        return false;
    }

    pub fn poll(s: *const Session, fds: *std.ArrayList(c.struct_pollfd), deadline: *?i64, warming: bool, can_capture: bool) !void {
        if (s.stopped) return;
        try watch(fds, s.server.xvfb_watch);
        try watch(fds, s.server.hack_watch);
        if (warming and s.first != null) return;
        if (warming) sooner(deadline, s.server.since + warm_ms);
        if (s.server.fd >= 0) {
            try watch(fds, s.server.fd);
            sooner(deadline, s.server.since + @as(i64, 3500));
        } else if (s.setup) |pending| {
            try watch(fds, pending.event);
            sooner(deadline, s.setup_until);
        } else if (s.capture) |x| {
            if (x.request) |req| {
                try watch(fds, c.xcb_get_file_descriptor(x.conn));
                sooner(deadline, req.until);
            } else if (can_capture) sooner(deadline, s.due);
        }
    }

    pub fn tick(s: *Session, free: ?u1, fps: u8) !?u1 {
        return s.tickGuarded(free, fps, os.now(), null);
    }

    pub fn tickGuarded(s: *Session, free: ?u1, fps: u8, now_ms: i64, hook: ?BeforeStart) !?u1 {
        try s.server.check();
        const x = &s.capture.?;
        if (x.request != null) return x.finish(s.memory);
        if (readyCaptureSlot(false, free, now_ms, s.due)) |slot| {
            if (hook) |h| if (!h.prepare(h.ctx, slot)) return null;
            try x.start(s.memory, slot);
            s.due = os.now() + frameInterval(fps);
        }
        return null;
    }
};

pub fn nonblack(bgrx: []const u8) bool {
    var i: usize = 0;
    while (i < bgrx.len) : (i += 4) {
        if ((bgrx[i] | bgrx[i + 1] | bgrx[i + 2]) != 0) return true;
    }
    return false;
}

pub fn rgba(dst: []u8, src: []const u8) void {
    var i: usize = 0;
    while (i < src.len) : (i += 4) {
        dst[i..][0..4].* = .{ src[i + 2], src[i + 1], src[i], 255 };
    }
}

test "warm-up ignores X padding and preview uses opaque RGBA" {
    try std.testing.expect(!nonblack(&.{ 0, 0, 0, 255 }));
    try std.testing.expect(nonblack(&.{ 3, 2, 1, 0 }));
    var out: [8]u8 = undefined;
    rgba(&out, &.{ 3, 2, 1, 0, 33, 22, 11, 99 });
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255, 11, 22, 33, 255 }, &out);
}
