// SPDX-License-Identifier: GPL-3.0-only
const std = @import("std");
const posix = std.posix;
const socket = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("sys/time.h");
    @cInclude("time.h");
});

pub const default_port: u16 = 41920;
pub const max_packet = 256;
pub const stale_ns = 2 * std.time.ns_per_s;
pub const min_cycle_bars: u8 = 1;
pub const max_cycle_bars: u8 = 64;

pub const Packet = struct {
    bpm: f64,
    beat: f64,
    quantum: f64,
    playing: bool,
    source_ts_ns: u64,
};

const Invalid = error{InvalidPacket};

pub fn parsePort(text: []const u8) !u16 {
    if (text.len == 0) return error.InvalidBeatClockPort;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidBeatClockPort;
    const port = std.fmt.parseInt(u16, text, 10) catch return error.InvalidBeatClockPort;
    if (port < 1024) return error.InvalidBeatClockPort;
    return port;
}

pub fn parse(bytes: []const u8) Invalid!Packet {
    if (bytes.len == 0 or bytes.len > max_packet or !printable(bytes)) return error.InvalidPacket;
    const input = std.mem.trim(u8, bytes, " ");
    const packet = if (std.mem.startsWith(u8, input, "{")) try parseJson(input) else try parseText(input);
    if (!std.math.isFinite(packet.bpm) or packet.bpm < 20 or packet.bpm > 300 or
        !std.math.isFinite(packet.beat) or std.math.signbit(packet.beat) or
        !std.math.isFinite(packet.quantum) or packet.quantum < 1 or packet.quantum > 16) return error.InvalidPacket;
    return packet;
}

fn printable(bytes: []const u8) bool {
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var iter = view.iterator();
    while (iter.nextCodepoint()) |cp| {
        switch (cp) {
            0...31, 127...159, 0x2028, 0x2029 => return false,
            else => {},
        }
    }
    return true;
}

fn decimal(bytes: []const u8) Invalid!f64 {
    for (bytes) |c| switch (c) {
        '0'...'9', '.', '+', '-', 'e', 'E' => {},
        else => return error.InvalidPacket,
    };
    return std.fmt.parseFloat(f64, bytes) catch error.InvalidPacket;
}

fn timestamp(bytes: []const u8) Invalid!u64 {
    for (bytes) |c| if (!std.ascii.isDigit(c)) return error.InvalidPacket;
    return std.fmt.parseInt(u64, bytes, 10) catch error.InvalidPacket;
}

fn parseText(input: []const u8) Invalid!Packet {
    var tokens = std.mem.tokenizeScalar(u8, input, ' ');
    if (!std.mem.eql(u8, tokens.next() orelse return error.InvalidPacket, "PAPERBEAT/1")) return error.InvalidPacket;
    const bpm = try decimal(tokens.next() orelse return error.InvalidPacket);
    const beat = try decimal(tokens.next() orelse return error.InvalidPacket);
    const quantum = try decimal(tokens.next() orelse return error.InvalidPacket);
    const playing = tokens.next() orelse return error.InvalidPacket;
    if (playing.len != 1 or (playing[0] != '0' and playing[0] != '1')) return error.InvalidPacket;
    const ts = try timestamp(tokens.next() orelse return error.InvalidPacket);
    _ = tokens.next(); // Optional source name is diagnostic metadata only.
    if (tokens.next() != null) return error.InvalidPacket;
    return .{ .bpm = bpm, .beat = beat, .quantum = quantum, .playing = playing[0] == '1', .source_ts_ns = ts };
}

fn jsonNumber(scanner: *std.json.Scanner) Invalid![]const u8 {
    return switch (scanner.next() catch return error.InvalidPacket) {
        .number => |value| value,
        else => error.InvalidPacket,
    };
}

fn parseJson(input: []const u8) Invalid!Packet {
    // The scanner's single object and any decoded strings use only fixed
    // stack storage. No packet can allocate heap memory, even on errors.
    var scratch: [2 * max_packet]u8 = undefined;
    var storage = std.heap.FixedBufferAllocator.init(&scratch);
    const allocator = storage.allocator();
    var scanner = std.json.Scanner.initCompleteInput(allocator, input);
    defer scanner.deinit();
    if ((scanner.next() catch return error.InvalidPacket) != .object_begin) return error.InvalidPacket;
    const Key = enum { v, bpm, beat, quantum, playing, ts_ns, source };
    var seen = std.EnumSet(Key).initEmpty();
    var packet: Packet = undefined;
    while (true) {
        const key = switch (scanner.nextAllocMax(allocator, .alloc_if_needed, max_packet) catch return error.InvalidPacket) {
            .object_end => break,
            .string, .allocated_string => |name| std.meta.stringToEnum(Key, name) orelse return error.InvalidPacket,
            else => return error.InvalidPacket,
        };
        if (seen.contains(key)) return error.InvalidPacket;
        seen.insert(key);
        switch (key) {
            .v => if (!std.mem.eql(u8, try jsonNumber(&scanner), "1")) return error.InvalidPacket,
            .bpm => packet.bpm = try decimal(try jsonNumber(&scanner)),
            .beat => packet.beat = try decimal(try jsonNumber(&scanner)),
            .quantum => packet.quantum = try decimal(try jsonNumber(&scanner)),
            .playing => packet.playing = switch (scanner.next() catch return error.InvalidPacket) {
                .true => true,
                .false => false,
                else => return error.InvalidPacket,
            },
            .ts_ns => packet.source_ts_ns = try timestamp(try jsonNumber(&scanner)),
            .source => switch (scanner.nextAllocMax(allocator, .alloc_if_needed, max_packet) catch return error.InvalidPacket) {
                .string, .allocated_string => |name| if (!printable(name)) return error.InvalidPacket,
                else => return error.InvalidPacket,
            },
        }
    }
    if ((scanner.next() catch return error.InvalidPacket) != .end_of_document) return error.InvalidPacket;
    seen.insert(.source); // The only optional field.
    if (seen.count() != std.meta.fields(Key).len) return error.InvalidPacket;
    return packet;
}

pub const Sample = struct {
    locked: bool = false,
    playing: bool = false,
    beat: f64 = 0,
    quantum: f64 = 4,
    bar: f64 = 0,
    bar_phase: f64 = 0,
};

