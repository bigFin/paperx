// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const catalog = @import("catalog.zig");
const shm = @import("shm.zig");

pub const usage =
    \\paperx --list-hacks
    \\paperx [--hack ID | --random-hack] [--cycle-seconds 5..86400] [--fps 1..60]
    \\       [--render-scale 0.25..1.0] [--output NAME] [--screensaver [--dismiss-on-input]]
    \\       [--status-fd FD [--live-control]]
    \\paperx --export-still-png PATH [--hack ID | --random-hack] [--width PX] [--height PX] [--frames N]
    \\paperx --preview-live [--hack ID | --random-hack] [--width PX] [--height PX] [--fps 1..60] [--frames N]
    \\paperx --render-frames WxH [--hack ID | --random-hack] [--fps 1..60] [--raw-rgba]
    \\       (--duration SECONDS | --frames N)
    \\
;

const Flag = enum {
    help,
    @"list-hacks",
    hack,
    @"random-hack",
    @"cycle-seconds",
    fps,
    @"render-scale",
    output,
    screensaver,
    @"dismiss-on-input",
    @"status-fd",
    @"live-control",
    @"export-still-png",
    @"preview-live",
    @"render-frames",
    @"raw-rgba",
    duration,
    width,
    height,
    frames,
};

pub fn decimal(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |b| if (!std.ascii.isDigit(b)) return false;
    return true;
}

fn number(T: type, s: []const u8, lo: T, hi: T) !T {
    if (!decimal(s)) return error.InvalidNumber;
    const n = std.fmt.parseInt(T, s, 10) catch |err| return if (err == error.Overflow) error.OutOfRange else error.InvalidNumber;
    if (n < lo or n > hi) return error.OutOfRange;
    return n;
}

pub fn parseFps(val: []const u8) !u8 {
    return number(u8, val, 1, 60);
}

pub fn parseScale(val: []const u8) !f64 {
    if (val.len == 0) return error.InvalidNumber;
    for (val) |b| if (!std.ascii.isDigit(b) and b != '.') return error.InvalidNumber;
    const scale = std.fmt.parseFloat(f64, val) catch return error.InvalidNumber;
    if (!(scale >= 0.25 and scale <= 1.0)) return error.OutOfRange;
    return scale;
}

fn renderSize(value: []const u8) !shm.Size {
    const sep = std.mem.indexOfScalar(u8, value, 'x') orelse return error.InvalidDimensions;
    const w = try number(u32, value[0..sep], 1, 8192);
    const h = try number(u32, value[sep + 1 ..], 1, 8192);
    return shm.Size.init(w, h);
}

const max_frames = 100_000;

fn durationFrames(value: []const u8, fps: u8) !u32 {
    var parts = std.mem.splitScalar(u8, value, '.');
    const seconds = try number(u32, parts.first(), 1, 600);
    var carry: u32 = 0;
    var remainder = false;
    if (parts.next()) |fraction| {
        if (!decimal(fraction) or parts.next() != null) return error.InvalidNumber;
        // Multiply the decimal part right to left. This computes ceil exactly,
        // even for values like 2.2 at 25 fps where floating point can add a frame.
        var i = fraction.len;
        while (i > 0) {
            i -= 1;
            const product = @as(u32, fraction[i] - '0') * fps + carry;
            carry = product / 10;
            remainder = remainder or product % 10 != 0;
        }
        if (seconds == 600 and (carry != 0 or remainder)) return error.OutOfRange;
    }
    return std.math.clamp(seconds * fps + carry + @intFromBool(remainder), 1, max_frames);
}

