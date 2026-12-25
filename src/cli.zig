// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const beat_clock = @import("beat_clock.zig");
const catalog = @import("catalog.zig");
const shm = @import("shm.zig");
const fx = @import("fx.zig");
const pipewire_app = @import("pipewire_app.zig");
pub const AudioSource = enum { sink, mic };

pub const usage =
    \\paperx --list-hacks
    \\paperx --list-hacks-json [--category all|2d|gl]
    \\paperx [--hack ID | --random-hack] [--category all|2d|gl] [--exclude-hacks ID[,ID...]]
    \\       [--cycle-seconds 5..86400 | --beat-clock [PORT] [--cycle-bars 1..64]]
    \\       [--transition-ms 0..2000] [--fps 1..60] [--render-scale 0.25..1.0]
    \\       [--output NAME] [--screensaver [--dismiss-on-input]]
    \\       [--status-fd FD [--live-control]]
    \\paperx --export-still-png PATH [--hack ID | --random-hack] [--category all|2d|gl]
    \\       [--exclude-hacks ID[,ID...]] [--width PX] [--height PX] [--frames N]
    \\paperx --preview-live [--hack ID | --random-hack] [--category all|2d|gl]
    \\       [--exclude-hacks ID[,ID...]] [--width PX] [--height PX] [--fps 1..60] [--frames N]
    \\paperx --render-frames WxH [--hack ID | --random-hack] [--category all|2d|gl]
    \\       [--exclude-hacks ID[,ID...]] [--fps 1..60] [--raw-rgba]
    \\       (--duration SECONDS | --frames N)
    \\All rendering modes: [--beat-pulse 0..1] [--beat-glow 0..1] [--vignette 0..1]
    \\                     [--test-beat | --beat-clock [PORT]]
    \\Wayland only: [--audio [--audio-source sink|mic | --audio-app NAME]]
    \\
;

