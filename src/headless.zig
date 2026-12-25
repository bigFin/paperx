// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const os = @import("os.zig");
const c = os.c;
const session = @import("session.zig");
const supervisor = @import("supervisor.zig");
const Options = @import("cli.zig").Options;
const beat_clock = @import("beat_clock.zig");
const fx = @import("fx.zig");
const stdout_poll: c.struct_pollfd = .{ .fd = 1, .events = 0, .revents = 0 };
const stdout_errors = c.POLLERR | c.POLLHUP | c.POLLNVAL;

fn stdoutGone() bool {
    var fd = stdout_poll;
    return c.poll(&fd, 1, 0) > 0 and fd.revents & stdout_errors != 0;
}

fn send(bytes: []const u8) !bool {
    var remaining = bytes;
    while (remaining.len != 0 and !os.stopping()) {
        const n = c.write(1, remaining.ptr, remaining.len);
        if (n > 0) {
            remaining = remaining[@intCast(n)..];
        } else if (n == 0) return error.WriteZero else switch (c.__errno_location().*) {
            c.EINTR => continue,
            c.EPIPE => return false,
            c.EAGAIN => {
                var fd: c.struct_pollfd = .{ .fd = 1, .events = c.POLLOUT, .revents = 0 };
                _ = c.poll(&fd, 1, 50);
            },
            else => return error.StreamWrite,
        }
    }
    return !os.stopping();
}

pub fn run(o: Options) !void {
    const streaming = o.streamsFrames();
    const render = o.mode == .render;
    const size = o.size.?;
    // An already-closed reader should not start an X server, even in raw mode.
    if (streaming and (os.stopping() or stdoutGone())) return;
    var receiver = if (o.beat_clock) |port| try beat_clock.Receiver.init(port) else null;
    defer if (receiver) |rx| rx.deinit();
    var cycler: beat_clock.Cycler = .{};
    var effects: fx.Processor = .{};
    defer effects.deinit(os.alloc);
    if (streaming and !o.raw_rgba) {
        var header: [80]u8 = undefined;
        if (!try send(try std.fmt.bufPrint(&header, "paperx-live/1 {d} {d} rgba8\n", .{ size.w, size.h }))) return;
    }
    var s = try session.Session.init(size, o.hack);
    defer s.deinit();
    const pixels = try os.alloc.alloc(u8, size.frame);
    defer os.alloc.free(pixels);
    while (!os.stopping() and !try s.warm(o.fps)) {
        supervisor.collect();
        if (streaming and stdoutGone()) return;
        os.pause(3);
    }
    var fds: std.ArrayList(c.struct_pollfd) = .empty;
    defer fds.deinit(os.alloc);
    var count: u32 = 0;
    var epoch = os.now();
    while (!os.stopping()) {
        supervisor.collect();
        if (receiver) |*rx| _ = try rx.pollCycle(&cycler, false, false);
        const slot = s.first orelse (try s.tick(0, o.fps) orelse {
            if (render) {
                fds.clearRetainingCapacity();
                try fds.append(os.alloc, stdout_poll);
                try session.watch(&fds, os.signal_fd);
                if (receiver) |rx| try session.watch(&fds, rx.fd);
                var deadline: ?i64 = null;
                try s.poll(&fds, &deadline, false, true);
                const timeout: c_int = if (receiver != null and receiver.?.catching_up) 0 else @intCast(@max(0, deadline.? - os.now()));
                _ = c.poll(fds.items.ptr, fds.items.len, timeout);
                if (fds.items[0].revents & stdout_errors != 0) return;
            } else os.pause(3);
            continue;
        });
        s.first = null;
        const frame = s.memory.frame(slot);
        const keep = streaming or session.nonblack(frame);
        if (keep and o.fx.enabled()) {
            const energy = if (o.test_beat) fx.testBeat(@as(f64, @floatFromInt(count)) / @as(f64, @floatFromInt(o.fps))) else if (receiver) |*rx| fx.clockBeat(rx, os.boottimeNs()) else 0;
            try effects.apply(os.alloc, frame, size, o.fx, energy);
        }
        if (streaming) {
            session.rgba(pixels, frame);
            if (!try send(pixels)) return;
        } else if (keep) {
            // A blink or fade on the final frame should not turn a successful
            // still export into an empty image. The warm frame is nonblack.
            session.rgba(pixels, frame);
        }
        count +%= 1;
        if (o.frames) |limit| {
            if (count == limit) {
                if (!streaming and !os.stopping()) {
                    var image: c.png_image = std.mem.zeroes(c.png_image);
                    image.version = c.PNG_IMAGE_VERSION;
                    image.width = size.w;
                    image.height = size.h;
                    image.format = c.PNG_FORMAT_RGBA;
                    defer c.png_image_free(&image);
                    if (c.png_image_write_to_file(&image, o.path.?.ptr, 0, pixels.ptr, 0, null) == 0) {
                        std.log.err("libpng: {s}", .{std.mem.sliceTo(&image.message, 0)});
                        return error.PngWrite;
                    }
                }
                return;
            }
            if (render) {
                // Use a fixed clock rather than rounding every interval up.
                // If capture or stdout backpressure costs a whole interval,
                // reset the clock rather than trying to catch up in a burst.
                const next = @divFloor(@as(i64, count) * 1000, o.fps);
                const now = os.now();
                if (epoch + next <= now) epoch = now - @divFloor((@as(i64, count) - 1) * 1000, o.fps);
                s.due = epoch + next;
            }
        }
    }
}
