// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const Scanner = @import("zig-wayland").Scanner;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const scanner = Scanner.create(b, .{ .wayland_xml = b.path("protocols/wayland.xml") });
    scanner.addSystemProtocol("stable/xdg-shell/xdg-shell.xml");
    scanner.addSystemProtocol("stable/viewporter/viewporter.xml");
    scanner.addSystemProtocol("staging/fractional-scale/fractional-scale-v1.xml");
    scanner.addCustomProtocol(b.path("protocols/wlr-layer-shell-unstable-v1.xml"));
    scanner.generate("wl_compositor", 4);
    scanner.generate("wl_output", 4);
    scanner.generate("wl_shm", 1);
    scanner.generate("wl_seat", 5);
    scanner.generate("zwlr_layer_shell_v1", 1);
    scanner.generate("wp_viewporter", 1);
    scanner.generate("wp_fractional_scale_manager_v1", 1);

    const generate = b.addSystemCommand(&.{"python3"});
    generate.addFileArg(b.path("tools/catalog.py"));
    const catalog = generate.addOutputFileArg("catalog_gen.zig");
    for ([_][]const u8{ "PAPERX_XSCREENSAVER", "PAPERX_XVFB", "PAPERX_DRI", "PAPERX_HELPERS", "PAPERX_FONTS" }) |key| {
        generate.addArg(b.graph.env_map.get(key) orelse @panic("use nix develop: missing PAPERX build paths"));
    }
    const root = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    root.addImport("catalog_gen", b.createModule(.{ .root_source_file = catalog }));
    root.addImport("wayland", b.createModule(.{ .root_source_file = scanner.result }));
    for ([_][]const u8{ "wayland-client", "xcb", "xcb-shm", "png", "utf8proc" }) |lib| root.linkSystemLibrary(lib, .{});
    // Headers only. The optional capture worker loads PipeWire at runtime.
    var includes = std.mem.tokenizeAny(u8, b.run(&.{ "pkg-config", "--cflags-only-I", "libpipewire-0.3" }), " \r\n\t");
    var c_flags: std.ArrayList([]const u8) = .empty;
    while (includes.next()) |flag| {
        if (!std.mem.startsWith(u8, flag, "-I")) continue;
        const path = flag[2..];
        root.addSystemIncludePath(.{ .cwd_relative = path });
        c_flags.append(b.allocator, b.fmt("-ffile-prefix-map={s}=/usr/include/{s}", .{ path, std.fs.path.basename(path) })) catch @panic("out of memory");
    }
    root.addCSourceFile(.{ .file = b.path("src/pipewire_capture.c"), .flags = c_flags.items });
    const exe = b.addExecutable(.{ .name = "paperx", .root_module = root });
    b.installArtifact(exe);
    const tests = b.addTest(.{ .root_module = root });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