const Flag = enum {
    help,
    @"list-hacks",
    @"list-hacks-json",
    hack,
    @"random-hack",
    category,
    @"exclude-hacks",
    @"cycle-seconds",
    @"beat-clock",
    @"beat-pulse",
    @"beat-glow",
    vignette,
    @"test-beat",
    audio,
    @"audio-source",
    @"audio-app",
    @"cycle-bars",
    @"transition-ms",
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

pub const max_transition_ms: u16 = 2000;

pub fn parseFps(val: []const u8) !u8 {
    return number(u8, val, 1, 60);
}

pub fn parseTransitionMs(val: []const u8) !u16 {
    return number(u16, val, 0, max_transition_ms);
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
    mode: enum { help, list, list_json, wallpaper, still, preview, render } = .wallpaper,
    hack: *const catalog.Hack = catalog.find("glmatrix").?,
    random_hack: bool = false,
    filter: catalog.Filter = .{},
    cycle_seconds: ?u32 = null,
    beat_clock: ?u16 = null,
    fx: fx.Settings = .{},
    test_beat: bool = false,
    audio: bool = false,
    audio_source: AudioSource = .sink,
    audio_app: ?[:0]const u8 = null,
    cycle_bars: ?u8 = null,
    transition_ms: u16 = 0,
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

    pub fn cycling(o: Options) bool {
        return o.cycle_seconds != null or o.cycle_bars != null;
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
            if (std.mem.startsWith(u8, arg, "--beat-clock=")) {
                if (seen.contains(.@"beat-clock")) return error.DuplicateOption;
                seen.insert(.@"beat-clock");
                o.beat_clock = try beat_clock.parsePort(arg["--beat-clock=".len..]);
                continue;
            }
            const flag = std.meta.stringToEnum(Flag, arg[2..]) orelse return error.UnknownOption;
            if (seen.contains(flag)) return error.DuplicateOption;
            seen.insert(flag);
            switch (flag) {
                .help => o.mode = .help,
                .@"list-hacks" => o.mode = .list,
                .@"list-hacks-json" => o.mode = .list_json,
                .@"random-hack" => o.random_hack = true,
                .@"preview-live" => o.mode = .preview,
                .@"raw-rgba" => o.raw_rgba = true,
                .screensaver => o.screensaver = true,
                .@"dismiss-on-input" => o.dismiss = true,
                .@"live-control" => o.control = true,
                .@"test-beat" => o.test_beat = true,
                .audio => o.audio = true,
                .@"beat-clock" => {
                    if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "--")) {
                        i += 1;
                        o.beat_clock = try beat_clock.parsePort(args[i]);
                    } else {
                        o.beat_clock = beat_clock.default_port;
                    }
                },
                else => {
                    i += 1;
                    if (i >= args.len or std.mem.startsWith(u8, args[i], "--")) return error.MissingValue;
                    const val = args[i];
                    if (val.len == 0 and flag != .@"exclude-hacks") return error.MissingValue;
                    switch (flag) {
                        .hack => o.hack = catalog.find(val) orelse return error.UnknownHack,
                        .category => o.filter.category = try catalog.parseCategory(val),
                        .@"exclude-hacks" => o.filter.excluded = try catalog.parseExcluded(val),
                        .@"cycle-seconds" => o.cycle_seconds = try number(u32, val, 5, 86_400),
                        .@"cycle-bars" => o.cycle_bars = try number(u8, val, beat_clock.min_cycle_bars, beat_clock.max_cycle_bars),
                        .@"beat-pulse" => o.fx.pulse = try fx.parseAmount(val),
                        .@"beat-glow" => o.fx.glow = try fx.parseAmount(val),
                        .vignette => o.fx.vignette = try fx.parseAmount(val),
                        .@"audio-source" => o.audio_source = std.meta.stringToEnum(AudioSource, val) orelse return error.InvalidAudioSource,
                        .@"audio-app" => {
                            if (!pipewire_app.validName(val)) return error.InvalidAudioAppName;
                            o.audio_app = val;
                        },
                        .@"transition-ms" => o.transition_ms = try parseTransitionMs(val),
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
            .list_json => &.{ .@"list-hacks-json", .category },
            .help => &.{.help},
            .wallpaper => &.{ .hack, .@"random-hack", .category, .@"exclude-hacks", .@"cycle-seconds", .@"cycle-bars", .@"transition-ms", .fps, .@"render-scale", .output, .screensaver, .@"dismiss-on-input", .@"status-fd", .@"live-control" },
            .preview => &.{ .@"preview-live", .hack, .@"random-hack", .category, .@"exclude-hacks", .fps, .width, .height, .frames },
            .still => &.{ .@"export-still-png", .hack, .@"random-hack", .category, .@"exclude-hacks", .width, .height, .frames },
            .render => &.{ .@"render-frames", .hack, .@"random-hack", .category, .@"exclude-hacks", .fps, .frames, .duration, .@"raw-rgba" },
        };
        for (flags) |flag| allowed.insert(flag);
        switch (o.mode) {
            .wallpaper, .preview, .still, .render => for ([_]Flag{ .@"beat-pulse", .@"beat-glow", .vignette, .@"test-beat", .@"beat-clock" }) |flag| allowed.insert(flag),
            else => {},
        }
        if (o.mode == .wallpaper) for ([_]Flag{ .audio, .@"audio-source", .@"audio-app" }) |flag| allowed.insert(flag);
        if (!allowed.supersetOf(seen)) return error.ConflictingOptions;
        if (seen.contains(.hack) and o.random_hack) return error.ConflictingOptions;
        if (o.cycle_seconds != null and (o.beat_clock != null or o.cycle_bars != null)) return error.ConflictingOptions;
        if (o.control and o.cycling()) return error.ConflictingOptions;
        if (o.cycle_bars != null and o.beat_clock == null) return error.CycleBarsRequiresBeatClock;
        if (!o.audio and (o.audio_app != null or seen.contains(.@"audio-source"))) return error.AudioRequired;
        if ((o.audio and (o.test_beat or o.beat_clock != null)) or (o.test_beat and o.beat_clock != null)) return error.ConflictingOptions;
        if (o.audio_app != null and o.audio_source == .mic) return error.ConflictingOptions;
        if (seen.contains(.category) and o.mode != .list_json and !o.random_hack and !o.cycling()) return error.ConflictingOptions;
        if (seen.contains(.@"exclude-hacks") and !o.random_hack and !o.cycling()) return error.ConflictingOptions;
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
        if (o.cycling() and o.filter.count() < 2) return error.TooManyExcludedHacks;
        if (o.random_hack or (!seen.contains(.hack) and !o.filter.allows(o.hack))) {
            o.hack = o.filter.random(null) orelse return error.TooManyExcludedHacks;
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

test "list-hacks-json, category, and exclude-hacks parse valid combinations and reject bad inputs" {
    const list_all = try Options.parse(&.{"--list-hacks-json"});
    try std.testing.expect(list_all.mode == .list_json and list_all.filter.category == .all);
    const list_2d = try Options.parse(&.{ "--list-hacks-json", "--category", "2d" });
    try std.testing.expect(list_2d.mode == .list_json and list_2d.filter.category == .@"2d");
    const list_gl = try Options.parse(&.{ "--category", "gl", "--list-hacks-json" });
    try std.testing.expect(list_gl.mode == .list_json and list_gl.filter.category == .gl);

    const rand_2d = try Options.parse(&.{ "--random-hack", "--category", "2d", "--exclude-hacks", "xmatrix,bsod" });
    try std.testing.expect(rand_2d.mode == .wallpaper and rand_2d.hack.category == .@"2d");
    try std.testing.expect(!std.mem.eql(u8, rand_2d.hack.id, "xmatrix") and !std.mem.eql(u8, rand_2d.hack.id, "bsod"));

    // Default glmatrix is replaced with an allowed hack when category or exclusions exclude it.
    const cycle_2d = try Options.parse(&.{ "--category", "2d", "--cycle-seconds", "10" });
    try std.testing.expect(cycle_2d.hack.category == .@"2d");
    const cycle_no_glmatrix = try Options.parse(&.{ "--exclude-hacks", "glmatrix", "--cycle-seconds", "10" });
    try std.testing.expect(!std.mem.eql(u8, cycle_no_glmatrix.hack.id, "glmatrix"));
    // Explicit --hack stays on the requested starting hack and cycles through the category.
    const explicit_start = try Options.parse(&.{ "--hack", "xmatrix", "--category", "gl", "--cycle-seconds", "10" });
    try std.testing.expectEqualStrings("xmatrix", explicit_start.hack.id);
    try std.testing.expectEqual(catalog.Category.gl, explicit_start.filter.category);

    // Headless modes accept --category and --exclude-hacks with --random-hack.
    const preview_gl = try Options.parse(&.{ "--preview-live", "--random-hack", "--category", "gl", "--exclude-hacks", "flurry" });
    try std.testing.expect(preview_gl.mode == .preview and preview_gl.hack.category == .gl);
    const still_2d = try Options.parse(&.{ "--export-still-png", "s.png", "--random-hack", "--category", "2d" });
    try std.testing.expect(still_2d.mode == .still and still_2d.hack.category == .@"2d");
    const render_gl = try Options.parse(&.{ "--render-frames", "64x64", "--frames", "1", "--random-hack", "--category", "gl" });
    try std.testing.expect(render_gl.mode == .render and render_gl.hack.category == .gl);

    // Build CSV excluding all GL hacks except glmatrix (1 left) and except glmatrix+flurry (2 left).
    const alloc = std.testing.allocator;
    var gl_all_csv: std.ArrayList(u8) = .empty;
    defer gl_all_csv.deinit(alloc);
    var gl_leave1_csv: std.ArrayList(u8) = .empty;
    defer gl_leave1_csv.deinit(alloc);
    var gl_leave2_csv: std.ArrayList(u8) = .empty;
    defer gl_leave2_csv.deinit(alloc);
    for (catalog.all) |h| {
        if (h.category != .gl) continue;
        if (gl_all_csv.items.len > 0) try gl_all_csv.append(alloc, ',');
        try gl_all_csv.appendSlice(alloc, h.id);
        if (!std.mem.eql(u8, h.id, "glmatrix")) {
            if (gl_leave1_csv.items.len > 0) try gl_leave1_csv.append(alloc, ',');
            try gl_leave1_csv.appendSlice(alloc, h.id);
            if (!std.mem.eql(u8, h.id, "flurry")) {
                if (gl_leave2_csv.items.len > 0) try gl_leave2_csv.append(alloc, ',');
                try gl_leave2_csv.appendSlice(alloc, h.id);
            }
        }
    }
    const gl_all_z = try alloc.dupeZ(u8, gl_all_csv.items);
    defer alloc.free(gl_all_z);
    const gl_leave1_z = try alloc.dupeZ(u8, gl_leave1_csv.items);
    defer alloc.free(gl_leave1_z);
    const gl_leave2_z = try alloc.dupeZ(u8, gl_leave2_csv.items);
    defer alloc.free(gl_leave2_z);

    // 0 eligible GL hacks fails for --random-hack.
    try std.testing.expectError(error.TooManyExcludedHacks, Options.parse(&.{ "--random-hack", "--category", "gl", "--exclude-hacks", gl_all_z }));
    // 1 eligible GL hack succeeds for --random-hack, picking glmatrix deterministically.
    const det = try Options.parse(&.{ "--random-hack", "--category", "gl", "--exclude-hacks", gl_leave1_z });
    try std.testing.expectEqualStrings("glmatrix", det.hack.id);
    // 1 eligible GL hack fails for auto-cycling (needs >= 2 distinct hacks).
    try std.testing.expectError(error.TooManyExcludedHacks, Options.parse(&.{ "--random-hack", "--category", "gl", "--exclude-hacks", gl_leave1_z, "--cycle-seconds", "10" }));
    try std.testing.expectError(error.TooManyExcludedHacks, Options.parse(&.{ "--random-hack", "--category", "gl", "--exclude-hacks", gl_leave1_z, "--beat-clock", "--cycle-bars", "4" }));
    // 2 eligible GL hacks succeeds for both cycle modes.
    _ = try Options.parse(&.{ "--random-hack", "--category", "gl", "--exclude-hacks", gl_leave2_z, "--cycle-seconds", "10" });
    _ = try Options.parse(&.{ "--random-hack", "--category", "gl", "--exclude-hacks", gl_leave2_z, "--beat-clock", "--cycle-bars", "4" });

    // Reject conflicts and invalid values.
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--list-hacks", "--list-hacks-json" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--list-hacks", "--category", "gl" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--list-hacks-json", "--exclude-hacks", "xmatrix" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--list-hacks-json", "--fps", "30" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--category", "gl" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--hack", "xmatrix", "--category", "2d" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--exclude-hacks", "xmatrix" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--render-frames", "64x64", "--frames", "1", "--category", "gl" }));
    try std.testing.expectError(error.InvalidCategory, Options.parse(&.{ "--list-hacks-json", "--category", "3d" }));
    try std.testing.expectError(error.EmptyExcludeList, Options.parse(&.{ "--random-hack", "--exclude-hacks", "" }));
    try std.testing.expectError(error.EmptyExcludeHack, Options.parse(&.{ "--random-hack", "--exclude-hacks", "xmatrix," }));
    try std.testing.expectError(error.UnknownHack, Options.parse(&.{ "--random-hack", "--exclude-hacks", "xmatrix,nope" }));
    try std.testing.expectError(error.MissingValue, Options.parse(&.{ "--random-hack", "--exclude-hacks" }));
}

test "beat-clock and cycle-bars parse ports, bounds, pairings, and conflicts" {
    const def = try Options.parse(&.{ "--beat-clock", "--cycle-bars", "4" });
    try std.testing.expectEqual(@as(?u16, beat_clock.default_port), def.beat_clock);
    try std.testing.expectEqual(@as(?u8, 4), def.cycle_bars);

    const trailing = try Options.parse(&.{ "--cycle-bars", "1", "--beat-clock" });
    try std.testing.expectEqual(@as(?u16, beat_clock.default_port), trailing.beat_clock);
    try std.testing.expectEqual(@as(?u8, 1), trailing.cycle_bars);

    const explicit = try Options.parse(&.{ "--beat-clock", "41925", "--cycle-bars", "64", "--random-hack", "--category", "gl", "--status-fd", "3" });
    try std.testing.expectEqual(@as(?u16, 41925), explicit.beat_clock);
    try std.testing.expectEqual(@as(?u8, 64), explicit.cycle_bars);
    try std.testing.expectEqual(@as(?i32, 3), explicit.status);

    const eq_port = try Options.parse(&.{ "--beat-clock=1024", "--cycle-bars", "8", "--screensaver", "--dismiss-on-input" });
    try std.testing.expectEqual(@as(?u16, 1024), eq_port.beat_clock);
    try std.testing.expectEqual(@as(?u8, 8), eq_port.cycle_bars);

    const max_port = try Options.parse(&.{ "--beat-clock", "65535", "--cycle-bars", "2" });
    try std.testing.expectEqual(@as(?u16, 65535), max_port.beat_clock);

    // A clock can drive FX without enabling cycling.
    try std.testing.expect(!(try Options.parse(&.{"--beat-clock"})).cycling());
    try std.testing.expectEqual(@as(?u16, 41925), (try Options.parse(&.{ "--beat-clock", "41925" })).beat_clock);
    try std.testing.expectError(error.CycleBarsRequiresBeatClock, Options.parse(&.{ "--cycle-bars", "4" }));

    // Port validation.
    for ([_][:0]const u8{ "", "0", "80", "1023", "65536", "abc" }) |bad| {
        try std.testing.expectError(error.InvalidBeatClockPort, Options.parse(&.{ "--beat-clock", bad, "--cycle-bars", "4" }));
    }
    try std.testing.expectError(error.InvalidBeatClockPort, Options.parse(&.{ "--beat-clock=", "--cycle-bars", "4" }));
    try std.testing.expectError(error.InvalidBeatClockPort, Options.parse(&.{ "--beat-clock=1023", "--cycle-bars", "4" }));
    try std.testing.expectError(error.InvalidBeatClockPort, Options.parse(&.{ "--beat-clock=65536", "--cycle-bars", "4" }));

    // Cycle-bars bounds.
    for ([_][:0]const u8{ "0", "65", "256" }) |bad| {
        try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--beat-clock", "--cycle-bars", bad }));
    }
    for ([_][:0]const u8{ "-1", "4.5", "abc" }) |bad| {
        try std.testing.expectError(error.InvalidNumber, Options.parse(&.{ "--beat-clock", "--cycle-bars", bad }));
    }

    // Mutual exclusivity and mode conflicts.
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--beat-clock", "--cycle-bars", "4", "--cycle-seconds", "10" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--cycle-seconds", "10", "--beat-clock", "--cycle-bars", "4" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--beat-clock", "--cycle-bars", "4", "--status-fd", "3", "--live-control" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--live-control", "--status-fd", "3", "--beat-clock", "--cycle-bars", "4" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--preview-live", "--beat-clock", "--cycle-bars", "4" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--export-still-png", "a.png", "--beat-clock", "--cycle-bars", "4" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--render-frames", "64x64", "--frames", "1", "--beat-clock", "--cycle-bars", "4" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--list-hacks-json", "--beat-clock", "--cycle-bars", "4" }));
    try std.testing.expectError(error.DuplicateOption, Options.parse(&.{ "--beat-clock", "--beat-clock=41920", "--cycle-bars", "4" }));
    try std.testing.expectError(error.DuplicateOption, Options.parse(&.{ "--beat-clock", "--cycle-bars", "4", "--cycle-bars", "8" }));
}

