// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const os = @import("os.zig");
const c = os.c;
const session = @import("session.zig");
const supervisor = @import("supervisor.zig");
const Options = @import("cli.zig").Options;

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
            else => return error.PreviewWrite,
        }
    }
    return !os.stopping();
}

pub fn run(o: Options) !void {
    const preview = o.mode == .preview;
    const size = o.size.?;
    // Emit the header before starting any children, so an already-closed
    // preview reader doesn't start an X server.
    if (preview) {
        try os.nonblock(1);
        var header: [80]u8 = undefined;
        if (!try send(try std.fmt.bufPrint(&header, "paperx-live/1 {d} {d} rgba8\n", .{ size.w, size.h }))) return;
    }
    var s = try session.Session.init(size, o.hack);
    defer s.deinit();
    const pixels = try os.alloc.alloc(u8, size.frame);
    defer os.alloc.free(pixels);
    while (!os.stopping() and !try s.warm(o.fps)) {
        supervisor.collect();
        if (preview) {
            var fd: c.struct_pollfd = .{ .fd = 1, .events = 0, .revents = 0 };
            if (c.poll(&fd, 1, 0) > 0 and fd.revents & (c.POLLERR | c.POLLHUP) != 0) return;
        }
        os.pause(3);
    }
    var count: u32 = 0;
    while (!os.stopping()) {
        supervisor.collect();
        const slot = s.first orelse (try s.tick(0, o.fps) orelse {
            os.pause(3);
            continue;
        });
        s.first = null;
        if (preview) {
            session.rgba(pixels, s.memory.frame(slot));
            if (!try send(pixels)) return;
        } else if (session.nonblack(s.memory.frame(slot))) {
            // A blink or fade on the final frame should not turn a successful
            // still export into an empty image. The warm frame is nonblack.
            session.rgba(pixels, s.memory.frame(slot));
        }
        if (o.frames) |limit| {
            count += 1;
            if (count == limit) {
                if (!preview and !os.stopping()) {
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
        }
    }
}
