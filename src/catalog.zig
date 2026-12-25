// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const gen = @import("catalog_gen");
pub const HackCategory = gen.HackCategory;
pub const Hack = gen.Hack;
pub const all = gen.hacks;

pub const Category = enum {
    all,
    @"2d",
    gl,

    pub fn matches(self: Category, hack: *const Hack) bool {
        return switch (self) {
            .all => true,
            .@"2d" => hack.category == .@"2d",
            .gl => hack.category == .gl,
        };
    }
};

pub const Excluded = std.StaticBitSet(all.len);

pub const Filter = struct {
    category: Category = .all,
    excluded: Excluded = .initEmpty(),

    pub fn allowsIndex(self: Filter, idx: usize) bool {
        return !self.excluded.isSet(idx) and self.category.matches(&all[idx]);
    }

    pub fn allows(self: Filter, hack: *const Hack) bool {
        const idx = indexOf(hack) orelse return false;
        return self.allowsIndex(idx);
    }

    pub fn count(self: Filter) usize {
        var total: usize = 0;
        for (0..all.len) |i| {
            if (self.allowsIndex(i)) total += 1;
        }
        return total;
    }

    pub fn random(self: Filter, exclude: ?*const Hack) ?*const Hack {
        var candidates: usize = 0;
        for (all, 0..) |*h, i| {
            if (!self.allowsIndex(i) or h == exclude) continue;
            candidates += 1;
        }
        if (candidates == 0) return null;
        const pick = std.crypto.random.uintLessThan(usize, candidates);
        var seen: usize = 0;
        for (all, 0..) |*h, i| {
            if (!self.allowsIndex(i) or h == exclude) continue;
            if (seen == pick) return h;
            seen += 1;
        }
        unreachable;
    }
};

pub fn parseCategory(value: []const u8) !Category {
    return std.meta.stringToEnum(Category, value) orelse error.InvalidCategory;
}

pub fn parseExcluded(csv: []const u8) !Excluded {
    if (csv.len == 0) return error.EmptyExcludeList;
    var set: Excluded = .initEmpty();
    var parts = std.mem.splitScalar(u8, csv, ',');
    while (parts.next()) |item| {
        if (item.len == 0) return error.EmptyExcludeHack;
        const idx = findIndex(item) orelse return error.UnknownHack;
        set.set(idx);
    }
    if (set.count() >= all.len) return error.TooManyExcludedHacks;
    return set;
}

pub fn categoryName(cat: HackCategory) []const u8 {
    return switch (cat) {
        .@"2d" => "2d",
        .gl => "gl",
    };
}

fn indexOf(hack: *const Hack) ?usize {
    const start = @intFromPtr(all.ptr);
    const ptr = @intFromPtr(hack);
    if (ptr < start) return null;
    const offset = ptr - start;
    if (offset % @sizeOf(Hack) != 0) return null;
    const idx = offset / @sizeOf(Hack);
    return if (idx < all.len) idx else null;
}

pub fn valid(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id, 0..) |ch, i| {
        if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or (i > 0 and (ch == '-' or ch == '_')))) return false;
    }
    return true;
}

pub fn findIndex(id: []const u8) ?usize {
    if (!valid(id)) return null;
    var low: usize = 0;
    var high: usize = all.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        switch (std.mem.order(u8, id, all[mid].id)) {
            .lt => high = mid,
            .gt => low = mid + 1,
            .eq => return mid,
        }
    }
    return null;
}

pub fn find(id: []const u8) ?*const Hack {
    return if (findIndex(id)) |idx| &all[idx] else null;
}

pub fn random(exclude: ?*const Hack) *const Hack {
    comptime std.debug.assert(all.len > 0);
    return (Filter{}).random(exclude).?;
}

fn appendJsonString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: []const u8) !void {
    try out.append(allocator, '"');
    for (value) |ch| switch (ch) {
        '"' => try out.appendSlice(allocator, "\\\""),
        '\\' => try out.appendSlice(allocator, "\\\\"),
        0x08 => try out.appendSlice(allocator, "\\b"),
        0x0c => try out.appendSlice(allocator, "\\f"),
        '\n' => try out.appendSlice(allocator, "\\n"),
        '\r' => try out.appendSlice(allocator, "\\r"),
        '\t' => try out.appendSlice(allocator, "\\t"),
        0x00...0x07, 0x0b, 0x0e...0x1f => {
            var esc: [6]u8 = undefined;
            _ = try std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{ch});
            try out.appendSlice(allocator, &esc);
        },
        else => try out.append(allocator, ch),
    };
    try out.append(allocator, '"');
}

