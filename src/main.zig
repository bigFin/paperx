// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const os = @import("os.zig");
const cli = @import("cli.zig");

fn run() !void {
    const args = try std.process.argsAlloc(os.alloc);
    defer std.process.argsFree(os.alloc, args);
    const opts = try cli.Options.parse(args[1..]);
    try os.initSignals(opts.mode == .preview);
    const supervises = opts.mode != .list and opts.mode != .help;
    const supervisor = @import("supervisor.zig");
    if (supervises) try supervisor.init();
    defer if (supervises) supervisor.finish();
    switch (opts.mode) {
        .help => try os.all(1, cli.usage),
        .list => {
            var line: [8192]u8 = undefined;
            for (@import("catalog.zig").all) |h| try os.all(1, try std.fmt.bufPrint(&line, "{s}\t{s}\t{s}\n", .{ h.id, h.label, h.description }));
        },
        .wallpaper => try @import("live.zig").run(opts),
        .still, .preview => try @import("headless.zig").run(opts),
    }
}

pub fn main() void {
    run() catch |err| {
        if (os.stopping()) return;
        std.log.err("paperx: {s}", .{@errorName(err)});
        std.process.exit(1);
    };
}

test {
    _ = @import("catalog.zig");
    _ = @import("cli.zig");
    _ = @import("control.zig");
    _ = @import("shm.zig");
    _ = @import("session.zig");
    _ = @import("supervisor.zig");
    _ = @import("xcapture.zig");
}