pub const Oscillator = struct {
    anchor: ?Anchor = null,

    pub const Anchor = struct {
        beat: f64,
        bpm: f64,
        quantum: f64,
        playing: bool,
        rx_ns: u64,
        correction: f64 = 0,
        slew_seconds: f64 = 1,

        pub fn advance(self: Anchor, now_ns: u64) f64 {
            if (!self.playing) return 0;
            const elapsed = @as(f64, @floatFromInt(now_ns -| self.rx_ns)) / std.time.ns_per_s;
            return elapsed * (self.bpm / 60) + self.correction * @min(1, elapsed / self.slew_seconds);
        }
    };

    pub fn receive(self: *Oscillator, packet: Packet, rx_ns: u64) void {
        self.receiveMode(packet, rx_ns, false);
    }

    pub fn receiveMode(self: *Oscillator, packet: Packet, rx_ns: u64, force_snap: bool) void {
        var next: Anchor = .{ .beat = packet.beat, .bpm = packet.bpm, .quantum = packet.quantum, .playing = packet.playing, .rx_ns = rx_ns };
        if (!force_snap) {
            if (self.anchor) |prior| {
                if (prior.playing and next.playing and rx_ns -| prior.rx_ns < stale_ns) {
                    const predicted = prior.beat + prior.advance(rx_ns);
                    const difference = packet.beat - predicted;
                    if (@abs(difference) <= 0.5) {
                        next.beat = predicted;
                        next.correction = difference;
                        // Spread jitter over at least 250 ms and never subtract
                        // more than half the nominal rate, even at 20 BPM.
                        next.slew_seconds = @max(0.25, @abs(difference) / (next.bpm / 120));
                    }
                }
            }
        }
        self.anchor = next;
    }

    pub fn sample(self: Oscillator, now_ns: u64) Sample {
        const anchor = self.anchor orelse return .{};
        const age = now_ns -| anchor.rx_ns;
        if (age >= stale_ns) return .{};
        if (!anchor.playing) {
            return .{
                .locked = true,
                .playing = false,
                .beat = anchor.beat,
                .quantum = anchor.quantum,
                .bar = @floor(anchor.beat / anchor.quantum),
                .bar_phase = @mod(anchor.beat, anchor.quantum),
            };
        }
        const adv = anchor.advance(now_ns);
        const beat = anchor.beat + adv;
        return .{
            .locked = true,
            .playing = true,
            .beat = beat,
            .quantum = anchor.quantum,
            .bar = @floor(beat / anchor.quantum),
            .bar_phase = @mod(@mod(anchor.beat, anchor.quantum) + adv, anchor.quantum),
        };
    }

    pub fn nsUntilBeat(self: Oscillator, now_ns: u64, target_beat: f64) ?u64 {
        const anchor = self.anchor orelse return null;
        if (!anchor.playing) return null;
        const age = now_ns -| anchor.rx_ns;
        if (age >= stale_ns) return null;
        const current_beat = anchor.beat + anchor.advance(now_ns);
        if (current_beat >= target_beat) return 0;

        const base_rate = anchor.bpm / 60.0;
        const now_elapsed = @as(f64, @floatFromInt(age)) / std.time.ns_per_s;
        var wait_s: f64 = undefined;
        if (now_elapsed < anchor.slew_seconds and anchor.correction != 0) {
            const beat_at_slew_end = anchor.beat + anchor.slew_seconds * base_rate + anchor.correction;
            if (target_beat <= beat_at_slew_end) {
                const slew_rate = base_rate + anchor.correction / anchor.slew_seconds;
                wait_s = (target_beat - current_beat) / slew_rate;
            } else {
                wait_s = (anchor.slew_seconds - now_elapsed) + (target_beat - beat_at_slew_end) / base_rate;
            }
        } else {
            wait_s = (target_beat - current_beat) / base_rate;
        }
        if (!std.math.isFinite(wait_s) or wait_s <= 0) return 0;
        const wait_ns_f = @ceil(wait_s * std.time.ns_per_s);
        if (wait_ns_f >= @as(f64, @floatFromInt(stale_ns - age))) return null;
        return @intFromFloat(wait_ns_f);
    }
};

pub const Cycler = struct {
    cycle_bars: u8 = 1,
    last_bar: ?f64 = null,
    last_quantum: f64 = 0,
    bars_remaining: u8 = 0,
    was_playing: bool = false,

    pub fn init(cycle_bars: u8) Cycler {
        std.debug.assert(cycle_bars >= min_cycle_bars and cycle_bars <= max_cycle_bars);
        return .{ .cycle_bars = cycle_bars };
    }

    pub fn reset(self: *Cycler) void {
        self.last_bar = null;
        self.last_quantum = 0;
        self.bars_remaining = 0;
        self.was_playing = false;
    }

    pub fn retryNextBar(self: *Cycler) void {
        if (self.last_bar != null) self.bars_remaining = 1;
    }

    pub fn observe(self: *Cycler, s: Sample, armed: bool, swapping: bool) bool {
        return self.observeInternal(s, armed, swapping, false);
    }

    fn observeInternal(self: *Cycler, s: Sample, armed: bool, swapping: bool, preserve_on_rewind: bool) bool {
        if (!armed or !s.locked) {
            self.reset();
            return false;
        }
        if (!s.playing) {
            self.was_playing = false;
            return false;
        }
        if (self.last_bar == null or s.quantum != self.last_quantum) {
            self.last_bar = s.bar;
            self.last_quantum = s.quantum;
            self.bars_remaining = self.cycle_bars;
            self.was_playing = true;
            return false;
        }
        const prev_bar = self.last_bar.?;
        if (!self.was_playing) {
            self.was_playing = true;
            if (s.bar != prev_bar) {
                self.last_bar = s.bar;
                self.bars_remaining = self.cycle_bars;
            }
            return false;
        }
        if (s.bar > prev_bar) {
            const diff = s.bar - prev_bar;
            self.last_bar = s.bar;
            const needed: f64 = @floatFromInt(self.bars_remaining);
            if (diff >= needed) {
                if (swapping) {
                    self.bars_remaining = 1;
                    return false;
                }
                self.bars_remaining = self.cycle_bars;
                return true;
            }
            self.bars_remaining -= @intFromFloat(diff);
            return false;
        }
        if (s.bar < prev_bar) {
            self.last_bar = s.bar;
            if (!preserve_on_rewind) self.bars_remaining = self.cycle_bars;
        }
        return false;
    }

    pub fn targetBeat(self: Cycler) ?f64 {
        if (!self.was_playing or self.bars_remaining == 0) return null;
        const bar = self.last_bar orelse return null;
        return (bar + @as(f64, @floatFromInt(self.bars_remaining))) * self.last_quantum;
    }
};