pub fn formatJson(allocator: std.mem.Allocator, category: Category) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '[');
    var first = true;
    for (all) |*h| {
        if (!category.matches(h)) continue;
        if (!first) try out.append(allocator, ',');
        first = false;
        try out.appendSlice(allocator, "{\"id\":");
        try appendJsonString(&out, allocator, h.id);
        try out.appendSlice(allocator, ",\"label\":");
        try appendJsonString(&out, allocator, h.label);
        try out.appendSlice(allocator, ",\"description\":");
        try appendJsonString(&out, allocator, h.description);
        try out.appendSlice(allocator, ",\"category\":");
        try appendJsonString(&out, allocator, categoryName(h.category));
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "]\n");
    return out.toOwnedSlice(allocator);
}

test "generated catalog is sorted, safe, complete, and excludes utilities" {
    var prev: []const u8 = "";
    for (all) |*hack| {
        try std.testing.expect(valid(hack.id));
        try std.testing.expect(std.mem.order(u8, prev, hack.id) == .lt);
        try std.testing.expect(find(hack.id) == hack);
        for ([_][]const u8{ hack.label, hack.description }) |s| {
            try std.testing.expect(s.len > 0);
            for (s) |ch| try std.testing.expect(ch >= 32 and ch != 127);
        }
        prev = hack.id;
    }
    for ([_][]const u8{ "../xmatrix", "Xmatrix", "-xmatrix", "vidwhacker", "webcollage", "xscreensaver-gfx" }) |id| try std.testing.expect(find(id) == null);
    try std.testing.expect(find("glmatrix").?.gl);
    try std.testing.expect(!find("xmatrix").?.gl);
}

test "random hack selection returns catalog entries and avoids excluded hack" {
    const first = random(null);
    try std.testing.expect(find(first.id) == first);
    for (0..32) |_| {
        const next = random(first);
        try std.testing.expect(find(next.id) == next);
        try std.testing.expect(next != first);
    }
}

test "catalog categories partition all hacks and parseCategory validates names" {
    try std.testing.expectEqual(Category.all, try parseCategory("all"));
    try std.testing.expectEqual(Category.@"2d", try parseCategory("2d"));
    try std.testing.expectEqual(Category.gl, try parseCategory("gl"));
    for ([_][]const u8{ "", "ALL", "2D", "GL", "3d", "opengl", "x11" }) |bad| {
        try std.testing.expectError(error.InvalidCategory, parseCategory(bad));
    }

    var count_2d: usize = 0;
    var count_gl: usize = 0;
    for (all) |*h| {
        try std.testing.expectEqual(h.gl, h.category == .gl);
        if (h.category == .gl) count_gl += 1 else count_2d += 1;
    }
    try std.testing.expect(count_2d > 0 and count_gl > 0);
    try std.testing.expectEqual(all.len, count_2d + count_gl);
    try std.testing.expectEqual(count_2d, (Filter{ .category = .@"2d" }).count());
    try std.testing.expectEqual(count_gl, (Filter{ .category = .gl }).count());
    try std.testing.expectEqual(all.len, (Filter{ .category = .all }).count());
    try std.testing.expectEqual(HackCategory.gl, find("glmatrix").?.category);
    try std.testing.expectEqual(HackCategory.@"2d", find("xmatrix").?.category);
}