test "FX and beat sources are opt-in and capture modes validate routing" {
    const defaults = try Options.parse(&.{});
    try std.testing.expect(!defaults.fx.enabled() and !defaults.audio and !defaults.test_beat and defaults.beat_clock == null);
    const wallpaper = try Options.parse(&.{ "--screensaver", "--audio", "--audio-app", "Paper App A", "--beat-pulse", "0.25", "--beat-glow", "1", "--vignette", "0.0" });
    try std.testing.expectEqualStrings("Paper App A", wallpaper.audio_app.?);
    try std.testing.expectEqual(fx.Settings{ .pulse = 0.25, .glow = 1 }, wallpaper.fx);
    try std.testing.expectEqual(AudioSource.mic, (try Options.parse(&.{ "--audio", "--audio-source", "mic" })).audio_source);
    _ = try Options.parse(&.{ "--beat-clock", "--status-fd", "3", "--live-control" });
    _ = try Options.parse(&.{ "--preview-live", "--test-beat", "--vignette", "1" });
    _ = try Options.parse(&.{ "--export-still-png", "still.png", "--beat-clock", "--beat-pulse", "1" });
    _ = try Options.parse(&.{ "--render-frames", "10x10", "--frames", "1", "--test-beat", "--beat-glow", "1" });
    for ([_][]const [:0]const u8{
        &.{ "--audio", "--test-beat" },                                 &.{ "--audio", "--beat-clock" },                                                    &.{ "--test-beat", "--beat-clock" },
        &.{ "--audio", "--audio-app", "app", "--audio-source", "mic" }, &.{ "--audio", "--audio-app", "app", "--test-beat" },                               &.{ "--preview-live", "--audio" },
        &.{ "--export-still-png", "a.png", "--audio" },                 &.{ "--render-frames", "10x10", "--frames", "2", "--audio", "--audio-app", "app" }, &.{ "--list-hacks", "--beat-pulse", "1" },
    }) |args| try std.testing.expectError(error.ConflictingOptions, Options.parse(args));
    try std.testing.expectError(error.AudioRequired, Options.parse(&.{ "--audio-app", "app" }));
    try std.testing.expectError(error.AudioRequired, Options.parse(&.{ "--audio-source", "mic" }));
    try std.testing.expectError(error.InvalidAudioSource, Options.parse(&.{ "--audio", "--audio-source", "auto" }));
    try std.testing.expectError(error.InvalidAudioAppName, Options.parse(&.{ "--audio", "--audio-app", "bad\napp" }));
    for ([_][:0]const u8{ "nan", "inf", "-0.1", "1e0", "0..4" }) |bad|
        try std.testing.expectError(error.InvalidNumber, Options.parse(&.{ "--vignette", bad }));
    for ([_][:0]const u8{ "2", "1.01", "01.00000000000000000001" }) |bad|
        try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--beat-glow", bad }));
}

