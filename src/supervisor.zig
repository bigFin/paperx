// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const gen = @import("catalog_gen");
const os = @import("os.zig");
const c = os.c;
const a = os.alloc;
const posix = std.posix;
pub const auth_name = "MIT-MAGIC-COOKIE-1";
// Only the main thread spawns, records, and reaps producers.
var owned: std.ArrayList(c.pid_t) = .empty;

fn authBytes(buf: []u8, family: u16, host: []const u8, display: []const u8, cookie: *const [16]u8) []const u8 {
    std.mem.writeInt(u16, buf[0..2], family, .big);
    var n: usize = 2;
    for ([_][]const u8{ host, display, auth_name, cookie }) |s| {
        std.mem.writeInt(u16, buf[n..][0..2], @intCast(s.len), .big);
        n += 2;
        @memcpy(buf[n..][0..s.len], s);
        n += s.len;
    }
    return buf[0..n];
}

fn writeAuth(path: [:0]const u8, family: u16, host: []const u8, display: []const u8, cookie: *const [16]u8) !void {
    var buf: [512]u8 = undefined;
    const fd = c.open(path.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
    if (fd < 0) return error.AuthCreate;
    defer _ = c.close(fd);
    try os.all(fd, authBytes(&buf, family, host, display, cookie));
}

fn spawn(exe: [:0]const u8, args: []const ?[*:0]const u8, vars: []const ?[*:0]const u8, display_fd: ?c_int) !c.pid_t {
    try owned.ensureUnusedCapacity(a, 1);
    const parent = c.getpid();
    const pid = c.fork();
    if (pid < 0) return error.Fork;
    if (pid > 0) {
        owned.appendAssumeCapacity(pid);
        return pid;
    }

    if (c.prctl(c.PR_SET_PDEATHSIG, @as(c_ulong, c.SIGKILL), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)) < 0 or c.getppid() != parent) c._exit(126);
    if (c.setsid() < 0) c._exit(126);
    var mask = posix.sigemptyset();
    for ([_]u8{ posix.SIG.CHLD, posix.SIG.INT, posix.SIG.TERM, posix.SIG.PIPE }) |sig| {
        posix.sigaction(sig, &.{ .handler = .{ .handler = posix.SIG.DFL }, .mask = mask, .flags = 0 }, null);
    }
    posix.sigprocmask(posix.SIG.SETMASK, &mask, null);
    if (display_fd) |fd| {
        if (c.dup2(fd, 3) < 0 or c.fcntl(3, c.F_SETFD, @as(c_int, 0)) < 0) c._exit(126);
    }
    const devnull = c.open("/dev/null", c.O_RDWR | c.O_CLOEXEC);
    if (devnull < 0 or c.dup2(devnull, 0) < 0 or c.dup2(devnull, 1) < 0) c._exit(126);
    // Fail closed on Linux kernels without close_range rather than leaking a
    // compositor connection or a control descriptor into third-party code.
    const first: c_uint = if (display_fd == null) 3 else 4;
    if (c.syscall(c.SYS_close_range, first, @as(c_uint, std.math.maxInt(c_uint)), @as(c_uint, 0)) != 0) c._exit(126);
    _ = c.execve(exe.ptr, @ptrCast(args.ptr), @ptrCast(vars.ptr));
    c._exit(127);
}

fn terminate(pid: c.pid_t) void {
    if (pid <= 0) return;
    _ = c.kill(-pid, c.SIGTERM);
    _ = c.kill(pid, c.SIGTERM); // Covers the race before the child calls setsid.
    _ = c.kill(-pid, c.SIGCONT); // Let a stopped Xvfb clean up its display socket.
    _ = c.kill(pid, c.SIGCONT);
    const until = os.now() + 180;
    while (alive(pid) and os.now() < until) os.pause(5);
    _ = c.kill(-pid, c.SIGKILL);
    _ = c.kill(pid, c.SIGKILL);
    while (c.waitpid(pid, null, 0) < 0 and c.__errno_location().* == c.EINTR) {}
    // Children that stayed in this group are adopted by our subreaper.
    while (true) {
        const reaped = c.waitpid(-pid, null, 0);
        if (reaped < 0 and c.__errno_location().* != c.EINTR) break;
    }
    for (owned.items, 0..) |known, i| if (known == pid) {
        _ = owned.swapRemove(i);
        break;
    };
}

pub fn init() !void {
    if (c.prctl(c.PR_SET_CHILD_SUBREAPER, @as(c_ulong, 1), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)) < 0) return error.Subreaper;
    os.watchChildren();
}