pub const Options = struct {
    mode: enum { help, list, wallpaper, still, preview, render } = .wallpaper,
    hack: *const catalog.Hack = catalog.find("glmatrix").?,
    random_hack: bool = false,
    cycle_seconds: ?u32 = null,
    fps: u8 = 30,
    scale: f64 = 0.75,
    output: ?[:0]const u8 = null,
    screensaver: bool = false,
    dismiss: bool = false,
    status: ?i32 = null,
    control: bool = false,
    path: ?[:0]const u8 = null,
    size: ?shm.Size = null,
    frames: ?u32 = null,
    raw_rgba: bool = false,

    pub fn streamsFrames(o: Options) bool {
        return o.mode == .preview or o.mode == .render;
    }

    pub fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var seen: std.EnumSet(Flag) = .initEmpty();
        var w: ?u16 = null;
        var h: ?u16 = null;
        var duration: ?[]const u8 = null;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (!std.mem.startsWith(u8, arg, "--")) return error.UnknownOption;
            const flag = std.meta.stringToEnum(Flag, arg[2..]) orelse return error.UnknownOption;
            if (seen.contains(flag)) return error.DuplicateOption;
            seen.insert(flag);
            switch (flag) {
                .help => o.mode = .help,
                .@"list-hacks" => o.mode = .list,
                .@"random-hack" => o.random_hack = true,
                .@"preview-live" => o.mode = .preview,
                .@"raw-rgba" => o.raw_rgba = true,
                .screensaver => o.screensaver = true,
                .@"dismiss-on-input" => o.dismiss = true,
                .@"live-control" => o.control = true,
                else => {
                    i += 1;
                    if (i >= args.len or args[i].len == 0 or std.mem.startsWith(u8, args[i], "--")) return error.MissingValue;
                    const val = args[i];
                    switch (flag) {
                        .hack => o.hack = catalog.find(val) orelse return error.UnknownHack,
                        .@"cycle-seconds" => o.cycle_seconds = try number(u32, val, 5, 86_400),
                        .fps => o.fps = try parseFps(val),
                        .@"render-scale" => o.scale = try parseScale(val),
                        .output => o.output = val,
                        .@"status-fd" => o.status = try number(i32, val, 3, std.math.maxInt(i32)),
                        .@"export-still-png" => {
                            o.mode = .still;
                            o.path = val;
                        },
                        .@"render-frames" => {
                            o.mode = .render;
                            o.size = try renderSize(val);
                        },
                        .duration => duration = val,
                        .width => w = try number(u16, val, 1, 8192),
                        .height => h = try number(u16, val, 1, 8192),
                        .frames => o.frames = try number(u32, val, 1, max_frames),
                        else => unreachable,
                    }
                },
            }
        }
        var allowed: std.EnumSet(Flag) = .initEmpty();
        const flags: []const Flag = switch (o.mode) {
            .list => &.{.@"list-hacks"},
            .help => &.{.help},
            .wallpaper => &.{ .hack, .@"random-hack", .@"cycle-seconds", .fps, .@"render-scale", .output, .screensaver, .@"dismiss-on-input", .@"status-fd", .@"live-control" },
            .preview => &.{ .@"preview-live", .hack, .@"random-hack", .fps, .width, .height, .frames },
            .still => &.{ .@"export-still-png", .hack, .@"random-hack", .width, .height, .frames },
            .render => &.{ .@"render-frames", .hack, .@"random-hack", .fps, .frames, .duration, .@"raw-rgba" },
        };
        for (flags) |flag| allowed.insert(flag);
        if (!allowed.supersetOf(seen)) return error.ConflictingOptions;
        if (seen.contains(.hack) and o.random_hack) return error.ConflictingOptions;
        if (o.control and o.cycle_seconds != null) return error.ConflictingOptions;
        if (o.dismiss and !o.screensaver) return error.DismissRequiresScreensaver;
        if (o.control and o.status == null) return error.LiveControlRequiresStatusFd;
        if (o.mode == .preview) {
            if (!seen.contains(.fps)) o.fps = 20;
            o.size = try shm.Size.init(w orelse 384, h orelse 216);
        } else if (o.mode == .still) {
            o.size = try shm.Size.init(w orelse 640, h orelse 360);
            o.frames = o.frames orelse 20;
        } else if (o.mode == .render) {
            if (duration) |value| {
                if (o.frames != null) return error.ConflictingOptions;
                o.frames = try durationFrames(value, o.fps);
            } else if (o.frames == null) return error.RenderLengthRequired;
        }
        if (o.random_hack) o.hack = catalog.random(null);
        return o;
    }
};

test "headless CLI defaults and independent dimensions" {
    const preview = try Options.parse(&.{"--preview-live"});
    try std.testing.expectEqual(@as(u8, 20), preview.fps);
    try std.testing.expectEqual(@as(u16, 384), preview.size.?.w);
    try std.testing.expectEqual(@as(u16, 216), preview.size.?.h);
    try std.testing.expect(preview.frames == null);
    const still = try Options.parse(&.{ "--export-still-png", "test.png", "--height", "123" });
    try std.testing.expectEqual(@as(u16, 640), still.size.?.w);
    try std.testing.expectEqual(@as(u16, 123), still.size.?.h);
    try std.testing.expectEqual(@as(u32, 20), still.frames.?);
}

