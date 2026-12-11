//! Differential conformance test against upstream `ikcp.c` (vendor/ikcp).
//!
//!     zig build conformance
//!
//! Each scenario runs twice through the same simulated network: once with
//! the C implementation and once with this library, using the same random
//! seed. Every datagram emitted is hashed, as is every delivered message.
//! Because loss/latency decisions consume the shared RNG per datagram, any
//! behavioural difference changes everything downstream — so results must be
//! bit-for-bit identical, not merely close.

const std = @import("std");
const Allocator = std.mem.Allocator;
const kcp = @import("kcp");
const Session = kcp.Session;

const conv: u32 = 0x11223344;

const c = struct {
    const ikcpcb = opaque {};
    const OutputFn = *const fn ([*]const u8, c_int, ?*ikcpcb, ?*anyopaque) callconv(.c) c_int;
    extern fn ikcp_create(conv: u32, user: ?*anyopaque) ?*ikcpcb;
    extern fn ikcp_release(k: *ikcpcb) void;
    extern fn ikcp_setoutput(k: *ikcpcb, output: OutputFn) void;
    extern fn ikcp_update(k: *ikcpcb, current: u32) void;
    extern fn ikcp_send(k: *ikcpcb, buf: [*]const u8, len: c_int) c_int;
    extern fn ikcp_recv(k: *ikcpcb, buf: [*]u8, len: c_int) c_int;
    extern fn ikcp_input(k: *ikcpcb, data: [*]const u8, size: c_long) c_int;
    extern fn ikcp_wndsize(k: *ikcpcb, sndwnd: c_int, rcvwnd: c_int) c_int;
    extern fn ikcp_nodelay(
        k: *ikcpcb,
        nodelay: c_int,
        interval: c_int,
        resend: c_int,
        nc: c_int,
    ) c_int;
    extern fn ikcp_waitsnd(k: *const ikcpcb) c_int;
    extern fn shim_xmit(k: *const ikcpcb) u32;
    extern fn shim_set_stream(k: *ikcpcb, stream: c_int) void;
};

//=====================================================================
// Scenarios
//=====================================================================

/// `ikcp_nodelay` arguments.
const Nodelay = struct {
    nodelay: u2,
    interval: u32,
    resend: u32,
    nc: bool,
};

const Scenario = struct {
    name: []const u8,
    nodelay: Nodelay,
    loss_percent: u8,
    seed: u64,
    workload: enum {
        /// ikcp test.cpp style: A sends a timestamped 8-byte message every
        /// 20ms, B echoes it, A measures RTT.
        echo,
        /// Both sides push messages of random size (1 B .. 4 KiB) as fast as
        /// the send window allows.
        bulk,
    },
    stream: bool = false,
};

const default: Nodelay = .{
    .nodelay = 0,
    .interval = 10,
    .resend = 0,
    .nc = false,
};
const normal: Nodelay = .{
    .nodelay = 0,
    .interval = 10,
    .resend = 0,
    .nc = true,
};
const fast: Nodelay = .{
    .nodelay = 1,
    .interval = 10,
    .resend = 2,
    .nc = true,
};
const aggressive: Nodelay = .{
    .nodelay = 2,
    .interval = 20,
    .resend = 3,
    .nc = false,
};

const loss_rates = [_]u8{
    0,
    5,
    10,
};
const echo_seeds = [_]u64{
    0x5eed,
    1,
    2,
};
const echo_modes = [_]struct { []const u8, Nodelay }{
    .{ "default", default },
    .{ "normal", normal },
    .{ "fast", fast },
    .{ "nodelay=2", aggressive },
};

