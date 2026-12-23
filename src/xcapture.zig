// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const os = @import("os.zig");
const supervisor = @import("supervisor.zig");
const shm = @import("shm.zig");
const posix = std.posix;
const c = os.c;

pub const Capture = struct {
    conn: *c.xcb_connection_t,
    root: c.xcb_window_t,
    segment: ?c.xcb_shm_seg_t,
    request: ?struct { seq: c_uint, slot: u1, until: i64 } = null,

    fn init(fd: c_int, cookie: *[16]u8, memory: shm.Memory) !Capture {
        var name = supervisor.auth_name.*;
        var auth: c.xcb_auth_info_t = .{
            .namelen = name.len,
            .name = @ptrCast(&name),
            .datalen = cookie.len,
            .data = @ptrCast(cookie),
        };
        const x = c.xcb_connect_to_fd(fd, &auth) orelse return error.XConnection;
        errdefer c.xcb_disconnect(x);
        if (c.xcb_connection_has_error(x) != 0) return error.XConnection;
        const setup = c.xcb_get_setup(x);
        const screen = c.xcb_setup_roots_iterator(setup);
        if (screen.rem != 1 or setup.*.image_byte_order != c.XCB_IMAGE_ORDER_LSB_FIRST) return error.UnsupportedPixelFormat;
        if (screen.data.*.root_depth != 24 or screen.data.*.width_in_pixels != memory.size.w or screen.data.*.height_in_pixels != memory.size.h) return error.UnsupportedPixelFormat;
        var formats = c.xcb_setup_pixmap_formats_iterator(setup);
        var format_ok = false;
        while (formats.rem != 0) : (c.xcb_format_next(&formats)) {
            const f = formats.data.*;
            if (f.depth == 24 and f.bits_per_pixel == 32 and f.scanline_pad == 32) format_ok = true;
        }
        var depths = c.xcb_screen_allowed_depths_iterator(screen.data);
        var visual_ok = false;
        while (depths.rem != 0) : (c.xcb_depth_next(&depths)) {
            if (depths.data.*.depth != 24) continue;
            var visuals = c.xcb_depth_visuals_iterator(depths.data);
            while (visuals.rem != 0) : (c.xcb_visualtype_next(&visuals)) {
                const v = visuals.data.*;
                if (v.visual_id == screen.data.*.root_visual and v._class == c.XCB_VISUAL_CLASS_TRUE_COLOR and v.red_mask == 0xff0000 and v.green_mask == 0xff00 and v.blue_mask == 0xff) visual_ok = true;
            }
        }
        if (!format_ok or !visual_ok) return error.UnsupportedPixelFormat;
        var result: Capture = .{ .conn = x, .root = screen.data.*.root, .segment = null };
        const extension = c.xcb_get_extension_data(x, &c.xcb_shm_id);
        if (extension != null and extension.*.present != 0) {
            const reply = c.xcb_shm_query_version_reply(x, c.xcb_shm_query_version(x), null);
            defer c.free(reply);
            if (reply != null and (reply.*.major_version > 1 or (reply.*.major_version == 1 and reply.*.minor_version >= 2))) {
                const segment = c.xcb_generate_id(x);
                // libxcb takes ownership of the transmitted descriptor.
                const shm_fd = try posix.dup(memory.fd);
                const err = c.xcb_request_check(x, c.xcb_shm_attach_fd_checked(x, segment, shm_fd, 0));
                defer c.free(err);
                if (err == null and c.xcb_connection_has_error(x) == 0) result.segment = segment;
            }
        }
        if (c.xcb_connection_has_error(x) != 0) return error.XConnection;
        return result;
    }

    pub fn start(x: *Capture, m: shm.Memory, slot: u1) !void {
        std.debug.assert(x.request == null);
        const seq = if (x.segment) |seg|
            c.xcb_shm_get_image(x.conn, x.root, 0, 0, m.size.w, m.size.h, 0xffffff, c.XCB_IMAGE_FORMAT_Z_PIXMAP, seg, m.offset(slot)).sequence
        else
            c.xcb_get_image(x.conn, c.XCB_IMAGE_FORMAT_Z_PIXMAP, x.root, 0, 0, m.size.w, m.size.h, 0xffffff).sequence;
        if (c.xcb_flush(x.conn) <= 0) return error.XCapture;
        x.request = .{ .seq = seq, .slot = slot, .until = os.now() + 1500 };
    }

    pub fn finish(x: *Capture, m: shm.Memory) !?u1 {
        const req = x.request orelse return null;
        var data: ?*anyopaque = null;
        var err: [*c]c.xcb_generic_error_t = null;
        if (c.xcb_poll_for_reply(x.conn, req.seq, &data, &err) == 0) {
            if (c.xcb_connection_has_error(x.conn) != 0) return error.XCapture;
            if (os.now() >= req.until) return error.CaptureTimeout;
            return null;
        }
        defer c.free(data);
        defer c.free(err);
        x.request = null;
        if (err != null or data == null) return error.XCapture;
        if (x.segment != null) {
            const reply: *const c.xcb_shm_get_image_reply_t = @ptrCast(@alignCast(data.?));
            if (reply.depth != 24 or reply.size != m.size.frame) return error.XCapture;
        } else {
            const reply: *const c.xcb_get_image_reply_t = @ptrCast(@alignCast(data.?));
            if (reply.depth != 24 or c.xcb_get_image_data_length(reply) != m.size.frame) return error.XCapture;
            @memcpy(m.frame(req.slot), c.xcb_get_image_data(reply)[0..m.size.frame]);
        }
        return req.slot;
    }

    pub fn deinit(x: Capture) void {
        // Disconnect releases the segment server-side without waiting for a
        // final write or reply from a wedged producer.
        c.xcb_disconnect(x.conn);
    }
};

