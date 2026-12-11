//! Compares KCP modes over a simulated lossy, jittery network, in the spirit
//! of the original ikcp `test.cpp`. Runs on a virtual clock, so results are
//! deterministic and finish instantly.
//!
//!     zig build sim -- [loss_percent=10] [rtt_min=60] [rtt_max=125] [messages=1000]

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const kcp = @import("kcp");
const Session = kcp.Session;

const Link = struct {
    loss_percent: u8,
    rtt_min: u32,
    rtt_max: u32,
};

/// One direction of a lossy link. Packets are delivered in timestamp order,
/// so jitter reorders them.
const Pipe = struct {
    gpa: Allocator,
    link: Link,
    rng: *std.Random.DefaultPrng,
    now: *const u32,
    queue: std.PriorityQueue(Packet, void, Packet.order) = .empty,
    seq: u64 = 0,

    const Packet = struct {
        at: u32,
        seq: u64,
        data: []u8,

        fn order(_: void, a: Packet, b: Packet) std.math.Order {
            return switch (std.math.order(Session.timeDiff(a.at, b.at), 0)) {
                .eq => std.math.order(a.seq, b.seq),
                else => |o| o,
            };
        }
    };

    fn send(pipe: *Pipe, packet: []const u8) !void {
        const random = pipe.rng.random();
        if (random.uintLessThan(u8, 100) < pipe.link.loss_percent) return;
        const one_way = random.intRangeAtMost(u32, pipe.link.rtt_min, pipe.link.rtt_max) / 2;
        try pipe.queue.push(pipe.gpa, .{
            .at = pipe.now.* +% one_way,
            .seq = pipe.seq,
            .data = try pipe.gpa.dupe(u8, packet),
        });
        pipe.seq += 1;
    }

    fn deliver(pipe: *Pipe, to: *Session) !void {
        while (pipe.queue.peek()) |p| {
            if (Session.timeDiff(pipe.now.*, p.at) < 0) break;
            _ = pipe.queue.pop();
            defer pipe.gpa.free(p.data);
            try to.input(p.data);
        }
    }

    fn deinit(pipe: *Pipe) void {
        while (pipe.queue.pop()) |p| pipe.gpa.free(p.data);
        pipe.queue.deinit(pipe.gpa);
    }
};

const Stats = struct {
    avg_rtt: u64,
    max_rtt: u32,
    elapsed_ms: u32,
    retransmits: u32,
    datagrams: u64,
};

fn simulate(gpa: Allocator, mode: Session.Mode, link: Link, messages: u32, seed: u64) !Stats {
    var now: u32 = 0;
    var rng: std.Random.DefaultPrng = .init(seed);
    var ab: Pipe = .{
        .gpa = gpa,
        .link = link,
        .rng = &rng,
        .now = &now,
    };
    defer ab.deinit();
    var ba: Pipe = .{
        .gpa = gpa,
        .link = link,
        .rng = &rng,
        .now = &now,
    };
    defer ba.deinit();

    const options: Session.Options = .{
        .mode = mode,
        .snd_wnd = 128,
        .rcv_wnd = 128,
    };
    var a: Session = try .init(gpa, 0x11223344, options);
    defer a.deinit();
    a.output = .init(&ab, Pipe.send);
    var b: Session = try .init(gpa, 0x11223344, options);
    defer b.deinit();
    b.output = .init(&ba, Pipe.send);

    var next_send_at: u32 = 0;
    var sent: u32 = 0;
    var echoed: u32 = 0;
    var sum_rtt: u64 = 0;
    var max_rtt: u32 = 0;
    var buf: [64]u8 = undefined;

    // A sends a timestamped message every 20ms; B echoes it back; A measures RTT.
    while (echoed < messages) : (now +%= 1) {
        if (now > 3_600_000) return error.Stalled;
        try a.update(now);
        try b.update(now);

        while (sent < messages) : (next_send_at += 20) {
            if (Session.timeDiff(now, next_send_at) < 0) break;
            var msg: [8]u8 = undefined;
            std.mem.writeInt(u32, msg[0..4], sent, .little);
            std.mem.writeInt(u32, msg[4..8], now, .little);
            _ = try a.send(&msg);
            sent += 1;
        }

        try ab.deliver(&b);
        try ba.deliver(&a);

        while (b.recv(&buf)) |n| _ = try b.send(buf[0..n]) else |_| {}
        while (a.recv(&buf)) |n| {
            std.debug.assert(n == 8);
            std.debug.assert(std.mem.readInt(u32, buf[0..4], .little) == echoed);
            const rtt = now -% std.mem.readInt(u32, buf[4..8], .little);
            sum_rtt += rtt;
            max_rtt = @max(max_rtt, rtt);
            echoed += 1;
        } else |_| {}
    }

    return .{
        .avg_rtt = sum_rtt / messages,
        .max_rtt = max_rtt,
        .elapsed_ms = now,
        .retransmits = a.xmit + b.xmit,
        .datagrams = ab.seq + ba.seq,
    };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const loss = try parseArg(u8, args, 1, 10);
    const rtt_min = try parseArg(u32, args, 2, 60);
    const rtt_max = try parseArg(u32, args, 3, 125);
    const messages = try parseArg(u32, args, 4, 1000);
    const link: Link = .{
        .loss_percent = loss,
        .rtt_min = rtt_min,
        .rtt_max = @max(rtt_min, rtt_max),
    };

    var buf: [1024]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buf);
    const out = &stdout.interface;

    try out.print("link: {d}% loss, rtt {d}-{d}ms, {d} messages (virtual time)\n\n", .{
        loss,
        link.rtt_min,
        link.rtt_max,
        messages,
    });
    try out.print("{s:<10} {s:>10} {s:>10} {s:>12} {s:>12} {s:>12}\n", .{
        "mode",
        "avg rtt",
        "max rtt",
        "total time",
        "retransmits",
        "datagrams",
    });
    try out.print("{s:-<71}\n", .{""});

    const modes = [_]struct { []const u8, Session.Mode }{
        .{ "default", .{ .interval = 10 } },
        .{ "normal", .{ .interval = 10, .congestion_control = false } },
        .{ "fast", .{
            .nodelay = .on,
            .interval = 10,
            .fast_resend = 2,
            .congestion_control = false,
        } },
        .{ "turbo", .turbo },
    };
    for (modes) |entry| {
        const name, const mode = entry;
        const s = try simulate(gpa, mode, link, messages, 0x5eed);
        try out.print("{s:<10} {d:>8}ms {d:>8}ms {d:>10}ms {d:>12} {d:>12}\n", .{
            name, s.avg_rtt, s.max_rtt, s.elapsed_ms, s.retransmits, s.datagrams,
        });
    }
    try out.flush();
}

fn parseArg(comptime T: type, args: []const [:0]const u8, index: usize, default: T) !T {
    return if (index < args.len) std.fmt.parseInt(T, args[index], 10) else default;
}