test "render frames uses catalog hacks, bounded sizes and raw or framed output" {
    const defaults = try Options.parse(&.{ "--render-frames", "1920x1080", "--frames", "1" });
    try std.testing.expect(defaults.mode == .render and defaults.streamsFrames());
    try std.testing.expectEqualStrings("glmatrix", defaults.hack.id);
    try std.testing.expectEqual(try shm.Size.init(1920, 1080), defaults.size.?);
    try std.testing.expectEqual(@as(u8, 30), defaults.fps);
    try std.testing.expectEqual(@as(u32, 1), defaults.frames.?);
    try std.testing.expect(!defaults.raw_rgba);
    const raw = try Options.parse(&.{ "--raw-rgba", "--hack", "xmatrix", "--render-frames", "1x8192", "--fps", "60", "--frames", "100000" });
    try std.testing.expect(raw.raw_rgba);
    try std.testing.expectEqualStrings("xmatrix", raw.hack.id);
    try std.testing.expectEqual(try shm.Size.init(1, 8192), raw.size.?);
    try std.testing.expectEqual(@as(u8, 60), raw.fps);
    try std.testing.expectEqual(@as(u32, 100_000), raw.frames.?);
}

test "render duration rounds up exactly and uses the final fps" {
    for ([_]struct { seconds: [:0]const u8, fps: [:0]const u8, frames: u32 }{
        .{ .seconds = "1", .fps = "10", .frames = 10 },
        .{ .seconds = "1.01", .fps = "10", .frames = 11 },
        .{ .seconds = "2.2", .fps = "25", .frames = 55 },
        .{ .seconds = "1.000000000000000000001", .fps = "1", .frames = 2 },
        .{ .seconds = "600.0", .fps = "60", .frames = 36_000 },
    }) |case| {
        const o = try Options.parse(&.{ "--duration", case.seconds, "--render-frames", "1x1", "--fps", case.fps });
        try std.testing.expectEqual(case.frames, o.frames.?);
    }
}

test "render rejects incompatible flags and requires exactly one length" {
    const render = [_][:0]const u8{ "--render-frames", "1x1", "--frames", "1" };
    for ([_][]const [:0]const u8{
        &.{ "--output", "DP-1" }, &.{"--screensaver"},                     &.{"--live-control"},
        &.{"--preview-live"},     &.{ "--export-still-png", "still.png" }, &.{"--list-hacks"},
        &.{ "--duration", "1" },  &.{ "--width", "3" },                    &.{ "--height", "3" },
    }) |flags| {
        for ([_]bool{ false, true }) |reverse| {
            var args: [render.len + 2][:0]const u8 = undefined;
            const first: []const [:0]const u8 = if (reverse) flags else &render;
            const last: []const [:0]const u8 = if (reverse) &render else flags;
            @memcpy(args[0..first.len], first);
            @memcpy(args[first.len..][0..last.len], last);
            try std.testing.expectError(error.ConflictingOptions, Options.parse(args[0 .. first.len + last.len]));
        }
    }
    try std.testing.expectError(error.RenderLengthRequired, Options.parse(&.{ "--render-frames", "1x1" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{"--raw-rgba"}));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--preview-live", "--raw-rgba" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--duration", "1" }));
}

test "render rejects malformed and out-of-range values" {
    for ([_][:0]const u8{ "0x1", "1x0", "8193x1", "1x8193" }) |size|
        try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--render-frames", size, "--frames", "1" }));
    for ([_][:0]const u8{ "1x", "x1", "1x1x1" }) |size|
        try std.testing.expectError(error.InvalidNumber, Options.parse(&.{ "--render-frames", size, "--frames", "1" }));
    try std.testing.expectError(error.InvalidDimensions, Options.parse(&.{ "--render-frames", "1", "--frames", "1" }));
    for ([_][:0]const u8{ "0", "100001" }) |frames|
        try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--render-frames", "1x1", "--frames", frames }));
    for ([_][:0]const u8{ "0", "61" }) |fps|
        try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--render-frames", "1x1", "--frames", "1", "--fps", fps }));
    for ([_][:0]const u8{ "0.99", "601", "600.000000000000000000001" }) |seconds|
        try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--render-frames", "1x1", "--duration", seconds }));
    for ([_][:0]const u8{ "1e1", "1.2.3", "nan", "-1" }) |seconds|
        try std.testing.expectError(error.InvalidNumber, Options.parse(&.{ "--render-frames", "1x1", "--duration", seconds }));
    try std.testing.expectError(error.UnknownHack, Options.parse(&.{ "--render-frames", "1x1", "--frames", "1", "--hack", "../xmatrix" }));
}