pub const Receiver = struct {
    fd: posix.socket_t,
    clocks: Clocks,
    oscillator: Oscillator = .{},
    pending: Batch = .{},
    catching_up: bool = false,

    // Linux has nanosecond timestamps; BSD/Darwin also support kernel
    // receive timestamps via SO_TIMESTAMP (microsecond precision).
    const timestamp_ns = @hasDecl(socket, "SO_TIMESTAMPNS");
    const Timestamp = if (timestamp_ns) socket.struct_timespec else socket.struct_timeval;
    const timestamp_option = if (timestamp_ns) socket.SO_TIMESTAMPNS else socket.SO_TIMESTAMP;
    const timestamp_type = if (timestamp_ns) socket.SCM_TIMESTAMPNS else socket.SCM_TIMESTAMP;
    const timestamp_offset = socket.CMSG_LEN(0);
    const control_size = socket.CMSG_SPACE(@sizeOf(Timestamp));

    pub fn init(port: u16) !Receiver {
        const fd = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
        errdefer posix.close(fd);
        try posix.setsockopt(fd, socket.SOL_SOCKET, timestamp_option, std.mem.asBytes(&@as(c_int, 1)));
        const clocks = try Clocks.read();
        const loopback = std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port);
        try posix.bind(fd, &loopback.any, loopback.getOsSockLen());
        return .{ .fd = fd, .clocks = clocks };
    }

    pub fn deinit(self: Receiver) void {
        posix.close(self.fd);
    }

    const Received = struct { packet: Packet, timestamp: i128 };
    const drain_budget = 64;

    const Batch = struct {
        newest: ?Received = null,
        saw_stop: bool = false,
        discard: bool = false,
    };

    fn readQueue(self: *Receiver) !bool {
        // A busy sender must not keep us from servicing Wayland or signals.
        // Coalesce across dispatches and publish only once we reach EAGAIN,
        // so the front of an old burst can't briefly drive the oscillator.
        var bytes: [max_packet + 1]u8 = undefined;
        for (0..drain_budget) |_| {
            var control: [control_size]u8 align(@alignOf(socket.struct_cmsghdr)) = undefined;
            var iov = [1]posix.iovec{.{ .base = &bytes, .len = bytes.len }};
            var msg: posix.msghdr = .{
                .name = null,
                .namelen = 0,
                .iov = &iov,
                .iovlen = iov.len,
                .control = &control,
                .controllen = control.len,
                .flags = 0,
            };
            const rc = std.c.recvmsg(self.fd, &msg, 0);
            switch (posix.errno(rc)) {
                .SUCCESS => {},
                .AGAIN => return true,
                .INTR => continue,
                else => |err| return posix.unexpectedErrno(err),
            }
            if (self.pending.discard or rc > max_packet or msg.flags & (posix.MSG.TRUNC | posix.MSG.CTRUNC) != 0 or
                msg.controllen < timestamp_offset + @sizeOf(Timestamp)) continue;
            // Timestamping is the only ancillary-data option on this socket.
            const header: *const socket.struct_cmsghdr = @ptrCast(&control);
            if (header.cmsg_level != socket.SOL_SOCKET or header.cmsg_type != timestamp_type or
                header.cmsg_len != timestamp_offset + @sizeOf(Timestamp)) continue;
            const ts = std.mem.bytesToValue(Timestamp, control[timestamp_offset..][0..@sizeOf(Timestamp)]);
            const subsecond = if (timestamp_ns) @as(i128, ts.tv_nsec) else @as(i128, ts.tv_usec) * std.time.ns_per_us;
            if (ts.tv_sec < 0 or subsecond < 0 or subsecond >= std.time.ns_per_s) continue;
            const packet = parse(bytes[0..@intCast(rc)]) catch continue;
            if (!packet.playing) self.pending.saw_stop = true;
            self.pending.newest = .{ .packet = packet, .timestamp = @as(i128, ts.tv_sec) * std.time.ns_per_s + subsecond };
        }
        return false;
    }

    fn applyBatchWithCycler(
        self: *Receiver,
        before: Clocks,
        after: Clocks,
        newest: ?Received,
        saw_stop: bool,
        c: *Cycler,
        armed: bool,
        swapping: bool,
    ) bool {
        const discontinuous = !self.clocks.agrees(before) or !before.agrees(after);
        self.clocks = after;
        if (discontinuous) {
            // Kernel timestamps use realtime, while oscillator time must not
            // jump when the wall clock steps. A discontinuity makes both the
            // old anchor's expiry and pending timestamps ambiguous, so expire
            // the lock immediately and await a fresh tick.
            self.oscillator.anchor = null;
            c.reset();
            return false;
        }
        var triggered = false;
        var loop_wrap = false;
        if (newest) |received| {
            const age = after.realtime - received.timestamp;
            if (age >= 0 and age < stale_ns and age <= after.monotonic) {
                const rx_ns = after.monotonic - @as(u64, @intCast(age));
                if (!armed) {
                    c.reset();
                } else if (saw_stop) {
                    c.was_playing = false;
                } else if (self.oscillator.anchor) |prior| {
                    if (rx_ns -| prior.rx_ns >= stale_ns) {
                        c.reset();
                    } else if (prior.playing and received.packet.playing and prior.quantum == received.packet.quantum) {
                        const prior_beat = prior.beat + prior.advance(rx_ns);
                        const start_phase = @mod(received.packet.beat, prior.quantum);
                        const estimated_end = prior_beat - start_phase;
                        const end_bar = @floor((estimated_end + 0.5) / prior.quantum);
                        const end_beat = end_bar * prior.quantum;
                        // A backward jump between downbeats looks like a loop.
                        // Count its end only if prediction hasn't already counted
                        // it in an empty dispatch, but preserve progress either way.
                        loop_wrap = prior_beat - received.packet.beat > 0.5 and
                            start_phase < 0.5 and @abs(estimated_end - end_beat) <= 0.5;
                        if (loop_wrap and c.last_bar != null and end_bar > c.last_bar.?) {
                            triggered = c.observe(.{
                                .locked = true,
                                .playing = true,
                                .beat = end_beat,
                                .quantum = prior.quantum,
                                .bar = end_bar,
                            }, armed, swapping);
                        }
                    }
                }
                self.oscillator.receiveMode(received.packet, rx_ns, saw_stop);
            }
        }
        const now_sample = self.oscillator.sample(after.monotonic);
        if (c.observeInternal(now_sample, armed, swapping or triggered, loop_wrap)) triggered = true;
        return triggered;
    }

    pub fn pollCycle(self: *Receiver, cycler: *Cycler, armed: bool, swapping: bool) !bool {
        const before = try Clocks.read();
        const complete = try self.readQueue();
        const after = try Clocks.read();
        self.catching_up = !complete;
        if (!self.clocks.agrees(before) or !before.agrees(after)) {
            // The remaining queue can also contain pre-step timestamps.
            self.pending = .{ .discard = !complete };
            return self.applyBatchWithCycler(before, after, null, false, cycler, armed, swapping);
        }
        if (!complete) {
            self.clocks = after;
            if (!armed or !self.oscillator.sample(after.monotonic).locked) cycler.reset();
            return false;
        }
        const batch = self.pending;
        self.pending = .{};
        return self.applyBatchWithCycler(before, after, batch.newest, batch.saw_stop, cycler, armed, swapping);
    }

    pub fn nextDeadlineMs(self: *const Receiver, cycler: Cycler, armed: bool, swapping: bool, now_ms: i64) !?i64 {
        // A full slice can consume the exact queue length. Schedule another
        // dispatch to see EAGAIN even if the socket is now no longer readable.
        if (self.catching_up) return now_ms;
        if (!armed or swapping) return null;
        const now_ns = try monotonicNs();
        const s = self.oscillator.sample(now_ns);
        if (!s.locked or !s.playing) return null;
        const target = cycler.targetBeat() orelse return now_ms;
        const wait_ns = self.oscillator.nsUntilBeat(now_ns, target) orelse return null;
        if (wait_ns == 0) return now_ms;
        const wait_ms: i64 = @intCast(@max(1, (wait_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms));
        return now_ms + wait_ms;
    }
};

