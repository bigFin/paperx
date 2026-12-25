// SPDX-License-Identifier: GPL-3.0-only
// App matching adapted from PaperPipes (GPL-3.0-only).
const std = @import("std");
const unicode = @cImport(@cInclude("utf8proc.h"));

pub const Mode = enum(c_int) { app, sink, mic };

export fn paper_pw_prefer(rank: c_int, serial: u64, old_rank: c_int, old_serial: u64) c_int {
    return @intFromBool(rank >= 0 and (old_rank < 0 or rank < old_rank or (rank == old_rank and serial < old_serial)));
}

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    for (name) |byte| if (std.ascii.isControl(byte)) return false;
    return true;
}

fn field(value: std.json.Value, key: []const u8) std.json.Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn text(value: std.json.Value, key: []const u8) []const u8 {
    const v = field(value, key);
    return if (v == .string) v.string else "";
}

fn serialOf(props: std.json.Value) ?u64 {
    const value = field(props, "object.serial");
    const digits = switch (value) {
        .number_string => value.number_string,
        .string => value.string,
        else => return null,
    };
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
    const serial = std.fmt.parseInt(u64, digits, 10) catch return null;
    return if (serial == 0) null else serial;
}

const Folded = struct {
    bytes: []const u8,
    owned: ?[*]u8 = null,

    fn init(bytes: []const u8) !Folded {
        for (bytes) |byte| {
            if (byte >= 128) break;
        } else return .{ .bytes = bytes };
        var dest: [*c]u8 = null;
        const len = unicode.utf8proc_map(bytes.ptr, @intCast(bytes.len), &dest, unicode.UTF8PROC_CASEFOLD);
        // CLI names are byte strings. Keep ASCII case matching for non-UTF-8
        // input, which is not prohibited by the CLI's name validation.
        if (len == unicode.UTF8PROC_ERROR_INVALIDUTF8) return .{ .bytes = bytes };
        if (len < 0) return error.CaseFoldFailed;
        return .{ .bytes = dest[0..@intCast(len)], .owned = dest };
    }

    fn deinit(self: Folded) void {
        if (self.owned) |buf| std.c.free(buf);
    }
};

const Matcher = struct {
    needle: Folded,

    fn rank(self: Matcher, fields: [3][]const u8) !?u8 {
        var best: ?u8 = null;
        for (fields, 0..) |field_value, i| {
            const candidate = try Folded.init(field_value);
            defer candidate.deinit();
            if (std.ascii.eqlIgnoreCase(candidate.bytes, self.needle.bytes)) return @intCast(i);
            if (best == null and std.ascii.indexOfIgnoreCase(candidate.bytes, self.needle.bytes) != null)
                best = @intCast(i + 3);
        }
        return best;
    }
};

pub const Capture = struct {
    pub const routing_warning = "per-app PipeWire capture refused: {s} can override stream routing; unset it to use --audio-app";
    const Stop = *const fn (*anyopaque) bool;
    const Target = *const fn (*anyopaque, ?u64) void;
    const Pcm = *const fn (*anyopaque, []const u8) void;
    extern fn paper_pw_run(
        *Capture,
        Mode,
        *const fn (*Capture, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8) callconv(.c) c_int,
        *const fn (*Capture) callconv(.c) c_int,
        *const fn (*Capture, u64) callconv(.c) void,
        *const fn (*Capture, ?[*]const u8, usize) callconv(.c) void,
        *?[*:0]const u8,
    ) c_int;
    extern fn paper_pw_routing_override() ?[*:0]const u8;

    matcher: Matcher,
    user: *anyopaque,
    stop: Stop,
    target: Target,
    pcm: Pcm,

    pub fn routingOverride() ?[]const u8 {
        return if (paper_pw_routing_override()) |key| std.mem.span(key) else null;
    }

    /// Blocks on the capture thread until stopped, or returns the name of a
    /// routing variable that prevented capture. Events are delivered here.
    pub fn run(mode: Mode, name: []const u8, user: *anyopaque, stop: Stop, target: Target, pcm: Pcm) !?[]const u8 {
        if (mode == .app and !validName(name)) return error.InvalidAudioAppName;
        const needle = try Folded.init(name);
        defer needle.deinit();
        var session = Capture{ .matcher = .{ .needle = needle }, .user = user, .stop = stop, .target = target, .pcm = pcm };
        var blocked: ?[*:0]const u8 = null;
        const result = paper_pw_run(&session, mode, onRank, onStop, onTarget, onPcm, &blocked);
        if (blocked) |key| return std.mem.span(key);
        if (result != 0) return error.PipeWireLibraryUnavailable;
        return null;
    }

    fn onRank(self: *Capture, app: ?[*:0]const u8, binary: ?[*:0]const u8, node: ?[*:0]const u8) callconv(.c) c_int {
        const fields = [3][]const u8{
            if (app) |value| std.mem.span(value) else "",
            if (binary) |value| std.mem.span(value) else "",
            if (node) |value| std.mem.span(value) else "",
        };
        return if (self.matcher.rank(fields) catch null) |rank| rank else -1;
    }

    fn onStop(self: *Capture) callconv(.c) c_int {
        return @intFromBool(self.stop(self.user));
    }

    fn onTarget(self: *Capture, serial: u64) callconv(.c) void {
        self.target(self.user, if (serial == 0) null else serial);
    }

    fn onPcm(self: *Capture, bytes: ?[*]const u8, len: usize) callconv(.c) void {
        self.pcm(self.user, if (bytes) |data| data[0..len] else &.{});
    }
};

