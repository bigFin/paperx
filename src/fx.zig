// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const Size = @import("shm.zig").Size;
const Receiver = @import("beat_clock.zig").Receiver;

pub const Settings = struct {
    pulse: f32 = 0,
    glow: f32 = 0,
    vignette: f32 = 0,

    pub fn enabled(s: Settings) bool {
        return s.pulse != 0 or s.glow != 0 or s.vignette != 0;
    }
};

pub fn parseAmount(value: []const u8) !f32 {
    if (value.len == 0) return error.InvalidNumber;
    for (value) |ch| if (!std.ascii.isDigit(ch) and ch != '.') return error.InvalidNumber;
    const amount = std.fmt.parseFloat(f32, value) catch return error.InvalidNumber;
    // Check the decimal as written too, since 1.0000000001 can round to 1.
    const dot = std.mem.indexOfScalar(u8, value, '.') orelse value.len;
    const integer = std.mem.trimStart(u8, value[0..dot], "0");
    if (integer.len > 0 and (!std.mem.eql(u8, integer, "1") or
        std.mem.indexOfNone(u8, value[@min(dot + 1, value.len)..], "0") != null)) return error.OutOfRange;
    return amount;
}

fn envelope(phase: f64) f32 {
    // Smooth short attack and longer release. Phase 0 and 1 join at rest.
    const t = if (phase < 0.08) phase / 0.08 else @max(0, (0.62 - phase) / 0.54);
    return @floatCast(t * t * (3 - 2 * t));
}

pub fn testBeat(seconds: f64) f32 {
    return envelope(@mod(seconds * (124.0 / 60.0), 1));
}

pub fn clockBeat(rx: *const Receiver, now_ns: u64) f32 {
    const sample = rx.oscillator.sample(now_ns);
    if (!sample.locked or !sample.playing) return 0;
    return envelope(@mod(sample.beat, 1)) * (if (sample.bar_phase < 1) @as(f32, 1) else 0.78);
}

const Tap = struct {
    index: usize,
    next: usize,
    frac: u32,

    fn init(pos: f32, n: usize) Tap {
        const p = @min(@as(u32, @intFromFloat(@max(0, pos) * 256)), @as(u32, @intCast((n - 1) * 256)));
        const i = p >> 8;
        return .{ .index = i, .next = @min(i + 1, n - 1), .frac = p & 255 };
    }
};

fn lerp(a: u32, b: u32, frac: u32) u32 {
    return a * (256 - frac) + b * frac;
}

pub const Processor = struct {
    scratch: std.ArrayList(u8) = .empty,
    columns: std.ArrayList(Tap) = .empty,

    pub fn deinit(p: *Processor, allocator: std.mem.Allocator) void {
        p.scratch.deinit(allocator);
        p.columns.deinit(allocator);
        p.* = .{};
    }

    /// Call only after capture completes and before submitting the same slot.
    /// Both XRGB and RGBA use the first three bytes for color.
    pub fn apply(p: *Processor, allocator: std.mem.Allocator, pixels: []u8, size: Size, s: Settings, energy: f32) !void {
        if (!s.enabled()) return;
        const zoom = s.pulse * energy * 0.085;
        const glow = s.glow * energy * 0.38;
        if (zoom == 0 and glow == 0 and s.vignette == 0) return;

        const w: usize = size.w;
        const h: usize = size.h;
        const cx: f32 = @as(f32, @floatFromInt(w - 1)) * 0.5;
        const cy: f32 = @as(f32, @floatFromInt(h - 1)) * 0.5;
        const inv = 1 / (1 + zoom);
        if (zoom > 0) {
            try p.scratch.resize(allocator, pixels.len);
            try p.columns.resize(allocator, w);
            @memcpy(p.scratch.items, pixels);
            for (p.columns.items, 0..) |*tap, x| tap.* = .init(cx + (@as(f32, @floatFromInt(x)) - cx) * inv, w);
        }

        // Highlight-weighted lift that leaves black and white unchanged.
        var lift: [256]u8 = undefined;
        if (glow > 0) for (&lift, 0..) |*v, i| {
            const level = @as(f32, @floatFromInt(i)) / 255;
            v.* = @intFromFloat(255 * (level + glow * level * level * (1 - level)) + 0.5);
        };
        const inv_x = if (cx > 0) 1 / cx else 0;
        const inv_y = if (cy > 0) 1 / cy else 0;
        for (0..h) |y| {
            const dy = @as(f32, @floatFromInt(y)) - cy;
            const row = Tap.init(cy + dy * inv, h);
            const sy0 = row.index * size.stride;
            const sy1 = row.next * size.stride;
            const dy2 = dy * inv_y * dy * inv_y;
            for (0..w) |x| {
                const i = y * size.stride + x * 4;
                if (zoom > 0) {
                    const col = p.columns.items[x];
                    const x0 = col.index * 4;
                    const x1 = col.next * 4;
                    const src = p.scratch.items;
                    inline for (0..3) |k| {
                        const top = lerp(src[sy0 + x0 + k], src[sy0 + x1 + k], col.frac);
                        const bottom = lerp(src[sy1 + x0 + k], src[sy1 + x1 + k], col.frac);
                        pixels[i + k] = @intCast((lerp(top, bottom, row.frac) + 32768) >> 16);
                    }
                }
                if (glow > 0) for (pixels[i..][0..3]) |*c| {
                    c.* = lift[c.*];
                };
                if (s.vignette > 0) {
                    const dx = (@as(f32, @floatFromInt(x)) - cx) * inv_x;
                    const edge = std.math.clamp((dx * dx + dy2 - 0.22) * 0.62, 0, 1);
                    const factor: u32 = @intFromFloat(256 - 144 * s.vignette * edge * edge);
                    inline for (0..3) |k| pixels[i + k] = @intCast((pixels[i + k] * factor + 128) >> 8);
                }
            }
        }
    }
};