const Clocks = struct {
    realtime: i128,
    monotonic: u64,

    fn read() !Clocks {
        const start = try monotonicNs();
        const wall = try posix.clock_gettime(.REALTIME);
        const end = try monotonicNs();
        return .{
            .realtime = @as(i128, wall.sec) * std.time.ns_per_s + wall.nsec,
            .monotonic = start + (end - start) / 2,
        };
    }

    fn agrees(a: Clocks, b: Clocks) bool {
        return @abs((a.realtime - a.monotonic) - (b.realtime - b.monotonic)) <= 5 * std.time.ns_per_ms;
    }
};

const expiry_clock: posix.CLOCK = if (@hasField(posix.CLOCK, "BOOTTIME")) .BOOTTIME else .MONOTONIC;

pub fn monotonicNs() !u64 {
    // CLOCK_BOOTTIME stays monotonic while advancing through Linux suspend so
    // stale locks expire immediately on resume.
    const ts = try posix.clock_gettime(expiry_clock);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

const testing = std.testing;
const ms = std.time.ns_per_ms;
const downbeat: Packet = .{ .bpm = 120, .beat = 64, .quantum = 4, .playing = true, .source_ts_ns = 0 };

test "PAPERBEAT/1 text and JSON agree on fields and accept optional UTF-8 names" {
    const expected: Packet = .{ .bpm = 124, .beat = 64.5, .quantum = 4, .playing = true, .source_ts_ns = 18492038412000 };
    for ([_][]const u8{
        "PAPERBEAT/1 124.000 64.500 4.000 1 18492038412000",
        "PAPERBEAT/1 124 64.5 4 1 18492038412000 artère",
        \\{"v":1,"bpm":124.0,"beat":64.5,"quantum":4.0,"playing":true,"ts_ns":18492038412000,"source":"art\u00e8re"}
        ,
        \\{"ts_ns":18492038412000,"playing":true,"beat":64.5,"quantum":4,"bpm":1.24e2,"v":1}
        ,
    }) |bytes| try testing.expectEqual(expected, try parse(bytes));
    const stopped = try parse("PAPERBEAT/1 20 0 16 0 18446744073709551615");
    try testing.expect(!stopped.playing and stopped.source_ts_ns == std.math.maxInt(u64));
    try testing.expect(!(try parse("{\"v\":1,\"bpm\":300,\"beat\":0,\"quantum\":1,\"playing\":false,\"ts_ns\":0}")).playing);
    const prefix = "PAPERBEAT/1 300 0 1 1 0 ";
    try testing.expectEqual(@as(f64, 300), (try parse(prefix ++ "a" ** (max_packet - prefix.len))).bpm);
}

test "PAPERBEAT/1 rejects malformed text, non-finite fields, bad UTF-8, controls and oversize" {
    for ([_][]const u8{
        "",                                              " ",                             "PAPERBEAT/2 120 0 4 1 0",                    "PAPERBEAT/1 120 0 4 1",            "PAPERBEAT/1 120 0 4 1 0 a b",
        "PAPERBEAT/1 NaN 0 4 1 0",                       "PAPERBEAT/1 120 Inf 4 1 0",     "PAPERBEAT/1 120 0 -inf 1 0",                 "PAPERBEAT/1 120 1e500 4 1 0",      "PAPERBEAT/1 19.99 0 4 1 0",
        "PAPERBEAT/1 300.01 0 4 1 0",                    "PAPERBEAT/1 120 -1e-500 4 1 0", "PAPERBEAT/1 120 0 0.99 1 0",                 "PAPERBEAT/1 120 0 16.01 1 0",      "PAPERBEAT/1 120 0 4 2 0",
        "PAPERBEAT/1 120 0 4 true 0",                    "PAPERBEAT/1 120 0 4 1 -1",      "PAPERBEAT/1 120 0 4 1 18446744073709551616", "PAPERBEAT/1 120 0 4 1 1_0",        "PAPERBEAT/1 120 0 4 1 0\n",
        "PAPERBEAT/1\t120 0 4 1 0",                      "PAPERBEAT/1 120 0 4 1 0 x\x00", "PAPERBEAT/1 120 0 4 1 0 \xff",               "PAPERBEAT/1 120 0 4 1 0 \u{0085}", "PAPERBEAT/1 120 0 4 1 0 \u{2028}",
        "PAPERBEAT/1 120 0 4 1 0 " ++ "s" ** max_packet,
    }) |bad| try testing.expectError(error.InvalidPacket, parse(bad));
}

test "PAPERBEAT/1 rejects invalid JSON structure, version, types, bounds and escaped controls" {
    for ([_][]const u8{
        "{}", "{", "[]", "{\"v\":1}",
        \\{"v":2,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":1,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":"0"}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0.5}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0,"source":"a\u0000"}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0,"source":"a\u0080"}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0,"source":{}}
        ,
        \\{"v":1,"bpm":120,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0} {}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":4,"playing":true,"ts_ns":0,}
        ,
        \\{"v":1,"bpm":1e999,"beat":0,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":NaN,"beat":0,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":-1,"quantum":4,"playing":true,"ts_ns":0}
        ,
        \\{"v":1,"bpm":120,"beat":0,"quantum":20,"playing":true,"ts_ns":0}
        ,
    }) |bad| try testing.expectError(error.InvalidPacket, parse(bad));
}