test "CLI rejects conflicting modes and invalid values" {
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--list-hacks", "--hack", "xmatrix" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--preview-live", "--output", "DP-1" }));
    try std.testing.expectError(error.DismissRequiresScreensaver, Options.parse(&.{"--dismiss-on-input"}));
    try std.testing.expectError(error.LiveControlRequiresStatusFd, Options.parse(&.{"--live-control"}));
    try std.testing.expectError(error.UnknownHack, Options.parse(&.{ "--hack", "../xmatrix" }));
    try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--fps", "61" }));
    try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--render-scale", "0.24" }));
    try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--preview-live", "--width", "8193" }));
    try std.testing.expectError(error.InvalidNumber, Options.parse(&.{ "--render-scale", "nan" }));
    try std.testing.expectError(error.DuplicateOption, Options.parse(&.{ "--fps", "1", "--fps", "2" }));
}

test "random-hack and cycle-seconds parse valid bounds and reject conflicts" {
    const random_wallpaper = try Options.parse(&.{"--random-hack"});
    try std.testing.expect(random_wallpaper.mode == .wallpaper);
    try std.testing.expect(random_wallpaper.random_hack);
    try std.testing.expect(catalog.find(random_wallpaper.hack.id) == random_wallpaper.hack);
    try std.testing.expect(random_wallpaper.cycle_seconds == null);

    const rotating = try Options.parse(&.{ "--random-hack", "--cycle-seconds", "5", "--screensaver" });
    try std.testing.expect(rotating.mode == .wallpaper and rotating.screensaver and rotating.random_hack);
    try std.testing.expectEqual(@as(u32, 5), rotating.cycle_seconds.?);

    const max_cycle = try Options.parse(&.{ "--hack", "xmatrix", "--cycle-seconds", "86400" });
    try std.testing.expectEqualStrings("xmatrix", max_cycle.hack.id);
    try std.testing.expect(!max_cycle.random_hack);
    try std.testing.expectEqual(@as(u32, 86_400), max_cycle.cycle_seconds.?);

    const random_preview = try Options.parse(&.{ "--preview-live", "--random-hack" });
    try std.testing.expect(random_preview.mode == .preview and random_preview.random_hack);
    try std.testing.expect(catalog.find(random_preview.hack.id) == random_preview.hack);

    const random_still = try Options.parse(&.{ "--export-still-png", "rand.png", "--random-hack" });
    try std.testing.expect(random_still.mode == .still and random_still.random_hack);

    const random_render = try Options.parse(&.{ "--render-frames", "64x64", "--frames", "1", "--random-hack" });
    try std.testing.expect(random_render.mode == .render and random_render.random_hack);

    const random_live = try Options.parse(&.{ "--random-hack", "--status-fd", "3", "--live-control" });
    try std.testing.expect(random_live.random_hack and random_live.control);

    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--random-hack", "--hack", "xmatrix" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--hack", "xmatrix", "--random-hack" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--list-hacks", "--random-hack" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--help", "--random-hack" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--cycle-seconds", "60", "--status-fd", "3", "--live-control" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--live-control", "--status-fd", "3", "--cycle-seconds", "60" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--preview-live", "--cycle-seconds", "60" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--export-still-png", "a.png", "--cycle-seconds", "60" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--render-frames", "64x64", "--frames", "1", "--cycle-seconds", "60" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--list-hacks", "--cycle-seconds", "60" }));
    for ([_][:0]const u8{ "0", "4", "86401", "999999999999" }) |bad|
        try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--cycle-seconds", bad }));
    for ([_][:0]const u8{ "-5", "10.5", "abc" }) |bad|
        try std.testing.expectError(error.InvalidNumber, Options.parse(&.{ "--cycle-seconds", bad }));
    try std.testing.expectError(error.DuplicateOption, Options.parse(&.{ "--random-hack", "--random-hack" }));
    try std.testing.expectError(error.DuplicateOption, Options.parse(&.{ "--cycle-seconds", "10", "--cycle-seconds", "20" }));
}