test "disabled FX and silent pulse/glow neither allocate nor rewrite any bytes" {
    var p: Processor = .{};
    const pixels = [_]u8{ 9, 0, 255, 42, 26, 124, 127, 13 };
    var out = pixels;
    const size = try Size.init(2, 1);
    try p.apply(std.testing.failing_allocator, &out, size, .{}, 1);
    try p.apply(std.testing.failing_allocator, &out, size, .{ .pulse = 1, .glow = 1 }, 0);
    try std.testing.expectEqualSlices(u8, &pixels, &out);
    try std.testing.expectEqual(@as(usize, 0), p.scratch.capacity);
}

test "zoom samples inward, vignette darkens edges, and glow lifts highlights" {
    const allocator = std.testing.allocator;
    var p: Processor = .{};
    defer p.deinit(allocator);
    const size = try Size.init(7, 7);
    var pixels = [_]u8{ 180, 180, 180, 255 } ** 49;
    try p.apply(allocator, &pixels, size, .{ .vignette = 1, .glow = 1 }, 1);
    try std.testing.expect(pixels[0] < 180 and pixels[24 * 4] > 180);
    pixels = [_]u8{ 0, 0, 0, 255 } ** 7 ++ [_]u8{ 255, 255, 255, 255 } ** 42;
    try p.apply(allocator, &pixels, size, .{ .pulse = 1 }, 1);
    try std.testing.expect(pixels[0] > 30 and pixels[0] < 100);
    try std.testing.expectEqual(@as(u8, 255), pixels[3]);
    try std.testing.expectEqual(@as(u8, 255), pixels[24 * 4]);
    // Reuse across both resize directions and degenerate axes.
    var dot = [_]u8{ 180, 180, 180, 255 };
    try p.apply(allocator, &dot, try Size.init(1, 1), .{ .pulse = 1, .vignette = 1 }, 1);
    try std.testing.expectEqualSlices(u8, &.{ 180, 180, 180, 255 }, &dot);
}

test "124 BPM envelope repeats and follows the locked playing clock only" {
    const beat_clock = @import("beat_clock.zig");
    try std.testing.expectEqual(@as(f32, 0), testBeat(0));
    try std.testing.expectApproxEqAbs(@as(f32, 1), testBeat(0.08 * 60.0 / 124.0), 0.00001);
    try std.testing.expectApproxEqAbs(testBeat(0.12), testBeat(0.12 + 60.0 / 124.0), 0.00001);
    var rx = try Receiver.init(0);
    defer rx.deinit();
    var packet: beat_clock.Packet = .{ .bpm = 120, .beat = 0.08, .quantum = 4, .playing = true, .source_ts_ns = 0 };
    rx.oscillator.receive(packet, 0);
    try std.testing.expectEqual(@as(f32, 1), clockBeat(&rx, 0));
    try std.testing.expectEqual(@as(f32, 0), clockBeat(&rx, 3 * std.time.ns_per_s));
    packet.playing = false;
    rx.oscillator.receive(packet, 1);
    try std.testing.expectEqual(@as(f32, 0), clockBeat(&rx, 1));
}
