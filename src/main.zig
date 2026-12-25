// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const os = @import("os.zig");
const cli = @import("cli.zig");

fn run() !void {
    const args = try std.process.argsAlloc(os.alloc);
    defer std.process.argsFree(os.alloc, args);
    const opts = try cli.Options.parse(args[1..]);
    // Check stdout before creating an eventfd that could occupy a closed fd 1.
    const stdout_flags = if (opts.streamsFrames()) os.nonblockSave(1) catch |err| {
        if (os.c.__errno_location().* == os.c.EBADF) return;
        return err;
    } else null;
    // Status flags belong to the open file description, which a caller may share.
    defer if (stdout_flags) |flags| os.setStatusFlags(1, flags) catch {
        std.log.warn("could not restore stdout status flags", .{});
    };
    try os.initSignals(opts.streamsFrames());
    const supervises = opts.mode != .list and opts.mode != .list_json and opts.mode != .help;
    const supervisor = @import("supervisor.zig");
    if (supervises) try supervisor.init();
    defer if (supervises) supervisor.finish();
    switch (opts.mode) {
        .help => try os.all(1, cli.usage),
        .list => {
            var line: [8192]u8 = undefined;
            for (@import("catalog.zig").all) |h| try os.all(1, try std.fmt.bufPrint(&line, "{s}\t{s}\t{s}\n", .{ h.id, h.label, h.description }));
        },
        .list_json => {
            const json = try @import("catalog.zig").formatJson(os.alloc, opts.filter.category);
            defer os.alloc.free(json);
            try os.all(1, json);
        },
        .wallpaper => try @import("live.zig").run(opts),
        .still, .preview, .render => try @import("headless.zig").run(opts),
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
    _ = @import("beat_clock.zig");
    _ = @import("catalog.zig");
    _ = @import("cli.zig");
    _ = @import("control.zig");
    _ = @import("fx.zig");
    _ = @import("pipewire_app.zig");
    _ = @import("audio.zig");
    _ = @import("live.zig");
    _ = @import("shm.zig");
    _ = @import("session.zig");
    _ = @import("supervisor.zig");
    _ = @import("xcapture.zig");
}