test "transition-ms defaults to zero, parses 0..2000 bounds, and rejects conflicts" {
    const def = try Options.parse(&.{});
    try std.testing.expectEqual(@as(u16, 0), def.transition_ms);

    const zero = try Options.parse(&.{ "--transition-ms", "0" });
    try std.testing.expectEqual(@as(u16, 0), zero.transition_ms);

    const live = try Options.parse(&.{ "--transition-ms", "400", "--status-fd", "3", "--live-control" });
    try std.testing.expectEqual(@as(u16, 400), live.transition_ms);
    try std.testing.expect(live.control);

    const cycling = try Options.parse(&.{ "--random-hack", "--cycle-seconds", "10", "--transition-ms", "2000", "--screensaver" });
    try std.testing.expectEqual(@as(u16, 2000), cycling.transition_ms);

    const beat = try Options.parse(&.{ "--beat-clock", "--cycle-bars", "4", "--transition-ms", "250" });
    try std.testing.expectEqual(@as(u16, 250), beat.transition_ms);

    for ([_][:0]const u8{ "2001", "5000", "65535", "999999999" }) |bad| {
        try std.testing.expectError(error.OutOfRange, Options.parse(&.{ "--transition-ms", bad }));
    }
    for ([_][:0]const u8{ "-1", "+100", "10.5", "abc", "nan" }) |bad| {
        try std.testing.expectError(error.InvalidNumber, Options.parse(&.{ "--transition-ms", bad }));
    }
    try std.testing.expectError(error.MissingValue, Options.parse(&.{"--transition-ms"}));
    try std.testing.expectError(error.MissingValue, Options.parse(&.{ "--transition-ms", "" }));
    try std.testing.expectError(error.MissingValue, Options.parse(&.{ "--transition-ms", "--fps", "30" }));
    try std.testing.expectError(error.DuplicateOption, Options.parse(&.{ "--transition-ms", "100", "--transition-ms", "200" }));

    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--list-hacks", "--transition-ms", "100" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--list-hacks-json", "--transition-ms", "100" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--help", "--transition-ms", "100" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--preview-live", "--transition-ms", "100" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--export-still-png", "a.png", "--transition-ms", "100" }));
    try std.testing.expectError(error.ConflictingOptions, Options.parse(&.{ "--render-frames", "64x64", "--frames", "1", "--transition-ms", "100" }));
}
