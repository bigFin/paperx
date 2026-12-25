// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const catalog = @import("catalog.zig");
const cli = @import("cli.zig");
const effects = @import("fx.zig");
pub const limit = 4096;

const FxUpdate = struct {
    const Key = enum { pulse, glow, vignette };
    values: std.EnumArray(Key, ?f32) = .initFill(null),

    pub fn applied(update: FxUpdate, settings: effects.Settings) effects.Settings {
        var result = settings;
        inline for (std.meta.fields(Key)) |field| {
            if (update.values.get(@enumFromInt(field.value))) |value| @field(result, field.name) = value;
        }
        return result;
    }
};

pub const Command = union(enum) {
    hack: *const catalog.Hack,
    fps: u8,
    scale: f64,
    transition: u16,
    fx: FxUpdate,
};

pub const Line = struct {
    text: []const u8,
    overflow: bool = false,

    pub fn sequence(l: Line) ?[]const u8 {
        var tok = std.mem.tokenizeAny(u8, l.text, " \t\r");
        _ = tok.next() orelse return null;
        const seq = tok.next() orelse return null;
        if (l.overflow and tok.index == l.text.len) return null;
        const unsigned = if (seq[0] == '+' or seq[0] == '-') seq[1..] else seq;
        return if (cli.decimal(unsigned)) seq else null;
    }

    pub fn parse(l: Line) !Command {
        if (l.overflow or l.text.len > limit) return error.LineTooLong;
        const text = if (std.mem.endsWith(u8, l.text, "\r")) l.text[0 .. l.text.len - 1] else l.text;
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        for (text) |ch| if ((ch < 32 and ch != '\t') or ch == 127) return error.InvalidCharacter;
        if (l.sequence() == null) return error.InvalidSequence;
        var tok = std.mem.tokenizeAny(u8, text, " \t");
        const cmd = tok.next().?;
        _ = tok.next();
        if (std.mem.eql(u8, cmd, "HACK")) {
            const id = tok.next() orelse return error.MissingHack;
            if (tok.next() != null) return error.ExtraArguments;
            return .{ .hack = catalog.find(id) orelse return error.UnknownHack };
        }
        if (std.mem.eql(u8, cmd, "FPS")) {
            const val = tok.next() orelse return error.MissingFps;
            if (tok.next() != null) return error.ExtraArguments;
            return .{ .fps = try cli.parseFps(val) };
        }
        if (std.mem.eql(u8, cmd, "SCALE")) {
            const val = tok.next() orelse return error.MissingScale;
            if (tok.next() != null) return error.ExtraArguments;
            return .{ .scale = try cli.parseScale(val) };
        }
        if (std.mem.eql(u8, cmd, "TRANSITION")) {
            const val = tok.next() orelse return error.MissingTransition;
            if (tok.next() != null) return error.ExtraArguments;
            return .{ .transition = try cli.parseTransitionMs(val) };
        }
        if (std.mem.eql(u8, cmd, "FX")) {
            var update: FxUpdate = .{};
            var arg = tok.next() orelse return error.MissingFx;
            while (true) {
                const sep = std.mem.indexOfScalar(u8, arg, '=') orelse return error.InvalidFxAssignment;
                const key = std.meta.stringToEnum(FxUpdate.Key, arg[0..sep]) orelse return error.UnknownFxKey;
                if (update.values.get(key) != null) return error.DuplicateFxKey;
                update.values.set(key, try effects.parseAmount(arg[sep + 1 ..]));
                arg = tok.next() orelse break;
            }
            return .{ .fx = update };
        }
        return error.UnknownCommand;
    }
};