const scenarios = blk: {
    var list: []const Scenario = &.{};
    for (loss_rates) |loss| {
        for (echo_seeds) |seed| {
            for (echo_modes) |entry| {
                list = list ++ [_]Scenario{.{
                    .name = entry[0],
                    .nodelay = entry[1],
                    .loss_percent = loss,
                    .seed = seed,
                    .workload = .echo,
                }};
            }
        }
        for ([_]u64{ 7, 8 }) |seed| {
            list = list ++ [_]Scenario{
                .{
                    .name = "bulk default",
                    .nodelay = default,
                    .loss_percent = loss,
                    .seed = seed,
                    .workload = .bulk,
                },
                .{
                    .name = "bulk fast",
                    .nodelay = fast,
                    .loss_percent = loss,
                    .seed = seed,
                    .workload = .bulk,
                },
                .{
                    .name = "bulk stream",
                    .nodelay = fast,
                    .loss_percent = loss,
                    .seed = seed,
                    .workload = .bulk,
                    .stream = true,
                },
            };
        }
    }
    break :blk list;
};

//=====================================================================
// Simulated network
//=====================================================================

/// One direction of the link: random loss and latency, delivered in time
/// order (stable), so jitter reorders packets.
const Pipe = struct {
    gpa: Allocator,
    rng: *std.Random.DefaultPrng,
    now: *const u32,
    loss_percent: u8,
    queue: std.ArrayList(Packet) = .empty,
    datagrams: u64 = 0,
    wire_hash: std.hash.Wyhash = .init(0),

    const Packet = struct { at: u32, data: []u8 };

    fn transmit(pipe: *Pipe, packet: []const u8) !void {
        pipe.datagrams += 1;
        pipe.wire_hash.update(std.mem.asBytes(&@as(u32, @intCast(packet.len))));
        pipe.wire_hash.update(packet);

        const random = pipe.rng.random();
        if (random.uintLessThan(u8, 100) < pipe.loss_percent) return;
        const at = pipe.now.* + random.intRangeAtMost(u32, 60, 125) / 2;
        var i = pipe.queue.items.len;
        while (i > 0 and pipe.queue.items[i - 1].at > at) i -= 1;
        const data = try pipe.gpa.dupe(u8, packet);
        errdefer pipe.gpa.free(data);
        try pipe.queue.insert(pipe.gpa, i, .{ .at = at, .data = data });
    }

    fn next(pipe: *Pipe) ?[]u8 {
        if (pipe.queue.items.len == 0 or pipe.queue.items[0].at > pipe.now.*) return null;
        return pipe.queue.orderedRemove(0).data;
    }

    fn deinit(pipe: *Pipe) void {
        for (pipe.queue.items) |p| pipe.gpa.free(p.data);
        pipe.queue.deinit(pipe.gpa);
    }
};

//=====================================================================
// Implementations under test
//=====================================================================

const CImpl = struct {
    k: *c.ikcpcb,

    fn output(buf: [*]const u8, len: c_int, _: ?*c.ikcpcb, user: ?*anyopaque) callconv(.c) c_int {
        const pipe: *Pipe = @ptrCast(@alignCast(user.?));
        pipe.transmit(buf[0..@intCast(len)]) catch @panic("OOM");
        return 0;
    }

    fn init(_: Allocator, pipe: *Pipe, s: Scenario) !CImpl {
        const k = c.ikcp_create(conv, pipe) orelse return error.OutOfMemory;
        c.ikcp_setoutput(k, output);
        _ = c.ikcp_wndsize(k, 128, 128);
        _ = c.ikcp_nodelay(
            k,
            s.nodelay.nodelay,
            @intCast(s.nodelay.interval),
            @intCast(s.nodelay.resend),
            @intFromBool(s.nodelay.nc),
        );
        c.shim_set_stream(k, @intFromBool(s.stream));
        return .{ .k = k };
    }
    fn deinit(i: *CImpl) void {
        c.ikcp_release(i.k);
    }
    fn update(i: *CImpl, now: u32) !void {
        c.ikcp_update(i.k, now);
    }
    fn send(i: *CImpl, data: []const u8) !void {
        if (c.ikcp_send(i.k, data.ptr, @intCast(data.len)) < 0) return error.SendFailed;
    }
    fn input(i: *CImpl, data: []const u8) !void {
        if (c.ikcp_input(i.k, data.ptr, @intCast(data.len)) < 0) return error.InputFailed;
    }
    fn recv(i: *CImpl, buf: []u8) ?usize {
        const n = c.ikcp_recv(i.k, buf.ptr, @intCast(buf.len));
        return if (n < 0) null else @intCast(n);
    }
    fn waitSnd(i: *CImpl) u32 {
        return @intCast(c.ikcp_waitsnd(i.k));
    }
    fn xmit(i: *CImpl) u32 {
        return c.shim_xmit(i.k);
    }
};

