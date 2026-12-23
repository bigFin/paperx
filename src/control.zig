// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const catalog = @import("catalog.zig");
const decimal = @import("cli.zig").decimal;
pub const limit = 4096;

pub const Line = struct {
    text: []const u8,
    overflow: bool = false,

    pub fn sequence(l: Line) ?[]const u8 {
        var tok = std.mem.tokenizeAny(u8, l.text, " \t\r");
        _ = tok.next() orelse return null;
        const seq = tok.next() orelse return null;
        if (l.overflow and tok.index == l.text.len) return null;
        const unsigned = if (seq[0] == '+' or seq[0] == '-') seq[1..] else seq;
        return if (decimal(unsigned)) seq else null;
    }

    pub fn parse(l: Line) !*const catalog.Hack {
        if (l.overflow or l.text.len > limit) return error.LineTooLong;
        const text = if (std.mem.endsWith(u8, l.text, "\r")) l.text[0 .. l.text.len - 1] else l.text;
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        for (text) |ch| if ((ch < 32 and ch != '\t') or ch == 127) return error.InvalidCharacter;
        if (l.sequence() == null) return error.InvalidSequence;
        var tok = std.mem.tokenizeAny(u8, text, " \t");
        if (!std.mem.eql(u8, tok.next().?, "HACK")) return error.UnknownCommand;
        _ = tok.next();
        const id = tok.next() orelse return error.MissingHack;
        if (tok.next() != null) return error.ExtraArguments;
        return catalog.find(id) orelse error.UnknownHack;
    }
};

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
    try std.testing.expectEqualStrings("glmatrix", (try line.parse()).id);
    try std.testing.expectError(error.UnknownHack, (Line{ .text = "HACK 2 ../bsod" }).parse());
    try std.testing.expectError(error.ExtraArguments, (Line{ .text = "HACK 1 bsod --root" }).parse());
    try std.testing.expectError(error.InvalidSequence, (Line{ .text = "HACK + bsod" }).parse());
    try std.testing.expectError(error.InvalidCharacter, (Line{ .text = "HACK 1\r bsod" }).parse());
}

test "live command drains oversized lines and preserves the next command" {
    var reader: Reader = .{};
    for ("HACK 1 " ++ "a" ** (limit * 2)) |b| try std.testing.expect(reader.push(b) == null);
    const line = reader.push('\n').?;
    try std.testing.expectEqualStrings("1", line.sequence().?);
    try std.testing.expectError(error.LineTooLong, line.parse());
    for ("HACK 2 xmatrix") |b| try std.testing.expect(reader.push(b) == null);
    try std.testing.expectEqualStrings("xmatrix", (try reader.push('\n').?.parse()).id);
}