test "FX updates any subset atomically and rejects invalid assignments" {
    var settings: effects.Settings = .{ .glow = 0.25 };
    const apply = struct {
        fn run(current: *effects.Settings, text: []const u8) !void {
            current.* = (try (Line{ .text = text }).parse()).fx.applied(current.*);
        }
    }.run;
    try apply(&settings, "FX 1 pulse=1 vignette=0.5");
    const expected: effects.Settings = .{ .pulse = 1, .glow = 0.25, .vignette = 0.5 };
    try std.testing.expectEqual(expected, settings);
    for ([_]struct { line: []const u8, err: anyerror }{
        .{ .line = "FX 2", .err = error.MissingFx },
        .{ .line = "FX 2 pulse=0 fade=0", .err = error.UnknownFxKey },
        .{ .line = "FX 2 pulse=0 glow=2", .err = error.OutOfRange },
        .{ .line = "FX 2 pulse=0 glow=nan", .err = error.InvalidNumber },
        .{ .line = "FX 2 pulse=0 pulse=1", .err = error.DuplicateFxKey },
        .{ .line = "FX 2 pulse=0 vignette", .err = error.InvalidFxAssignment },
    }) |case| {
        try std.testing.expectError(case.err, apply(&settings, case.line));
        try std.testing.expectEqual(expected, settings);
    }
    try apply(&settings, "FX +03 pulse=0 glow=0 vignette=0\r");
    try std.testing.expect(!settings.enabled());
}

pub const Reader = struct {
    bytes: [limit + 1]u8 = undefined,
    len: usize = 0,

    pub fn push(r: *Reader, byte: u8) ?Line {
        if (byte == '\n') {
            defer r.len = 0;
            return .{ .text = r.bytes[0..r.len], .overflow = r.len > limit };
        }
        if (r.len < r.bytes.len) {
            r.bytes[r.len] = byte;
            r.len += 1;
        }
        return null;
    }
};

test "live command checks catalog, arity, controls and sequences" {
    const line: Line = .{ .text = "HACK -001 glmatrix\r" };
    try std.testing.expectEqualStrings("-001", line.sequence().?);
    try std.testing.expectEqualStrings("glmatrix", (try line.parse()).hack.id);
    try std.testing.expectError(error.UnknownHack, (Line{ .text = "HACK 2 ../bsod" }).parse());
    try std.testing.expectError(error.ExtraArguments, (Line{ .text = "HACK 1 bsod --root" }).parse());
    try std.testing.expectError(error.InvalidSequence, (Line{ .text = "HACK + bsod" }).parse());
    try std.testing.expectError(error.InvalidCharacter, (Line{ .text = "HACK 1\r bsod" }).parse());
    try std.testing.expectError(error.InvalidUtf8, (Line{ .text = "HACK 1 \xff" }).parse());
    try std.testing.expectError(error.UnknownCommand, (Line{ .text = "NOPE 1 foo" }).parse());
}

