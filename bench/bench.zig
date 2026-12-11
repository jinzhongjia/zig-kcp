//! Micro benchmarks: `zig build bench`

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const kcp = @import("kcp");
const Session = kcp.Session;
const Header = kcp.Header;

const Result = struct {
    ops: u64,
    bytes: u64 = 0,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buf);
    const out = &stdout.interface;

    try out.print("{s:<36} {s:>14} {s:>12} {s:>12}\n", .{
        "benchmark",
        "ops/s",
        "ns/op",
        "MB/s",
    });
    try out.print("{s:-<77}\n", .{""});

    try run(out, io, "init + deinit", benchInitDeinit, .{gpa});
    try run(out, io, "header encode + decode", benchHeader, .{});
    try run(out, io, "update (idle)", benchIdleUpdate, .{gpa});
    inline for (.{
        64,
        1024,
        8192,
        64 * 1024,
    }) |size| {
        try run(
            out,
            io,
            std.fmt.comptimePrint("send/recv {d} B message", .{size}),
            benchRoundTrip,
            .{ gpa, size },
        );
    }
    try run(out, io, "bulk transfer 64 MiB (turbo)", benchBulk, .{ gpa, 64 << 20 });
    try run(out, io, "input 1024 segments reversed", benchReordered, .{ gpa, 1024 });
    try run(out, io, "input 1024 ACKs shuffled", benchAckBurst, .{ gpa, 1024 });
    try out.flush();
}

fn run(out: *Io.Writer, io: Io, name: []const u8, comptime func: anytype, args: anytype) !void {
    const start = Io.Clock.awake.now(io);
    const result: Result = try @call(.auto, func, args);
    const ns: f64 = @floatFromInt(start.durationTo(Io.Clock.awake.now(io)).toNanoseconds());
    const ops: f64 = @floatFromInt(result.ops);
    try out.print("{s:<36} {d:>14.0} {d:>12.1}", .{
        name,
        ops / (ns / 1e9),
        ns / ops,
    });
    if (result.bytes > 0) {
        try out.print(
            " {d:>12.1}",
            .{@as(f64, @floatFromInt(result.bytes)) / (ns / 1e9) / (1 << 20)},
        );
    }
    try out.writeByte('\n');
    try out.flush();
}

/// Two control blocks wired back to back with no loss and zero latency.
const Pair = struct {
    a: Session,
    b: Session,

    fn init(pair: *Pair, gpa: Allocator, options: Session.Options) !void {
        var o = options;
        o.output = .init(&pair.b, deliver);
        pair.a = try .init(gpa, 1, o);
        errdefer pair.a.deinit();
        o.output = .init(&pair.a, deliver);
        pair.b = try .init(gpa, 1, o);
    }

    fn deinit(pair: *Pair) void {
        pair.a.deinit();
        pair.b.deinit();
    }

    fn deliver(peer: *Session, packet: []const u8) !void {
        try peer.input(packet);
    }

    fn tick(pair: *Pair, now: u32) !void {
        try pair.a.update(now);
        try pair.b.update(now);
    }
};

fn benchInitDeinit(gpa: Allocator) !Result {
    const n = 20_000;
    for (0..n) |i| {
        var k: Session = try .init(gpa, @intCast(i), .{});
        k.deinit();
    }
    return .{ .ops = n };
}

fn benchHeader() !Result {
    const n = 10_000_000;
    var buf: [Header.size]u8 = undefined;
    var h: Header = .{
        .conv = 1,
        .cmd = .push,
        .frg = 0,
        .wnd = 128,
        .ts = 0,
        .sn = 0,
        .una = 0,
        .len = 0,
    };
    for (0..n) |i| {
        h.sn = @truncate(i);
        h.encode(&buf);
        std.mem.doNotOptimizeAway(&buf);
        h = .decode(&buf);
    }
    std.mem.doNotOptimizeAway(h);
    return .{ .ops = n };
}

fn benchIdleUpdate(gpa: Allocator) !Result {
    const n = 1_000_000;
    var k: Session = try .init(gpa, 1, .{ .mode = .turbo });
    defer k.deinit();
    for (0..n) |i| try k.update(@intCast(i * 10));
    return .{ .ops = n };
}

