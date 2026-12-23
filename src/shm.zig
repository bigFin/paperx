// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const c = @import("os.zig").c;
const posix = std.posix;

pub const Size = struct {
    w: u16,
    h: u16,
    stride: u32,
    frame: u32,
    total: u32,

    pub fn init(w: u32, h: u32) !Size {
        if (w == 0 or h == 0 or w > 8192 or h > 8192) return error.InvalidDimensions;
        const stride = try std.math.mul(u32, w, 4);
        const frame = try std.math.mul(u32, stride, h);
        const total = try std.math.mul(u32, frame, 2);
        if (total > std.math.maxInt(i32)) return error.InvalidDimensions;
        return .{ .w = @intCast(w), .h = @intCast(h), .stride = stride, .frame = frame, .total = total };
    }
};

pub const Memory = struct {
    fd: c_int,
    data: []align(std.heap.page_size_min) u8,
    size: Size,

    pub fn init(size: Size) !Memory {
        const fd = c.memfd_create("paperx-frames", c.MFD_CLOEXEC | c.MFD_ALLOW_SEALING);
        if (fd < 0) return error.Memfd;
        errdefer posix.close(fd);
        if (c.ftruncate(fd, size.total) != 0) return error.ShmSize;
        if (c.fcntl(fd, c.F_ADD_SEALS, @as(c_int, c.F_SEAL_SHRINK | c.F_SEAL_GROW | c.F_SEAL_SEAL)) < 0) return error.ShmSeal;
        const data = try posix.mmap(null, size.total, posix.PROT.READ | posix.PROT.WRITE, .{ .TYPE = .SHARED }, fd, 0);
        return .{ .fd = fd, .data = data, .size = size };
    }
    pub fn offset(m: Memory, slot: u1) u32 {
        return @as(u32, slot) * m.size.frame;
    }
    pub fn frame(m: Memory, slot: u1) []u8 {
        return m.data[m.offset(slot)..][0..m.size.frame];
    }
    pub fn deinit(m: Memory) void {
        posix.munmap(m.data);
        posix.close(m.fd);
    }
};

test "double buffered dimensions are bounded and exact" {
    const size = try Size.init(384, 216);
    try std.testing.expectEqual(@as(u32, 1536), size.stride);
    try std.testing.expectEqual(@as(u32, 331776), size.frame);
    try std.testing.expectEqual(@as(u32, 663552), size.total);
    try std.testing.expectError(error.InvalidDimensions, Size.init(0, 1));
    try std.testing.expectError(error.InvalidDimensions, Size.init(8193, 1));
    try std.testing.expectError(error.InvalidDimensions, Size.init(std.math.maxInt(u32), std.math.maxInt(u32)));
}