test "live FPS and SCALE commands validate ranges, arity, sequences, and control chars" {
    try std.testing.expectEqual(@as(u8, 1), (try (Line{ .text = "FPS 1 1" }).parse()).fps);
    try std.testing.expectEqual(@as(u8, 60), (try (Line{ .text = "FPS +42 60\r" }).parse()).fps);
    try std.testing.expectError(error.MissingFps, (Line{ .text = "FPS 1" }).parse());
    try std.testing.expectError(error.ExtraArguments, (Line{ .text = "FPS 1 30 extra" }).parse());
    try std.testing.expectError(error.OutOfRange, (Line{ .text = "FPS 1 0" }).parse());
    try std.testing.expectError(error.OutOfRange, (Line{ .text = "FPS 1 61" }).parse());
    try std.testing.expectError(error.OutOfRange, (Line{ .text = "FPS 1 300" }).parse());
    try std.testing.expectError(error.InvalidNumber, (Line{ .text = "FPS 1 -5" }).parse());
    try std.testing.expectError(error.InvalidNumber, (Line{ .text = "FPS 1 12.5" }).parse());
    try std.testing.expectError(error.InvalidSequence, (Line{ .text = "FPS abc 30" }).parse());
    try std.testing.expectError(error.InvalidCharacter, (Line{ .text = "FPS 1 30\x00" }).parse());

    try std.testing.expectEqual(@as(f64, 0.25), (try (Line{ .text = "SCALE 2 0.25" }).parse()).scale);
    try std.testing.expectEqual(@as(f64, 0.75), (try (Line{ .text = "SCALE -3 0.75\r" }).parse()).scale);
    try std.testing.expectEqual(@as(f64, 1.0), (try (Line{ .text = "SCALE 4 1.0" }).parse()).scale);
    try std.testing.expectEqual(@as(f64, 1.0), (try (Line{ .text = "SCALE 5 1" }).parse()).scale);
    try std.testing.expectError(error.MissingScale, (Line{ .text = "SCALE 1" }).parse());
    try std.testing.expectError(error.ExtraArguments, (Line{ .text = "SCALE 1 0.5 extra" }).parse());
    try std.testing.expectError(error.OutOfRange, (Line{ .text = "SCALE 1 0.24" }).parse());
    try std.testing.expectError(error.OutOfRange, (Line{ .text = "SCALE 1 1.01" }).parse());
    try std.testing.expectError(error.InvalidNumber, (Line{ .text = "SCALE 1 nan" }).parse());
    try std.testing.expectError(error.InvalidNumber, (Line{ .text = "SCALE 1 1e0" }).parse());
    try std.testing.expectError(error.InvalidNumber, (Line{ .text = "SCALE 1 -0.5" }).parse());
    try std.testing.expectError(error.InvalidSequence, (Line{ .text = "SCALE - 0.5" }).parse());
    try std.testing.expectError(error.InvalidUtf8, (Line{ .text = "SCALE 1 \xfe" }).parse());

    try std.testing.expectEqual(@as(u16, 0), (try (Line{ .text = "TRANSITION 6 0" }).parse()).transition);
    try std.testing.expectEqual(@as(u16, 400), (try (Line{ .text = "TRANSITION +7 400\r" }).parse()).transition);
    try std.testing.expectEqual(@as(u16, 2000), (try (Line{ .text = "TRANSITION -8 2000" }).parse()).transition);
    try std.testing.expectError(error.MissingTransition, (Line{ .text = "TRANSITION 1" }).parse());
    try std.testing.expectError(error.ExtraArguments, (Line{ .text = "TRANSITION 1 400 extra" }).parse());
    try std.testing.expectError(error.OutOfRange, (Line{ .text = "TRANSITION 1 2001" }).parse());
    try std.testing.expectError(error.OutOfRange, (Line{ .text = "TRANSITION 1 999999" }).parse());
    try std.testing.expectError(error.InvalidNumber, (Line{ .text = "TRANSITION 1 -1" }).parse());
    try std.testing.expectError(error.InvalidNumber, (Line{ .text = "TRANSITION 1 +100" }).parse());
    try std.testing.expectError(error.InvalidNumber, (Line{ .text = "TRANSITION 1 12.5" }).parse());
    try std.testing.expectError(error.InvalidNumber, (Line{ .text = "TRANSITION 1 nan" }).parse());
    try std.testing.expectError(error.InvalidSequence, (Line{ .text = "TRANSITION nope 400" }).parse());
    try std.testing.expectError(error.InvalidCharacter, (Line{ .text = "TRANSITION 1 400\x00" }).parse());
}

test "live command drains oversized lines and preserves the next command" {
    var reader: Reader = .{};
    for ("HACK 1 " ++ "a" ** (limit * 2)) |b| try std.testing.expect(reader.push(b) == null);
    const line = reader.push('\n').?;
    try std.testing.expectEqualStrings("1", line.sequence().?);
    try std.testing.expectError(error.LineTooLong, line.parse());
    for ("HACK 2 xmatrix") |b| try std.testing.expect(reader.push(b) == null);
    try std.testing.expectEqualStrings("xmatrix", (try reader.push('\n').?.parse()).hack.id);
    for ("FPS 3 " ++ "9" ** (limit * 2)) |b| try std.testing.expect(reader.push(b) == null);
    const fps_line = reader.push('\n').?;
    try std.testing.expectEqualStrings("3", fps_line.sequence().?);
    try std.testing.expectError(error.LineTooLong, fps_line.parse());
    for ("SCALE 4 0.5") |b| try std.testing.expect(reader.push(b) == null);
    try std.testing.expectEqual(@as(f64, 0.5), (try reader.push('\n').?.parse()).scale);
}
