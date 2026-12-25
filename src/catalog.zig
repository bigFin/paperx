// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const gen = @import("catalog_gen");
pub const Hack = gen.Hack;
pub const all = gen.hacks;

pub fn valid(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id, 0..) |ch, i| {
        if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or (i > 0 and (ch == '-' or ch == '_')))) return false;
    }
    return true;
}

pub fn find(id: []const u8) ?*const Hack {
    if (!valid(id)) return null;
    var low: usize = 0;
    var high: usize = all.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        switch (std.mem.order(u8, id, all[mid].id)) {
            .lt => high = mid,
            .gt => low = mid + 1,
            .eq => return &all[mid],
        }
    }
    return null;
}

pub fn random(exclude: ?*const Hack) *const Hack {
    comptime std.debug.assert(all.len > 0);
    if (exclude) |current| {
        if (all.len > 1) {
            const pick = std.crypto.random.uintLessThan(usize, all.len - 1);
            var seen: usize = 0;
            for (all) |*h| {
                if (h == current) continue;
                if (seen == pick) return h;
                seen += 1;
            }
        }
    }
    return &all[std.crypto.random.uintLessThan(usize, all.len)];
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