fn benchRoundTrip(gpa: Allocator, comptime size: usize) !Result {
    const n = 20_000;
    var pair: Pair = undefined;
    try pair.init(gpa, .{ .mode = .turbo });
    defer pair.deinit();

    var msg: [size]u8 = undefined;
    @memset(&msg, 0xaa);
    var buf: [size]u8 = undefined;
    var now: u32 = 0;
    for (0..n) |_| {
        _ = try pair.a.send(&msg);
        while (true) : (now += 10) {
            try pair.tick(now);
            if (pair.b.recv(&buf)) |_| break else |err| switch (err) {
                error.NoData => {},
                else => return err,
            }
        }
    }
    return .{ .ops = n, .bytes = n * size };
}

fn benchBulk(gpa: Allocator, total: usize) !Result {
    var pair: Pair = undefined;
    try pair.init(gpa, .{
        .mode = .turbo,
        .snd_wnd = 1024,
        .rcv_wnd = 1024,
    });
    defer pair.deinit();

    const chunk_len = pair.a.mss;
    const chunk = try gpa.alloc(u8, chunk_len);
    defer gpa.free(chunk);
    @memset(chunk, 0x55);
    const buf = try gpa.alloc(u8, chunk_len);
    defer gpa.free(buf);

    var sent: usize = 0;
    var received: usize = 0;
    var now: u32 = 0;
    while (received < total) : (now += 10) {
        while (sent < total and pair.a.waitSnd() < 2048) sent += try pair.a.send(chunk);
        try pair.tick(now);
        while (pair.b.recv(buf)) |len| received += len else |_| {}
    }
    return .{ .ops = total / chunk_len, .bytes = total };
}

fn encodeSegment(buf: []u8, h: Header, payload: []const u8) []u8 {
    var header = h;
    header.len = @intCast(payload.len);
    header.encode(buf[0..Header.size]);
    @memcpy(buf[Header.size..][0..payload.len], payload);
    return buf[0 .. Header.size + payload.len];
}

fn benchReordered(gpa: Allocator, count: u32) !Result {
    const rounds = 200;
    var payload: [512]u8 = undefined;
    @memset(&payload, 0x11);
    var pkt: [Header.size + payload.len]u8 = undefined;
    var buf: [payload.len]u8 = undefined;

    for (0..rounds) |_| {
        var k: Session = try .init(gpa, 1, .{ .rcv_wnd = count });
        defer k.deinit();
        var sn = count;
        while (sn > 0) {
            sn -= 1;
            try k.input(encodeSegment(&pkt, .{
                .conv = 1,
                .cmd = .push,
                .frg = 0,
                .wnd = 128,
                .ts = 0,
                .sn = sn,
                .una = 0,
                .len = 0,
            }, &payload));
        }
        for (0..count) |_| _ = try k.recv(&buf);
    }
    return .{ .ops = rounds * count, .bytes = rounds * count * payload.len };
}

fn benchAckBurst(gpa: Allocator, count: u32) !Result {
    const rounds = 200;
    var prng: std.Random.DefaultPrng = .init(42);
    const order = try gpa.alloc(u32, count);
    defer gpa.free(order);
    for (order, 0..) |*o, i| o.* = @intCast(i);

    var pkt: [Header.size]u8 = undefined;
    for (0..rounds) |_| {
        var k: Session = try .init(gpa, 1, .{
            .mode = .turbo,
            .snd_wnd = count,
            .rcv_wnd = count,
        });
        defer k.deinit();
        k.rmt_wnd = count;
        for (0..count) |_| _ = try k.send("payload");
        try k.update(0);
        try k.update(10);

        prng.random().shuffle(u32, order);
        for (order) |sn| {
            // una stays 0 so every ACK is selective.
            try k.input(encodeSegment(&pkt, .{
                .conv = 1,
                .cmd = .ack,
                .frg = 0,
                .wnd = @intCast(count),
                .ts = 0,
                .sn = sn,
                .una = 0,
                .len = 0,
            }, ""));
        }
        std.debug.assert(k.waitSnd() == 0);
    }
    return .{ .ops = rounds * count };
}
