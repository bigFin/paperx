// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const posix = std.posix;
pub const c = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("errno.h");
    @cInclude("fcntl.h");
    @cInclude("poll.h");
    @cInclude("signal.h");
    @cInclude("stdlib.h");
    @cInclude("sys/eventfd.h");
    @cInclude("sys/mman.h");
    @cInclude("sys/prctl.h");
    @cInclude("sys/random.h");
    @cInclude("sys/socket.h");
    @cInclude("sys/stat.h");
    @cInclude("sys/syscall.h");
    @cInclude("sys/un.h");
    @cInclude("sys/wait.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
    @cInclude("xcb/xcb.h");
    @cInclude("xcb/shm.h");
    @cInclude("xcb/xcbext.h");
    @cInclude("png.h");
});
pub const alloc = std.heap.c_allocator;
var stopped: std.atomic.Value(c.sig_atomic_t) = .init(0);
var child_changed: std.atomic.Value(bool) = .init(false);
pub var signal_fd: c_int = -1;

fn signalWake(sig: i32) callconv(.c) void {
    if (sig == c.SIGCHLD) child_changed.store(true, .monotonic) else stopped.store(1, .monotonic);
    if (signal_fd >= 0) {
        const saved = c.__errno_location().*;
        const one: u64 = 1;
        _ = c.write(signal_fd, &one, @sizeOf(u64));
        c.__errno_location().* = saved;
    }
}

pub fn stopping() bool {
    return stopped.load(.monotonic) != 0;
}

pub fn initSignals(streaming: bool) !void {
    signal_fd = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
    if (signal_fd < 0) return error.SignalFd;
    posix.sigaction(posix.SIG.INT, &.{ .handler = .{ .handler = signalWake }, .mask = posix.sigemptyset(), .flags = 0 }, null);
    posix.sigaction(posix.SIG.TERM, &.{ .handler = .{ .handler = signalWake }, .mask = posix.sigemptyset(), .flags = 0 }, null);
    posix.sigaction(posix.SIG.PIPE, &.{ .handler = .{ .handler = if (streaming) signalWake else posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 }, null);
    posix.sigaction(posix.SIG.CHLD, &.{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 }, null);
    var mask = posix.sigemptyset();
    posix.sigprocmask(posix.SIG.SETMASK, &mask, null);
}

pub fn watchChildren() void {
    posix.sigaction(posix.SIG.CHLD, &.{ .handler = .{ .handler = signalWake }, .mask = posix.sigemptyset(), .flags = c.SA_NOCLDSTOP }, null);
}

pub fn childWake() bool {
    var count: u64 = undefined;
    _ = c.read(signal_fd, &count, @sizeOf(u64));
    return child_changed.swap(false, .monotonic);
}

pub fn now() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

pub fn boottimeNs() u64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_BOOTTIME, &ts);
    return @as(u64, @intCast(@max(0, ts.tv_sec))) * std.time.ns_per_s + @as(u64, @intCast(@max(0, ts.tv_nsec)));
}

pub fn pause(ms: i32) void {
    _ = c.poll(null, 0, ms);
}

pub fn nonblock(fd: c_int) !void {
    _ = try nonblockSave(fd);
}

pub fn nonblockSave(fd: c_int) !c_int {
    const flags = c.fcntl(fd, c.F_GETFL);
    if (flags < 0) return error.InvalidFd;
    if (flags & c.O_NONBLOCK == 0) try setStatusFlags(fd, flags | c.O_NONBLOCK);
    return flags;
}

pub fn setStatusFlags(fd: c_int, flags: c_int) !void {
    while (c.fcntl(fd, c.F_SETFL, flags) < 0) {
        if (c.__errno_location().* != c.EINTR) return error.InvalidFd;
    }
}

pub fn all(fd: c_int, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = try posix.write(fd, rest);
        if (n == 0) return error.WriteZero;
        rest = rest[n..];
    }
}