test "parsePort accepts unprivileged ports 1024..65535 and rejects privileged or malformed ports" {
    try testing.expectEqual(@as(u16, 1024), try parsePort("1024"));
    try testing.expectEqual(@as(u16, 41920), try parsePort("41920"));
    try testing.expectEqual(@as(u16, 65535), try parsePort("65535"));
    for ([_][]const u8{ "", "0", "80", "1023", "65536", "-1", "+41920", "41920a", " 41920" }) |bad| {
        try testing.expectError(error.InvalidBeatClockPort, parsePort(bad));
    }
}

test "bar cycler triggers every N bar boundaries across 4/4, 3/4, warmup overlap, pause, and loop wraps" {
    var osc: Oscillator = .{};
    var cycler = Cycler.init(2);

    // 240 BPM, quantum 4 -> 4 beats/sec = 1 bar/sec.
    const start: Packet = .{ .bpm = 240, .beat = 0, .quantum = 4, .playing = true, .source_ts_ns = 0 };
    osc.receive(start, 0);

    // Disarmed before initial wallpaper reaches READY: does not arm or trigger.
    try testing.expect(!cycler.observe(osc.sample(0), false, false));
    try testing.expect(cycler.last_bar == null);

    // Arm at t=0 (bar 0): waits 2 full bars (bar 2 at t=2.0s).
    try testing.expect(!cycler.observe(osc.sample(0), true, false));
    try testing.expectEqual(@as(u8, 2), cycler.bars_remaining);
    try testing.expect(!cycler.observe(osc.sample(999 * ms), true, false));
    try testing.expect(!cycler.observe(osc.sample(1000 * ms), true, false)); // bar 1
    try testing.expectEqual(@as(u8, 1), cycler.bars_remaining);

    // Refresh lock at t=1.5s (beat 6.0) so lock stays fresh across t=2.0s.
    var p6 = start;
    p6.beat = 6;
    osc.receive(p6, 1500 * ms);
    try testing.expect(!cycler.observe(osc.sample(1999 * ms), true, false));
    try testing.expect(cycler.observe(osc.sample(2000 * ms), true, false)); // bar 2 -> TRIGGER!
    try testing.expectEqual(@as(u8, 2), cycler.bars_remaining);

    // Simulate warmup overlapping bar 3 (swapping=true at t=3.0s, promoting at t=3.3s):
    // next swap must STILL fire right on bar 4 (t=4.0s) without drift!
    var p10 = start;
    p10.beat = 10;
    osc.receive(p10, 2500 * ms);
    try testing.expect(!cycler.observe(osc.sample(3000 * ms), true, true)); // bar 3 while warming
    try testing.expectEqual(@as(u8, 1), cycler.bars_remaining);
    var p14 = start;
    p14.beat = 14;
    osc.receive(p14, 3500 * ms);
    try testing.expect(!cycler.observe(osc.sample(3500 * ms), true, false)); // promoted mid-bar 3: no mid-bar swap
    try testing.expect(cycler.observe(osc.sample(4000 * ms), true, false)); // bar 4 -> TRIGGER!

    // If warmup takes longer than N bars (crossing bar 6 while swapping=true),
    // it must not fire mid-bar on promotion, and must fire on the next downbeat (bar 7).
    var p22 = start;
    p22.beat = 22;
    osc.receive(p22, 5500 * ms);
    try testing.expect(!cycler.observe(osc.sample(6000 * ms), true, true)); // bar 6 while still warming
    try testing.expectEqual(@as(u8, 1), cycler.bars_remaining);
    try testing.expect(!cycler.observe(osc.sample(6400 * ms), true, false)); // promoted at beat 25.6 (bar 6)
    try testing.expect(cycler.observe(osc.sample(7000 * ms), true, false)); // bar 7 -> TRIGGER!

    // Pause in place and resume in place preserves remaining bar count.
    var paused = start;
    paused.beat = 33; // bar 8.25
    paused.playing = false;
    osc.receive(paused, 8250 * ms);
    try testing.expect(!cycler.observe(osc.sample(8300 * ms), true, false));
    var resumed = paused;
    resumed.playing = true;
    osc.receive(resumed, 9000 * ms);
    try testing.expect(!cycler.observe(osc.sample(9000 * ms), true, false));
    // Note: bar 7 triggered with bars_remaining=2; paused at bar 8 hadn't observed bar 8 while playing,
    // so resuming at bar 8 starts a fresh 2-bar count -> triggers at bar 10.
    var p38 = start;
    p38.beat = 38;
    osc.receive(p38, 9500 * ms);
    try testing.expect(!cycler.observe(osc.sample(9750 * ms), true, false)); // bar 9
    try testing.expect(cycler.observe(osc.sample(10750 * ms), true, false)); // bar 10 -> TRIGGER!

    // 4-bar Ableton arrangement loop [0, 16) wrapping 15.8 -> 0.02 triggers at loop boundary.
    const s = std.time.ns_per_s;
    var rx: Receiver = .{
        .fd = -1,
        .clocks = .{ .realtime = 100 * s, .monotonic = 10 * s },
    };
    var loop_cycler = Cycler.init(4);
    for ([_]struct { t_ms: u64, beat: f64, expect_trigger: bool }{
        .{ .t_ms = 0, .beat = 0.0, .expect_trigger = false },
        .{ .t_ms = 1000, .beat = 4.0, .expect_trigger = false },
        .{ .t_ms = 2000, .beat = 8.0, .expect_trigger = false },
        .{ .t_ms = 3000, .beat = 12.0, .expect_trigger = false },
        .{ .t_ms = 3950, .beat = 15.8, .expect_trigger = false },
        .{ .t_ms = 4005, .beat = 0.02, .expect_trigger = true },
    }) |step| {
        const c_now: Clocks = .{
            .realtime = 100 * s + @as(i128, step.t_ms) * ms,
            .monotonic = 10 * s + step.t_ms * ms,
        };
        var pkt = start;
        pkt.beat = step.beat;
        const fired = rx.applyBatchWithCycler(c_now, c_now, .{ .packet = pkt, .timestamp = c_now.realtime }, false, &loop_cycler, true, false);
        try testing.expectEqual(step.expect_trigger, fired);
    }
    try testing.expectEqual(@as(f64, 0), loop_cycler.last_bar.?);
    try testing.expectEqual(@as(u8, 4), loop_cycler.bars_remaining);
}