const ZigImpl = struct {
    k: Session,

    fn init(gpa: Allocator, pipe: *Pipe, s: Scenario) !ZigImpl {
        return .{ .k = try .init(gpa, conv, .{
            .output = .init(pipe, Pipe.transmit),
            .snd_wnd = 128,
            .rcv_wnd = 128,
            .stream = s.stream,
            .mode = .{
                .nodelay = @fromBackingInt(@intCast(s.nodelay.nodelay)),
                .interval = s.nodelay.interval,
                .fast_resend = s.nodelay.resend,
                .congestion_control = !s.nodelay.nc,
            },
        }) };
    }
    fn deinit(i: *ZigImpl) void {
        i.k.deinit();
    }
    fn update(i: *ZigImpl, now: u32) !void {
        try i.k.update(now);
    }
    fn send(i: *ZigImpl, data: []const u8) !void {
        _ = try i.k.send(data);
    }
    fn input(i: *ZigImpl, data: []const u8) !void {
        try i.k.input(data);
    }
    fn recv(i: *ZigImpl, buf: []u8) ?usize {
        return i.k.recv(buf) catch null;
    }
    fn waitSnd(i: *ZigImpl) u32 {
        return i.k.waitSnd();
    }
    fn xmit(i: *ZigImpl) u32 {
        return i.k.xmit;
    }
};

//=====================================================================
// Runner
//=====================================================================

const Outcome = struct {
    wire_hash: [2]u64,
    data_hash: [2]u64,
    datagrams: [2]u64,
    retransmits: u32,
    elapsed_ms: u32,
    avg_rtt: u64 = 0,
    max_rtt: u64 = 0,

    fn eql(a: Outcome, b: Outcome) bool {
        return std.meta.eql(a, b);
    }
};

const time_limit_ms = 600_000;