// JSON fixtures exercise the ranker with snapshots in the same shape as
// pw-dump. Live app capture never invokes pw-dump or reuses a snapshot.
pub fn selectSerial(allocator: std.mem.Allocator, output: []const u8, name: []const u8) !?u64 {
    if (!validName(name)) return error.InvalidAudioAppName;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, output, .{ .parse_numbers = false });
    defer parsed.deinit();
    if (parsed.value != .array) return error.InvalidNodeList;
    const needle = try Folded.init(name);
    defer needle.deinit();
    const matcher: Matcher = .{ .needle = needle };

    var best: ?u64 = null;
    var best_rank: c_int = -1;
    for (parsed.value.array.items) |node| {
        if (!std.mem.eql(u8, text(node, "type"), "PipeWire:Interface:Node")) continue;
        const props = field(field(node, "info"), "props");
        if (!std.mem.eql(u8, text(props, "media.class"), "Stream/Output/Audio")) continue;
        const serial = serialOf(props) orelse continue;
        const rank = (try matcher.rank(.{ text(props, "application.name"), text(props, "application.process.binary"), text(props, "node.name") })) orelse continue;
        if (paper_pw_prefer(rank, serial, best_rank, best orelse 0) != 0) {
            best = serial;
            best_rank = rank;
        }
    }
    return best;
}

test "Unicode case folding handles both accented characters and expansions" {
    const a = std.testing.allocator;
    const json =
        \\ [{"type":"PipeWire:Interface:Node","info":{"props":{"media.class":"Stream/Output/Audio","node.name":"Café Straße","object.serial":31}}}]
    ;
    try std.testing.expectEqual(@as(?u64, 31), try selectSerial(a, json, "CAFÉ STRASSE"));
    try std.testing.expectEqual(@as(?u64, 31), try selectSerial(a, json, "É STRASS"));
    try std.testing.expectEqual(@as(?u64, null), try selectSerial(a, json, "\xff"));
}

test "app names are limited by bytes and reject ASCII control characters" {
    try std.testing.expect(!validName(""));
    try std.testing.expect(validName("é" ** 64));
    try std.testing.expect(!validName("é" ** 64 ++ "x"));
    for (0..128) |i| {
        const ch: u8 = @intCast(i);
        try std.testing.expectEqual(i >= 32 and i != 127, validName(&.{ 'a', ch }));
    }
}

test "selects all six matching ranks in order, then the lowest serial" {
    const fixtures = [_][]const u8{
        \\{"application.name":"App A","object.serial":20}
        ,
        \\{"application.name":"APP A","object.serial":"19"}
        ,
        \\{"application.process.binary":"app a","object.serial":12}
        ,
        \\{"node.name":"APP A","application.name":"more App A","object.serial":11}
        ,
        \\{"application.name":"prefix App A suffix","object.serial":10}
        ,
        \\{"application.process.binary":"prefix App A","object.serial":9}
        ,
        \\{"node.name":"prefix App A","object.serial":8}
        ,
    };
    const expected = [_]u64{ 19, 19, 12, 11, 10, 9, 8 };
    const a = std.testing.allocator;
    for (expected, 0..) |want, i| {
        var json: std.ArrayList(u8) = .empty;
        defer json.deinit(a);
        try json.append(a, '[');
        for (fixtures[i..], 0..) |props, j| {
            if (j != 0) try json.append(a, ',');
            try json.print(a, "{{\"type\":\"PipeWire:Interface:Node\",\"info\":{{\"props\":{{\"media.class\":\"Stream/Output/Audio\",{s}}}}}}}", .{props[1 .. props.len - 1]});
        }
        try json.append(a, ']');
        try std.testing.expectEqual(@as(?u64, want), try selectSerial(a, json.items, "aPp a"));
    }
}

test "no sink, microphone, recording stream, non-node or invalid serial can match" {
    const a = std.testing.allocator;
    const json =
        \\ [null, {"type":"PipeWire:Interface:Node"},
        \\ {"type":"PipeWire:Interface:Node","info":{"props":{"media.class":"Audio/Source","node.name":"app","object.serial":1}}},
        \\ {"type":"PipeWire:Interface:Node","info":{"props":{"media.class":"Audio/Source/Virtual","node.name":"app","object.serial":2}}},
        \\ {"type":"PipeWire:Interface:Node","info":{"props":{"media.class":"Audio/Sink","node.name":"app","object.serial":3}}},
        \\ {"type":"PipeWire:Interface:Node","info":{"props":{"media.class":"Stream/Input/Audio","node.name":"app","object.serial":4}}},
        \\ {"type":"PipeWire:Interface:Device","info":{"props":{"media.class":"Stream/Output/Audio","node.name":"app","object.serial":5}}},
        \\ {"type":"PipeWire:Interface:Node","info":{"props":{"media.class":"Stream/Output/Audio","node.name":"app","object.serial":0}}},
        \\ {"type":"PipeWire:Interface:Node","info":{"props":{"media.class":"Stream/Output/Audio","node.name":"app","object.serial":"6_0"}}},
        \\ {"type":"PipeWire:Interface:Node","info":{"props":{"media.class":"Stream/Output/Audio","node.name":"app","object.serial":7.0}}},
        \\ {"type":"PipeWire:Interface:Node","info":{"props":{"media.class":"Stream/Output/Audio","application.name":true,"node.name":"other","object.serial":8}}}]
    ;
    try std.testing.expectEqual(@as(?u64, null), try selectSerial(a, json, "app"));
    try std.testing.expectEqual(@as(?u64, 8), try selectSerial(a, json, "other"));
    try std.testing.expectEqual(@as(?u64, null), try selectSerial(a, "[]", "app"));
    try std.testing.expectError(error.InvalidNodeList, selectSerial(a, "{}", "app"));
    try std.testing.expectError(error.UnexpectedEndOfInput, selectSerial(a, "[", "app"));
}