test "nsUntilBeat computes exact downbeat wait time including phase slewing and stale cutoff" {
    var osc: Oscillator = .{};
    // 120 BPM = 2 beats/sec = 500ms/beat; beat 0 -> bar 1 (beat 4) is 2000ms (>= stale_ns),
    // while beat 1.0 -> beat 4.0 is 1500ms (< stale_ns = 2000ms).
    osc.receive(.{ .bpm = 120, .beat = 1.0, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 0);
    try testing.expectEqual(@as(?u64, 1500 * ms), osc.nsUntilBeat(0, 4.0));
    try testing.expectEqual(@as(?u64, null), osc.nsUntilBeat(0, 6.0)); // 2500ms >= stale_ns

    // Introduce +0.25 beat slew correction at t=500ms (predicted was 2.0, packet says 2.25).
    osc.receive(.{ .bpm = 120, .beat = 2.25, .quantum = 4, .playing = true, .source_ts_ns = 0 }, 500 * ms);
    const wait_ns = osc.nsUntilBeat(500 * ms, 4.0).?;
    // At 500ms + wait_ns, oscillator must have reached beat 4.0.
    try testing.expectApproxEqAbs(@as(f64, 4.0), osc.sample(500 * ms + wait_ns).beat, 1e-6);
}

test "suspend-aware boottime expiry and clock discontinuity invalidate bar cycler and relock cleanly" {
    if (@import("builtin").os.tag == .linux) try testing.expectEqual(posix.CLOCK.BOOTTIME, expiry_clock);
    const s = std.time.ns_per_s;
    var receiver: Receiver = .{
        .fd = -1,
        .clocks = .{ .realtime = 100 * s, .monotonic = 10 * s },
    };
    var cycler = Cycler.init(1);
    const t0: Clocks = .{ .realtime = 100 * s, .monotonic = 10 * s };
    try testing.expect(!receiver.applyBatchWithCycler(t0, t0, .{ .packet = downbeat, .timestamp = t0.realtime }, false, &cycler, true, false));
    try testing.expect(receiver.oscillator.sample(t0.monotonic).locked);
    try testing.expectEqual(@as(?f64, 16), cycler.last_bar);

    // A 5-second suspend advances both realtime and CLOCK_BOOTTIME together:
    // the pre-suspend lock expires immediately WITHOUT firing a phantom bar swap,
    // stale pre-suspend packets are rejected, and a fresh post-resume packet arms cleanly.
    const resumed: Clocks = .{ .realtime = 105 * s, .monotonic = 15 * s };
    try testing.expect(!receiver.applyBatchWithCycler(resumed, resumed, null, false, &cycler, true, false));
    try testing.expect(!receiver.oscillator.sample(resumed.monotonic).locked);
    try testing.expect(cycler.last_bar == null);
    try testing.expect(!receiver.applyBatchWithCycler(resumed, resumed, .{ .packet = downbeat, .timestamp = 100 * s + 100 * ms }, false, &cycler, true, false));
    try testing.expect(!receiver.oscillator.sample(resumed.monotonic).locked);

    var fresh = downbeat;
    fresh.beat = 80;
    try testing.expect(!receiver.applyBatchWithCycler(resumed, resumed, .{ .packet = fresh, .timestamp = resumed.realtime }, false, &cycler, true, false));
    try testing.expect(receiver.oscillator.sample(resumed.monotonic).locked);
    try testing.expectEqual(@as(?f64, 20), cycler.last_bar);

    // A wall-clock discontinuity invalidates the anchor and cycler immediately.
    const stepped: Clocks = .{ .realtime = 110 * s, .monotonic = 15 * s + 10 * ms };
    try testing.expect(!receiver.applyBatchWithCycler(stepped, stepped, .{ .packet = fresh, .timestamp = stepped.realtime }, false, &cycler, true, false));
    try testing.expect(receiver.oscillator.anchor == null and cycler.last_bar == null);

    var relocked = downbeat;
    relocked.beat = 96;
    const after_step: Clocks = .{ .realtime = 110 * s + 20 * ms, .monotonic = 15 * s + 30 * ms };
    try testing.expect(!receiver.applyBatchWithCycler(after_step, after_step, .{ .packet = relocked, .timestamp = after_step.realtime }, false, &cycler, true, false));
    try testing.expect(receiver.oscillator.sample(after_step.monotonic).locked);
    try testing.expectEqual(@as(?f64, 24), cycler.last_bar);
}

fn waitForDatagram(fd: posix.socket_t) !void {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 1), try posix.poll(&fds, 1000));
    try testing.expect(fds[0].revents & posix.POLL.IN != 0);
}