fn adopted(kill: bool) !void {
    const children = try std.fs.cwd().readFileAlloc(a, "/proc/thread-self/children", 64 * 1024);
    defer a.free(children);
    var iter = std.mem.tokenizeAny(u8, children, " \n");
    while (iter.next()) |pid_text| {
        const pid = std.fmt.parseInt(c.pid_t, pid_text, 10) catch continue;
        if (pid <= 0 or std.mem.indexOfScalar(c.pid_t, owned.items, pid) != null) continue;
        // Unreaped children retain their PID, so this cannot signal a reused
        // PID. During playback don't kill helpers belonging to other sessions.
        if (kill) _ = c.kill(pid, c.SIGKILL);
        _ = c.waitpid(pid, null, c.WNOHANG);
    }
}

pub fn collect() void {
    if (os.childWake()) adopted(false) catch {};
}

pub fn finish() void {
    // Every owned group has already been stopped. A helper such as
    // phosphor's forkpty child can start a new session; the kernel adopts it
    // here when its parent exits, even though it escaped the process group.
    const until = os.now() + 350;
    defer owned.deinit(a);
    while (true) {
        const reaped = c.waitpid(-1, null, c.WNOHANG);
        if (reaped > 0) continue;
        if (reaped == -1) {
            if (c.__errno_location().* == c.EINTR) continue;
            return;
        }
        adopted(true) catch break;
        if (os.now() >= until) break;
        os.pause(2);
    }
    std.log.warn("could not reap all adopted helpers before shutdown", .{});
}

fn pidfd(pid: c.pid_t) !c_int {
    const fd = c.syscall(c.SYS_pidfd_open, pid, @as(c_uint, 0));
    return if (fd >= 0) @intCast(fd) else error.PidFd;
}

fn alive(pid: c.pid_t) bool {
    var info: c.siginfo_t = std.mem.zeroes(c.siginfo_t);
    while (c.waitid(c.P_PID, @intCast(pid), &info, c.WEXITED | c.WNOHANG | c.WNOWAIT) != 0) {
        if (c.__errno_location().* != c.EINTR) return false;
    }
    return info.si_signo == 0;
}

const clean_vars = [_]?[*:0]const u8{
    "PATH=" ++ gen.helpers,                              "LIBGL_ALWAYS_SOFTWARE=1",          "LP_NUM_THREADS=2",
    "LIBGL_DRIVERS_PATH=" ++ gen.dri,                    "LD_LIBRARY_PATH=" ++ gen.mesa_lib, "__GLX_VENDOR_LIBRARY_NAME=mesa",
    "__EGL_VENDOR_LIBRARY_FILENAMES=" ++ gen.egl_vendor, "FONTCONFIG_FILE=" ++ gen.fonts,
};