test "parseExcluded and Filter enforce exclusions and avoid panics when exhausted" {
    const set = try parseExcluded("xmatrix,bsod,xmatrix");
    try std.testing.expectEqual(@as(usize, 2), set.count());
    try std.testing.expect(set.isSet(findIndex("xmatrix").?));
    try std.testing.expect(set.isSet(findIndex("bsod").?));

    try std.testing.expectError(error.EmptyExcludeList, parseExcluded(""));
    for ([_][]const u8{ ",", "xmatrix,", ",xmatrix", "xmatrix,,bsod" }) |bad| {
        try std.testing.expectError(error.EmptyExcludeHack, parseExcluded(bad));
    }
    for ([_][]const u8{ "unknown", "vidwhacker", "../xmatrix", " xmatrix", "xmatrix,nope" }) |bad| {
        try std.testing.expectError(error.UnknownHack, parseExcluded(bad));
    }

    // Build CSV excluding every hack in the catalog -> TooManyExcludedHacks.
    var all_csv: std.ArrayList(u8) = .empty;
    defer all_csv.deinit(std.testing.allocator);
    for (all, 0..) |h, i| {
        if (i > 0) try all_csv.append(std.testing.allocator, ',');
        try all_csv.appendSlice(std.testing.allocator, h.id);
    }
    try std.testing.expectError(error.TooManyExcludedHacks, parseExcluded(all_csv.items));

    // Filter to gl category excluding all gl hacks except glmatrix.
    var gl_except_one: Excluded = .initEmpty();
    const glmatrix = find("glmatrix").?;
    for (all, 0..) |*h, i| {
        if (h.category == .gl and h != glmatrix) gl_except_one.set(i);
    }
    const single_gl: Filter = .{ .category = .gl, .excluded = gl_except_one };
    try std.testing.expectEqual(@as(usize, 1), single_gl.count());
    try std.testing.expectEqual(glmatrix, single_gl.random(null).?);
    try std.testing.expect(single_gl.random(glmatrix) == null);

    var all_gl_excluded = gl_except_one;
    all_gl_excluded.set(findIndex("glmatrix").?);
    const empty_gl: Filter = .{ .category = .gl, .excluded = all_gl_excluded };
    try std.testing.expectEqual(@as(usize, 0), empty_gl.count());
    try std.testing.expect(empty_gl.random(null) == null);

    // Category + exclusion random picks stay strictly within allowed subset.
    const two_d_filtered: Filter = .{ .category = .@"2d", .excluded = set };
    const phosphor = find("phosphor").?;
    for (0..32) |_| {
        const picked = two_d_filtered.random(phosphor).?;
        try std.testing.expectEqual(HackCategory.@"2d", picked.category);
        try std.testing.expect(picked != phosphor);
        try std.testing.expect(!std.mem.eql(u8, picked.id, "xmatrix"));
        try std.testing.expect(!std.mem.eql(u8, picked.id, "bsod"));
    }
}

test "formatJson outputs valid RFC 8259 JSON matching catalog categories and escapes special chars" {
    const JsonHack = struct {
        id: []const u8,
        label: []const u8,
        description: []const u8,
        category: []const u8,
    };

    const alloc = std.testing.allocator;
    const all_json = try formatJson(alloc, .all);
    defer alloc.free(all_json);
    try std.testing.expect(std.mem.endsWith(u8, all_json, "\n"));
    const parsed_all = try std.json.parseFromSlice([]const JsonHack, alloc, all_json, .{});
    defer parsed_all.deinit();
    try std.testing.expectEqual(all.len, parsed_all.value.len);
    for (all, parsed_all.value) |h, row| {
        try std.testing.expectEqualStrings(h.id, row.id);
        try std.testing.expectEqualStrings(h.label, row.label);
        try std.testing.expectEqualStrings(h.description, row.description);
        try std.testing.expectEqualStrings(categoryName(h.category), row.category);
    }

    const json_2d = try formatJson(alloc, .@"2d");
    defer alloc.free(json_2d);
    const parsed_2d = try std.json.parseFromSlice([]const JsonHack, alloc, json_2d, .{});
    defer parsed_2d.deinit();
    try std.testing.expectEqual((Filter{ .category = .@"2d" }).count(), parsed_2d.value.len);
    for (parsed_2d.value) |row| try std.testing.expectEqualStrings("2d", row.category);

    const json_gl = try formatJson(alloc, .gl);
    defer alloc.free(json_gl);
    const parsed_gl = try std.json.parseFromSlice([]const JsonHack, alloc, json_gl, .{});
    defer parsed_gl.deinit();
    try std.testing.expectEqual((Filter{ .category = .gl }).count(), parsed_gl.value.len);
    for (parsed_gl.value) |row| try std.testing.expectEqualStrings("gl", row.category);
    try std.testing.expectEqual(all.len, parsed_2d.value.len + parsed_gl.value.len);

    // Exercise control, quote, backslash, and UTF-8 escaping in appendJsonString.
    var escaped: std.ArrayList(u8) = .empty;
    defer escaped.deinit(alloc);
    const tricky = "a\"b\\c\n\r\t\x08\x0c\x00\x1fartère";
    try appendJsonString(&escaped, alloc, tricky);
    const decoded = try std.json.parseFromSlice([]const u8, alloc, escaped.items, .{});
    defer decoded.deinit();
    try std.testing.expectEqualStrings(tricky, decoded.value);
}