/// libxcb's handshake and extension discovery are synchronous. The worker
/// owns one end of the local connection; shutdown on a duplicate wakes it
/// even if Xvfb never reads or replies. Only the event loop spawns children.
pub const Setup = struct {
    socket: c_int,
    cancel_socket: c_int,
    event: c_int,
    cookie: [16]u8,
    memory: shm.Memory,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!Capture = error.XConnection,

    fn connect(server: *const supervisor.Server, abstract: bool) !c_int {
        const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC | c.SOCK_NONBLOCK, 0);
        if (fd < 0) return error.XConnection;
        errdefer posix.close(fd);
        var addr = std.mem.zeroes(c.struct_sockaddr_un);
        addr.sun_family = c.AF_UNIX;
        const start_at: usize = if (abstract) 1 else 0;
        const path = try std.fmt.bufPrint(addr.sun_path[start_at..], "/tmp/.X11-unix/X{s}", .{server.number[0..server.len]});
        const len = @offsetOf(c.struct_sockaddr_un, "sun_path") + path.len + 1;
        if (c.connect(fd, .{ .__sockaddr_un__ = &addr }, @intCast(len)) != 0) return error.XConnection;
        // A different local process must not receive this server's cookie,
        // even if it managed to occupy one of the X11 socket addresses.
        var peer: c.struct_ucred = undefined;
        var peer_len: c.socklen_t = @sizeOf(c.struct_ucred);
        if (c.getsockopt(fd, c.SOL_SOCKET, c.SO_PEERCRED, &peer, &peer_len) != 0 or
            peer_len != @sizeOf(c.struct_ucred) or peer.pid != server.pid or peer.uid != c.geteuid()) return error.XConnection;
        return fd;
    }

    pub fn start(server: *const supervisor.Server, memory: shm.Memory) !*Setup {
        const fd = connect(server, true) catch try connect(server, false);
        errdefer posix.close(fd);
        const cancel = c.fcntl(fd, c.F_DUPFD_CLOEXEC, @as(c_int, 3));
        if (cancel < 0) return error.XConnection;
        errdefer posix.close(cancel);
        const event = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
        if (event < 0) return error.SetupEvent;
        errdefer posix.close(event);
        const s = try os.alloc.create(Setup);
        errdefer os.alloc.destroy(s);
        s.* = .{ .socket = fd, .cancel_socket = cancel, .event = event, .cookie = server.cookie, .memory = memory };
        s.thread = try std.Thread.spawn(.{}, run, .{s});
        return s;
    }

    fn run(s: *Setup) void {
        s.result = Capture.init(s.socket, &s.cookie, s.memory);
        s.done.store(true, .release);
        const one: u64 = 1;
        while (c.write(s.event, &one, @sizeOf(u64)) < 0 and c.__errno_location().* == c.EINTR) {}
    }

    pub fn end(s: *Setup, cancel: bool) anyerror!Capture {
        if (cancel) _ = c.shutdown(s.cancel_socket, c.SHUT_RDWR);
        s.thread.join();
        const result = s.result;
        posix.close(s.cancel_socket);
        posix.close(s.event);
        os.alloc.destroy(s);
        return result;
    }
};

test "shutting down the setup socket wakes a worker waiting for X11 authentication" {
    var sockets: [2]c_int = undefined;
    try std.testing.expect(c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC | c.SOCK_NONBLOCK, 0, &sockets) == 0);
    defer posix.close(sockets[1]);
    const memory = try shm.Memory.init(try shm.Size.init(64, 64));
    defer memory.deinit();
    const cancel = try posix.dup(sockets[0]);
    const event = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
    try std.testing.expect(event >= 0);
    const s = try os.alloc.create(Setup);
    s.* = .{ .socket = sockets[0], .cancel_socket = cancel, .event = event, .cookie = @splat(42), .memory = memory };
    s.thread = try std.Thread.spawn(.{}, Setup.run, .{s});
    var peer: c.struct_pollfd = .{ .fd = sockets[1], .events = c.POLLIN, .revents = 0 };
    const request_sent = c.poll(&peer, 1, 1000) == 1 and peer.revents & c.POLLIN != 0;
    const canceled = s.end(true);
    try std.testing.expect(request_sent);
    try std.testing.expectError(error.XConnection, canceled);
}