fn queueFixturePackets(fd: posix.socket_t, payload: []const u8, count: usize) !void {
    // Don't outrun the loopback transport on virtualized test hosts. The
    // receiver isn't polled during this time, so this still builds a backlog.
    for (0..count) |_| {
        _ = try posix.send(fd, payload, 0);
        std.Thread.sleep(ms);
    }
}

test "real nonblocking UDP receiver binds IPv4 loopback, drains bursts, and triggers bar cycles" {
    var receiver = try Receiver.init(0);
    defer receiver.deinit();
    var address: std.net.Address = undefined;
    var address_len: posix.socklen_t = @sizeOf(std.net.Address);
    try posix.getsockname(receiver.fd, &address.any, &address_len);
    const port = address.getPort();
    try testing.expect(port != 0);
    try testing.expectEqual(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port).in.sa.addr, address.in.sa.addr);
    try testing.expectError(error.AddressInUse, Receiver.init(port));

    const sender = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    defer posix.close(sender);
    try posix.connect(sender, &address.any, address_len);

    var cycler = Cycler.init(2);

    // Oversize and malformed packets are ignored.
    const valid_pkt = "PAPERBEAT/1 120 0 4 1 0 artery";
    _ = try posix.send(sender, valid_pkt ++ " " ** 280, 0);
    _ = try posix.send(sender, "PAPERBEAT/1 nan 0 4 1 0", 0);
    try waitForDatagram(receiver.fd);
    std.Thread.sleep(10 * ms);
    try testing.expect(!try receiver.pollCycle(&cycler, true, false));
    try testing.expect(cycler.last_bar == null);

    // Lock at beat 0 (bar 0).
    _ = try posix.send(sender, valid_pkt, 0);
    try waitForDatagram(receiver.fd);
    try testing.expect(!try receiver.pollCycle(&cycler, true, false));
    try testing.expectEqual(@as(?f64, 0), cycler.last_bar);
    try testing.expectEqual(@as(u8, 2), cycler.bars_remaining);

    // Advance to bar 1 (beat 4): 1 bar remaining, no trigger yet.
    _ = try posix.send(sender, "PAPERBEAT/1 120 4 4 1 1", 0);
    try waitForDatagram(receiver.fd);
    try testing.expect(!try receiver.pollCycle(&cycler, true, false));
    try testing.expectEqual(@as(u8, 1), cycler.bars_remaining);

    // The first slice contains an obsolete transport jump. It must not
    // trigger or replace the anchor; the tail at beat 8 wins after EAGAIN.
    const prior_rx = receiver.oscillator.anchor.?.rx_ns;
    try queueFixturePackets(sender, "PAPERBEAT/1 120 64 4 1 2", Receiver.drain_budget);
    _ = try posix.send(sender, "PAPERBEAT/1 120 8 4 1 3", 0);
    try waitForDatagram(receiver.fd);
    std.Thread.sleep(30 * ms); // Loopback delivery can be asynchronous.
    try testing.expect(!try receiver.pollCycle(&cycler, true, false));
    try testing.expectEqual(prior_rx, receiver.oscillator.anchor.?.rx_ns);
    try testing.expectEqual(@as(?f64, 1), cycler.last_bar);
    try waitForDatagram(receiver.fd);
    try testing.expect(try receiver.pollCycle(&cycler, true, false));
    try testing.expectEqual(@as(?f64, 2), cycler.last_bar);
    try testing.expectEqual(@as(u8, 2), cycler.bars_remaining);

    var fds = [_]posix.pollfd{.{ .fd = receiver.fd, .events = posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 0), try posix.poll(&fds, 0));
    try testing.expect(!try receiver.pollCycle(&cycler, true, false));
}

