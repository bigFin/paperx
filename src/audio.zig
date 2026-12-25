// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const os = @import("os.zig");
const pipewire = @import("pipewire_app.zig");

pub const Input = struct {
    stopping: std.atomic.Value(bool) = .init(false),
    level: std.atomic.Value(u32) = .init(0),
    thread: ?std.Thread = null,

    pub fn start(input: *Input, mode: pipewire.Mode, name: []const u8) !void {
        if (pipewire.Capture.routingOverride()) |key| {
            warn(mode, key);
            return;
        }
        input.thread = try std.Thread.spawn(.{}, run, .{ input, mode, name });
    }

    pub fn deinit(input: *Input) void {
        if (input.thread) |thread| {
            input.stopping.store(true, .monotonic);
            thread.join();
            input.thread = null;
        }
    }

    pub fn energy(input: *const Input) f32 {
        return @bitCast(input.level.load(.monotonic));
    }

    fn warn(mode: pipewire.Mode, key: []const u8) void {
        if (mode == .app) std.log.warn(pipewire.Capture.routing_warning, .{key}) else std.log.warn("PipeWire capture refused: {s} can override stream routing; unset it to use --audio", .{key});
    }

    fn run(input: *Input, mode: pipewire.Mode, name: []const u8) void {
        if (pipewire.Capture.run(mode, name, input, stop, target, pcm)) |blocked| {
            if (blocked) |key| warn(mode, key);
        } else |err| {
            std.log.warn("optional PipeWire capture unavailable ({s}); continuing without audio", .{@errorName(err)});
        }
    }

    fn stop(user: *anyopaque) bool {
        const input: *Input = @ptrCast(@alignCast(user));
        return input.stopping.load(.monotonic) or os.stopping();
    }

    fn target(user: *anyopaque, _: ?u64) void {
        pcm(user, &.{});
    }

    fn pcm(user: *anyopaque, bytes: []const u8) void {
        const input: *Input = @ptrCast(@alignCast(user));
        input.level.store(@bitCast(envelope(input.energy(), bytes)), .monotonic);
    }
};

fn envelope(old: f32, bytes: []const u8) f32 {
    // Empty input also denotes disconnect/timeout. Never keep a stale level.
    if (bytes.len < 4) return 0;
    var sum: f64 = 0;
    var offset: usize = 0;
    while (offset + 1 < bytes.len) : (offset += 2) {
        const sample = @as(f64, @floatFromInt(std.mem.readInt(i16, bytes[offset..][0..2], .little))) / 32768;
        sum += sample * sample;
    }
    const n: f64 = @floatFromInt(offset / 2);
    const rms: f32 = @floatCast(@sqrt(sum / n));
    const level = std.math.clamp((rms - 0.004) * 2.7, 0, 1);
    const seconds: f32 = @floatCast(n / 96_000); // 48 kHz stereo
    const smoothing: f32 = if (level > old) 0.025 else 0.18;
    const eased = level + (old - level) * @exp(-seconds / smoothing);
    return if (eased < 0.0001) 0 else eased;
}

test "audio level attacks, releases, resets and stays bounded" {
    const loud = [_]u8{ 0, 128, 255, 127 } ** 480;
    const quiet = [_]u8{0} ** loud.len;
    const a = envelope(0, &loud);
    const b = envelope(a, &loud);
    try std.testing.expect(a > 0.3 and b > a and b < 1);
    const c = envelope(b, &quiet);
    try std.testing.expect(c > 0 and c < b);
    try std.testing.expectEqual(@as(f32, 0), envelope(c, &.{}));
    try std.testing.expectEqual(@as(f32, 0), envelope(0, &quiet));
}