fn run(comptime Impl: type, gpa: Allocator, s: Scenario) !Outcome {
    var now: u32 = 0;
    var rng: std.Random.DefaultPrng = .init(s.seed);
    var pipes: [2]Pipe = .{
        .{
            .gpa = gpa,
            .rng = &rng,
            .now = &now,
            .loss_percent = s.loss_percent,
        },
        .{
            .gpa = gpa,
            .rng = &rng,
            .now = &now,
            .loss_percent = s.loss_percent,
        },
    };
    defer for (&pipes) |*p| p.deinit();

    var peers: [2]Impl = undefined;
    peers[0] = try .init(gpa, &pipes[0], s);
    defer peers[0].deinit();
    peers[1] = try .init(gpa, &pipes[1], s);
    defer peers[1].deinit();

    var data_hash: [2]std.hash.Wyhash = .{ .init(0), .init(0) };
    var buf: [8192]u8 = undefined;
    var outcome: Outcome = undefined;

    switch (s.workload) {
        .echo => {
            const messages = 1000;
            var next_send: u32 = 0;
            var sent: u32 = 0;
            var echoed: u32 = 0;
            var sum_rtt: u64 = 0;
            var max_rtt: u64 = 0;
            while (echoed < messages) : (now += 1) {
                if (now > time_limit_ms) return error.Stalled;
                try peers[0].update(now);
                try peers[1].update(now);
                while (sent < messages and now >= next_send) : (next_send += 20) {
                    var msg: [8]u8 = undefined;
                    std.mem.writeInt(u32, msg[0..4], sent, .little);
                    std.mem.writeInt(u32, msg[4..8], now, .little);
                    try peers[0].send(&msg);
                    sent += 1;
                }
                try deliver(gpa, &pipes, &peers);
                while (peers[1].recv(&buf)) |n| {
                    data_hash[1].update(buf[0..n]);
                    try peers[1].send(buf[0..n]);
                }
                while (peers[0].recv(&buf)) |n| {
                    data_hash[0].update(buf[0..n]);
                    const rtt = now - std.mem.readInt(u32, buf[4..8], .little);
                    sum_rtt += rtt;
                    max_rtt = @max(max_rtt, rtt);
                    echoed += 1;
                }
            }
            outcome.avg_rtt = sum_rtt / messages;
            outcome.max_rtt = max_rtt;
        },
        .bulk => {
            const per_side = 400;
            var gens: [2]std.Random.DefaultPrng = .{
                .init(s.seed *% 31 + 1),
                .init(s.seed *% 31 + 2),
            };
            var sent: [2]u64 = @splat(0);
            var received: [2]u64 = @splat(0);
            var expected: [2]u64 = @splat(0);
            var msg: [4096]u8 = undefined;
            while (true) : (now += 1) {
                if (now > time_limit_ms) return error.Stalled;
                for (0..2) |side| {
                    while (sent[side] < per_side and peers[side].waitSnd() < 256) {
                        const len = gens[side].random().intRangeAtMost(usize, 1, msg.len);
                        gens[side].random().bytes(msg[0..len]);
                        try peers[side].send(msg[0..len]);
                        expected[1 - side] += len;
                        sent[side] += 1;
                    }
                }
                try peers[0].update(now);
                try peers[1].update(now);
                try deliver(gpa, &pipes, &peers);
                for (0..2) |side| {
                    while (peers[side].recv(&buf)) |n| {
                        data_hash[side].update(buf[0..n]);
                        received[side] += n;
                    }
                }
                if (sent[0] == per_side and sent[1] == per_side and
                    received[0] == expected[0] and received[1] == expected[1]) break;
            }
            outcome.avg_rtt = 0;
            outcome.max_rtt = 0;
        },
    }

    outcome.wire_hash = .{ pipes[0].wire_hash.final(), pipes[1].wire_hash.final() };
    outcome.data_hash = .{ data_hash[0].final(), data_hash[1].final() };
    outcome.datagrams = .{ pipes[0].datagrams, pipes[1].datagrams };
    outcome.retransmits = peers[0].xmit() + peers[1].xmit();
    outcome.elapsed_ms = now;
    return outcome;
}

fn deliver(gpa: Allocator, pipes: *[2]Pipe, peers: anytype) !void {
    for (pipes, 0..) |*pipe, from| {
        while (pipe.next()) |packet| {
            defer gpa.free(packet);
            try peers[1 - from].input(packet);
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buf);
    const out = &stdout.interface;

    try out.print("{s:<14} {s:>5} {s:>6} {s:>9} {s:>9} {s:>9} {s:>6} {s:>11}  result\n", .{
        "scenario", "loss", "seed", "avg rtt", "max rtt", "time", "xmit", "datagrams",
    });

    var failures: usize = 0;
    for (scenarios) |s| {
        const expected = try run(CImpl, gpa, s);
        const actual = try run(ZigImpl, gpa, s);
        const ok = expected.eql(actual);
        if (!ok) failures += 1;
        try out.print("{s:<14} {d:>4}% {x:>6} {d:>7}ms {d:>7}ms {d:>7}ms {d:>6} {d:>11}  {s}\n", .{
            s.name,
            s.loss_percent,
            s.seed,
            actual.avg_rtt,
            actual.max_rtt,
            actual.elapsed_ms,
            actual.retransmits,
            actual.datagrams[0] + actual.datagrams[1],
            if (ok) "identical" else "MISMATCH",
        });
        if (!ok) try out.print("    C:   {any}\n    Zig: {any}\n", .{ expected, actual });
        try out.flush();
    }

    try out.print(
        "\n{d}/{d} scenarios bit-identical to ikcp.c\n",
        .{ scenarios.len - failures, scenarios.len },
    );
    try out.flush();
    if (failures > 0) std.process.exit(1);
}
