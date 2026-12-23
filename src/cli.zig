// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const catalog = @import("catalog.zig");
const shm = @import("shm.zig");

pub const usage =
    \\paperx --list-hacks
    \\paperx [--hack ID] [--fps 1..60] [--render-scale 0.25..1.0] [--output NAME]
    \\       [--screensaver [--dismiss-on-input]] [--status-fd FD [--live-control]]
    \\paperx --export-still-png PATH [--hack ID] [--width PX] [--height PX] [--frames N]
    \\paperx --preview-live [--hack ID] [--width PX] [--height PX] [--fps 1..60] [--frames N]
    \\
;

const Flag = enum {
    help,
    @"list-hacks",
    hack,
    fps,
    @"render-scale",
    output,
    screensaver,
    @"dismiss-on-input",
    @"status-fd",
    @"live-control",
    @"export-still-png",
    @"preview-live",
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
    const n = std.fmt.parseInt(T, s, 10) catch return error.InvalidNumber;
    if (n < lo or n > hi) return error.OutOfRange;
    return n;
}

pub const Options = struct {
    mode: enum { help, list, wallpaper, still, preview } = .wallpaper,
    hack: *const catalog.Hack = catalog.find("glmatrix").?,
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

    pub fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var seen: std.EnumSet(Flag) = .initEmpty();
        var w: ?u16 = null;
        var h: ?u16 = null;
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
                .@"preview-live" => o.mode = .preview,
                .screensaver => o.screensaver = true,
                .@"dismiss-on-input" => o.dismiss = true,
                .@"live-control" => o.control = true,
                else => {
                    i += 1;
                    if (i >= args.len or args[i].len == 0 or std.mem.startsWith(u8, args[i], "--")) return error.MissingValue;
                    const val = args[i];
                    switch (flag) {
                        .hack => o.hack = catalog.find(val) orelse return error.UnknownHack,
                        .fps => o.fps = try number(u8, val, 1, 60),
                        .@"render-scale" => {
                            for (val) |b| if (!std.ascii.isDigit(b) and b != '.') return error.InvalidNumber;
                            o.scale = std.fmt.parseFloat(f64, val) catch return error.InvalidNumber;
                            if (!(o.scale >= 0.25 and o.scale <= 1.0)) return error.OutOfRange;
                        },
                        .output => o.output = val,
                        .@"status-fd" => o.status = try number(i32, val, 3, std.math.maxInt(i32)),
                        .@"export-still-png" => {
                            o.mode = .still;
                            o.path = val;
                        },
                        .width => w = try number(u16, val, 1, 8192),
                        .height => h = try number(u16, val, 1, 8192),
                        .frames => o.frames = try number(u32, val, 1, 100_000),
                        else => unreachable,
                    }
                },
            }
        }
        var allowed: std.EnumSet(Flag) = .initEmpty();
        const flags: []const Flag = switch (o.mode) {
            .list => &.{.@"list-hacks"},
            .help => &.{.help},
            .wallpaper => &.{ .hack, .fps, .@"render-scale", .output, .screensaver, .@"dismiss-on-input", .@"status-fd", .@"live-control" },
            .preview => &.{ .@"preview-live", .hack, .fps, .width, .height, .frames },
            .still => &.{ .@"export-still-png", .hack, .width, .height, .frames },
        };
        for (flags) |flag| allowed.insert(flag);
        if (!allowed.supersetOf(seen)) return error.ConflictingOptions;
        if (o.dismiss and !o.screensaver) return error.DismissRequiresScreensaver;
        if (o.control and o.status == null) return error.LiveControlRequiresStatusFd;
        if (o.mode == .preview) {
            if (!seen.contains(.fps)) o.fps = 20;
            o.size = try shm.Size.init(w orelse 384, h orelse 216);
        } else if (o.mode == .still) {
            o.size = try shm.Size.init(w orelse 640, h orelse 360);
            o.frames = o.frames orelse 20;
        }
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