test "bar cycler handles 3/4 time, 64-bar max, 8-bar cycle over 4-bar loop, mid-bar rewind, and retryNextBar" {
    const s = std.time.ns_per_s;
    // 3/4 waltz (quantum=3) with cycle_bars=64.
    var osc: Oscillator = .{};
    var waltz = Cycler.init(64);
    osc.receive(.{ .bpm = 180, .beat = 0, .quantum = 3, .playing = true, .source_ts_ns = 0 }, 0);
    try testing.expect(!waltz.observe(osc.sample(0), true, false));
    try testing.expectEqual(@as(u8, 64), waltz.bars_remaining);
    // Advance 63 bars (189 beats) -> 1 bar remaining, no trigger.
    osc.receive(.{ .bpm = 180, .beat = 189, .quantum = 3, .playing = true, .source_ts_ns = 0 }, 100 * ms);
    try testing.expect(!waltz.observe(osc.sample(100 * ms), true, false));
    try testing.expectEqual(@as(u8, 1), waltz.bars_remaining);
    // Cross bar 64 (beat 192) -> trigger!
    osc.receive(.{ .bpm = 180, .beat = 192, .quantum = 3, .playing = true, .source_ts_ns = 0 }, 200 * ms);
    try testing.expect(waltz.observe(osc.sample(200 * ms), true, false));
    try testing.expectEqual(@as(u8, 64), waltz.bars_remaining);

    // Simulated warmup failure -> retryNextBar fires on bar 65 (beat 195).
    waltz.retryNextBar();
    try testing.expectEqual(@as(u8, 1), waltz.bars_remaining);
    osc.receive(.{ .bpm = 180, .beat = 195, .quantum = 3, .playing = true, .source_ts_ns = 0 }, 300 * ms);
    try testing.expect(waltz.observe(osc.sample(300 * ms), true, false));

    // 8-bar cycle across two passes of a 4-bar loop [0, 16) triggers only on pass 2.
    const base: Packet = .{ .bpm = 240, .beat = 0, .quantum = 4, .playing = true, .source_ts_ns = 0 };
    const steps = [_]struct { t_ms: u64, beat: ?f64 }{
        .{ .t_ms = 0, .beat = 0.0 },
        .{ .t_ms = 1000, .beat = 4.0 },
        .{ .t_ms = 2000, .beat = 8.0 },
        .{ .t_ms = 3000, .beat = 12.0 },
        .{ .t_ms = 3950, .beat = 15.8 },
        .{ .t_ms = 4000, .beat = null },
        .{ .t_ms = 4005, .beat = 0.02 }, // pass 1 end: 4 bars left
        .{ .t_ms = 5005, .beat = 4.02 },
        .{ .t_ms = 6005, .beat = 8.02 },
        .{ .t_ms = 7005, .beat = 12.02 },
        .{ .t_ms = 7955, .beat = 15.82 },
        .{ .t_ms = 8000, .beat = null },
        .{ .t_ms = 8005, .beat = 0.02 }, // pass 2 end: exactly one trigger, empty poll or reset
        .{ .t_ms = 8030, .beat = null },
    };
    for ([_]bool{ true, false }) |empty_polls| {
        var rx: Receiver = .{
            .fd = -1,
            .clocks = .{ .realtime = 100 * s, .monotonic = 10 * s },
        };
        var eight = Cycler.init(8);
        for (steps) |step| {
            if (!empty_polls and (step.t_ms == 4000 or step.t_ms == 8000)) continue;
            const c_now: Clocks = .{
                .realtime = 100 * s + @as(i128, step.t_ms) * ms,
                .monotonic = 10 * s + step.t_ms * ms,
            };
            const received: ?Receiver.Received = if (step.beat) |beat| blk: {
                var pkt = base;
                pkt.beat = beat;
                break :blk .{ .packet = pkt, .timestamp = c_now.realtime };
            } else null;
            const expect_trigger = step.t_ms == @as(u64, if (empty_polls) 8000 else 8005);
            try testing.expectEqual(expect_trigger, rx.applyBatchWithCycler(c_now, c_now, received, false, &eight, true, false));
            if (step.t_ms == 4005) try testing.expectEqual(@as(u8, 4), eight.bars_remaining);
        }
    }

    // Manual mid-bar rewind (beat 14.2 -> 0.0) does NOT trigger and restarts the 8-bar count.
    var rewind_c = Cycler.init(4);
    var rx2: Receiver = .{ .fd = -1, .clocks = .{ .realtime = 100 * s, .monotonic = 10 * s } };
    for ([_]struct { t_ms: u64, beat: f64 }{
        .{ .t_ms = 0, .beat = 0.0 },
        .{ .t_ms = 1000, .beat = 4.0 },
        .{ .t_ms = 2000, .beat = 8.0 },
        .{ .t_ms = 3000, .beat = 12.0 },
        .{ .t_ms = 3550, .beat = 14.2 },
        .{ .t_ms = 3600, .beat = 0.0 },
    }) |step| {
        const c_now: Clocks = .{
            .realtime = 100 * s + @as(i128, step.t_ms) * ms,
            .monotonic = 10 * s + step.t_ms * ms,
        };
        var pkt = base;
        pkt.beat = step.beat;
        try testing.expect(!rx2.applyBatchWithCycler(c_now, c_now, .{ .packet = pkt, .timestamp = c_now.realtime }, false, &rewind_c, true, false));
    }
    try testing.expectEqual(@as(f64, 0), rewind_c.last_bar.?);
    try testing.expectEqual(@as(u8, 4), rewind_c.bars_remaining);
}

test "coalesced stop and restart across UDP slices snaps without replaying the stop" {
    var receiver = try Receiver.init(0);
    defer receiver.deinit();
    var address: std.net.Address = undefined;
    var address_len: posix.socklen_t = @sizeOf(std.net.Address);
    try posix.getsockname(receiver.fd, &address.any, &address_len);
    const sender = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    defer posix.close(sender);
    try posix.connect(sender, &address.any, address_len);

    var cycler = Cycler.init(4);
    _ = try posix.send(sender, "PAPERBEAT/1 120 64 4 1 0", 0);
    try waitForDatagram(receiver.fd);
    try testing.expect(!try receiver.pollCycle(&cycler, true, false));
    const initial = receiver.oscillator.anchor.?;

    std.Thread.sleep(50 * ms);
    const predicted = initial.beat + initial.advance(try monotonicNs());
    var stop_buf: [64]u8 = undefined;
    const stop_pkt = try std.fmt.bufPrint(&stop_buf, "PAPERBEAT/1 120 {d:.4} 4 0 0", .{predicted});
    _ = try posix.send(sender, stop_pkt, 0);
    try queueFixturePackets(sender, "invalid", Receiver.drain_budget - 1);
    try waitForDatagram(receiver.fd);
    std.Thread.sleep(30 * ms);
    try testing.expect(!try receiver.pollCycle(&cycler, true, false));
    // Even with exactly one slice queued, we need a dispatch to finish the
    // batch. No readiness event is required, including while unarmed/swapping.
    var fds = [_]posix.pollfd{.{ .fd = receiver.fd, .events = posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 0), try posix.poll(&fds, 0));
    try testing.expectEqual(@as(?i64, 42), try receiver.nextDeadlineMs(cycler, false, true, 42));
    try testing.expect(receiver.oscillator.anchor.?.playing);
    const restart_beat = initial.beat + initial.advance(try monotonicNs()) + 0.25;
    var restart_buf: [64]u8 = undefined;
    const restart_pkt = try std.fmt.bufPrint(&restart_buf, "PAPERBEAT/1 120 {d:.4} 4 1 0", .{restart_beat});
    _ = try posix.send(sender, restart_pkt, 0);
    try waitForDatagram(receiver.fd);
    std.Thread.sleep(20 * ms);
    try testing.expect(!try receiver.pollCycle(&cycler, true, false));
    const snapped = receiver.oscillator.anchor.?;
    try testing.expect(snapped.playing);
    try testing.expectEqual(@as(f64, 0), snapped.correction);
    try testing.expectApproxEqAbs(restart_beat, snapped.beat, 0.0005);
}