pub const Server = struct {
    dir: [:0]u8,
    server_auth: [:0]u8,
    client_auth: [:0]u8,
    home: [:0]u8,
    cookie: [16]u8,
    pid: c.pid_t = 0,
    hack_pid: c.pid_t = 0,
    xvfb_watch: c_int = -1,
    hack_watch: c_int = -1,
    fd: c_int = -1,
    since: i64,
    number: [6:0]u8 = @splat(0),
    len: usize = 0,
    display: [7:0]u8 = @splat(0),

    pub fn start(w: u16, h: u16) !Server {
        const tmp = if (c.getenv("TMPDIR")) |p| std.mem.span(p) else "/tmp";
        if (tmp.len == 0 or tmp[0] != '/') return error.InvalidTempDir;
        const dir = try std.fmt.allocPrintSentinel(a, "{s}/paperx-XXXXXX", .{tmp}, 0);
        errdefer a.free(dir);
        if (c.mkdtemp(dir.ptr) == null) return error.TempDir;
        errdefer _ = c.rmdir(dir.ptr);
        const server_auth = try std.fmt.allocPrintSentinel(a, "{s}/server.auth", .{dir}, 0);
        errdefer a.free(server_auth);
        const client_auth = try std.fmt.allocPrintSentinel(a, "{s}/client.auth", .{dir}, 0);
        errdefer a.free(client_auth);
        const home = try std.fmt.allocPrintSentinel(a, "{s}/home", .{dir}, 0);
        errdefer a.free(home);
        if (c.mkdir(home.ptr, 0o700) != 0) return error.TempHome;
        errdefer _ = c.rmdir(home.ptr);
        var self: Server = .{ .dir = dir, .server_auth = server_auth, .client_auth = client_auth, .home = home, .cookie = undefined, .since = os.now() };
        try posix.getrandom(&self.cookie);
        errdefer _ = c.unlink(server_auth.ptr);
        try writeAuth(server_auth, 65535, "", "", &self.cookie);
        const fds = try posix.pipe2(.{ .CLOEXEC = true });
        errdefer posix.close(fds[0]);
        defer posix.close(fds[1]);
        self.fd = fds[0];
        try os.nonblock(self.fd);
        const dims = try std.fmt.allocPrintSentinel(a, "{d}x{d}x24", .{ w, h }, 0);
        defer a.free(dims);
        const home_var = try std.fmt.allocPrintSentinel(a, "HOME={s}", .{home}, 0);
        defer a.free(home_var);
        self.pid = try spawn(gen.xvfb, &.{ gen.xvfb.ptr, "-displayfd", "3", "-nolisten", "tcp", "-noreset", "-screen", "0", dims.ptr, "+extension", "GLX", "-auth", server_auth.ptr, null }, &(clean_vars ++ .{ home_var.ptr, null }), fds[1]);
        errdefer terminate(self.pid);
        self.xvfb_watch = try pidfd(self.pid);
        return self;
    }

    pub fn ready(s: *Server) !bool {
        if (s.fd < 0) return true;
        if (os.now() - s.since >= 3500) return error.DisplayTimeout;
        while (true) {
            var b: [1]u8 = undefined;
            const n = posix.read(s.fd, &b) catch |err| switch (err) {
                error.WouldBlock => return false,
                else => return err,
            };
            if (n == 0) return error.XvfbExited;
            if (b[0] == '\n') break;
            if (s.len == s.number.len or !std.ascii.isDigit(b[0])) return error.InvalidDisplay;
            s.number[s.len] = b[0];
            s.len += 1;
        }
        if (s.len == 0) return error.InvalidDisplay;
        var host: [256]u8 = @splat(0);
        if (c.gethostname(&host, host.len) != 0) return error.Hostname;
        try writeAuth(s.client_auth, 256, std.mem.sliceTo(&host, 0), s.number[0..s.len], &s.cookie);
        s.display[0] = ':';
        @memcpy(s.display[1..][0..s.len], s.number[0..s.len]);
        posix.close(s.fd);
        s.fd = -1;
        return true;
    }

    pub fn runHack(s: *Server, hack: *const gen.Hack) !void {
        const exe = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ gen.hack_dir, hack.id }, 0);
        defer a.free(exe);
        const display = try std.fmt.allocPrintSentinel(a, "DISPLAY={s}", .{std.mem.sliceTo(&s.display, 0)}, 0);
        defer a.free(display);
        const auth = try std.fmt.allocPrintSentinel(a, "XAUTHORITY={s}", .{s.client_auth}, 0);
        defer a.free(auth);
        const home = try std.fmt.allocPrintSentinel(a, "HOME={s}", .{s.home}, 0);
        defer a.free(home);
        s.hack_pid = try spawn(exe, &.{ exe.ptr, "--root", null }, &(clean_vars ++ .{ display.ptr, auth.ptr, home.ptr, null }), null);
        s.hack_watch = try pidfd(s.hack_pid);
    }

    pub fn check(s: *const Server) !void {
        if (!alive(s.pid)) return error.XvfbExited;
        if (s.hack_pid > 0 and !alive(s.hack_pid)) return error.HackExited;
    }

    pub fn stopHack(s: *Server) void {
        terminate(s.hack_pid);
        s.hack_pid = 0;
        if (s.hack_watch >= 0) posix.close(s.hack_watch);
        s.hack_watch = -1;
    }

    pub fn deinit(s: *Server) void {
        s.stopHack();
        terminate(s.pid);
        if (s.xvfb_watch >= 0) posix.close(s.xvfb_watch);
        if (s.fd >= 0) posix.close(s.fd);
        var cwd = std.fs.cwd();
        cwd.deleteTree(s.dir) catch |err| std.log.warn("could not remove private X11 directory: {s}", .{@errorName(err)});
        a.free(s.home);
        a.free(s.client_auth);
        a.free(s.server_auth);
        a.free(s.dir);
    }
};

test "Xauthority encodes wildcard and exact local records in network byte order" {
    var buf: [512]u8 = undefined;
    const cookie = "0123456789abcdef";
    try std.testing.expectEqualStrings("\xff\xff\x00\x00\x00\x00\x00\x12" ++ auth_name ++ "\x00\x10" ++ cookie, authBytes(&buf, 65535, "", "", cookie));
    try std.testing.expectEqualStrings("\x01\x00\x00\x04host\x00\x02" ++ "10\x00\x12" ++ auth_name ++ "\x00\x10" ++ cookie, authBytes(&buf, 256, "host", "10", cookie));
}
