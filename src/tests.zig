//! Behavioural tests for `Session`, driven by a deterministic network simulator
//! (virtual clock, seeded loss/latency/reordering), plus fuzz tests.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const Session = @import("Session.zig");
const wire = @import("wire.zig");
const Header = wire.Header;
const timeDiff = Session.timeDiff;

const conv: u32 = 0x11223344;

//=====================================================================
// Simulator
//=====================================================================

/// Two KCP peers connected by a simulated lossy, delaying link.
/// Holds self-references: initialize in place and do not move.
const Sim = struct {
    gpa: Allocator,
    now: u32,
    rng: std.Random.DefaultPrng,
    peers: [2]Session = undefined,
    ports: [2]Port = undefined,
    in_flight: std.ArrayList(Packet) = .empty,

    /// Per-direction link behaviour, indexed by the sending side.
    loss_percent: [2]u8 = @splat(0),
    delay_min: [2]u32 = @splat(0),
    delay_max: [2]u32 = @splat(0),
    /// Drop this many upcoming datagrams.
    drop_next: [2]u32 = @splat(0),
    blackhole: [2]bool = @splat(false),
    /// Datagrams handed to the link (including dropped ones).
    sent: [2]u32 = @splat(0),

    const Packet = struct {
        at: u32,
        to: u1,
        data: []u8,
    };

    const Port = struct {
        sim: *Sim,
        side: u1,

        fn send(port: *Port, packet: []const u8) !void {
            try port.sim.transmit(port.side, packet);
        }
    };

    const Config = struct {
        options: [2]Session.Options = .{ .{}, .{} },
        seed: u64 = 0,
        start: u32 = 0,
    };

    fn init(sim: *Sim, gpa: Allocator, config: Config) !void {
        sim.* = .{
            .gpa = gpa,
            .now = config.start,
            .rng = .init(config.seed),
        };
        for (&sim.ports, 0..) |*port, i| port.* = .{ .sim = sim, .side = @intCast(i) };

        var options = config.options;
        options[0].output = .init(&sim.ports[0], Port.send);
        options[1].output = .init(&sim.ports[1], Port.send);
        sim.peers[0] = try .init(gpa, conv, options[0]);
        errdefer sim.peers[0].deinit();
        sim.peers[1] = try .init(gpa, conv, options[1]);
    }

    fn deinit(sim: *Sim) void {
        for (&sim.peers) |*peer| peer.deinit();
        for (sim.in_flight.items) |p| sim.gpa.free(p.data);
        sim.in_flight.deinit(sim.gpa);
    }

    fn setLink(sim: *Sim, loss_percent: u8, delay_min: u32, delay_max: u32) void {
        sim.loss_percent = @splat(loss_percent);
        sim.delay_min = @splat(delay_min);
        sim.delay_max = @splat(delay_max);
    }

    fn transmit(sim: *Sim, from: u1, packet: []const u8) !void {
        sim.sent[from] += 1;
        if (sim.blackhole[from]) return;
        if (sim.drop_next[from] > 0) {
            sim.drop_next[from] -= 1;
            return;
        }
        const random = sim.rng.random();
        if (random.uintLessThan(u8, 100) < sim.loss_percent[from]) return;
        const delay = random.intRangeAtMost(
            u32,
            sim.delay_min[from],
            @max(sim.delay_min[from], sim.delay_max[from]),
        );
        const data = try sim.gpa.dupe(u8, packet);
        errdefer sim.gpa.free(data);
        try sim.in_flight.append(sim.gpa, .{
            .at = sim.now +% delay,
            .to = 1 - from,
            .data = data,
        });
    }

    fn deliver(sim: *Sim) !void {
        var i: usize = 0;
        while (i < sim.in_flight.items.len) {
            const p = sim.in_flight.items[i];
            if (timeDiff(sim.now, p.at) < 0) {
                i += 1;
                continue;
            }
            _ = sim.in_flight.orderedRemove(i);
            defer sim.gpa.free(p.data);
            try sim.peers[p.to].input(p.data);
        }
    }

    /// Advances the virtual clock by `ms` milliseconds, 1ms at a time.
    fn advance(sim: *Sim, ms: u32) !void {
        for (0..ms) |_| {
            try sim.deliver();
            for (&sim.peers) |*peer| try peer.update(sim.now);
            sim.now +%= 1;
        }
    }

    /// Advances until `peers[side]` has a complete message, then returns it.
    fn recvWithin(sim: *Sim, side: u1, buf: []u8, timeout_ms: u32) ![]u8 {
        for (0..timeout_ms) |_| {
            if (sim.peers[side].recv(buf)) |n| return buf[0..n] else |err| switch (err) {
                error.NoData => try sim.advance(1),
                else => return err,
            }
        }
        return error.Timeout;
    }
};

fn encodePacket(buf: []u8, h: Header, payload: []const u8) []u8 {
    var header = h;
    header.len = @intCast(payload.len);
    header.encode(buf[0..Header.size]);
    @memcpy(buf[Header.size..][0..payload.len], payload);
    return buf[0 .. Header.size + payload.len];
}

fn pushHeader(sn: u32, frg: u8) Header {
    return .{
        .conv = conv,
        .cmd = .push,
        .frg = frg,
        .wnd = 128,
        .ts = 0,
        .sn = sn,
        .una = 0,
        .len = 0,
    };
}

const Recorder = struct {
    packets: std.ArrayList([]u8) = .empty,
    gpa: Allocator,

    fn send(r: *Recorder, packet: []const u8) !void {
        try r.packets.append(r.gpa, try r.gpa.dupe(u8, packet));
    }

    fn deinit(r: *Recorder) void {
        for (r.packets.items) |p| r.gpa.free(p);
        r.packets.deinit(r.gpa);
    }

    fn countCommand(r: *const Recorder, cmd: wire.Command) usize {
        var n: usize = 0;
        for (r.packets.items) |packet| {
            var rest = packet;
            while (rest.len >= Header.size) {
                const h: Header = .decode(rest[0..Header.size]);
                if (h.cmd == cmd) n += 1;
                rest = rest[Header.size + h.len ..];
            }
        }
        return n;
    }
};

//=====================================================================
// Construction & configuration
//=====================================================================

test "init applies defaults" {
    var session: Session = try .init(testing.allocator, conv, .{});
    defer session.deinit();

    try testing.expectEqual(conv, session.conv);
    try testing.expectEqual(Session.mtu_default, session.mtu);
    try testing.expectEqual(Session.mtu_default - Session.overhead, session.mss);
    try testing.expectEqual(Session.wnd_snd_default, session.snd_wnd);
    try testing.expectEqual(Session.wnd_rcv_default, session.rcv_wnd);
    try testing.expectEqual(Session.rto_min, session.rx_minrto);
    try testing.expectEqual(Session.Status.connected, session.status);
    try testing.expectEqual(@as(u32, 0), session.waitSnd());
    try testing.expectEqual(@as(?usize, null), session.peekSize());
}

test "init with options" {
    var session: Session = try .init(testing.allocator, 7, .{
        .mtu = 512,
        .snd_wnd = 64,
        .rcv_wnd = 256,
        .mode = .turbo,
        .stream = true,
    });
    defer session.deinit();

    try testing.expectEqual(@as(u32, 512), session.mtu);
    try testing.expectEqual(@as(u32, 512 - 24), session.mss);
    try testing.expectEqual(@as(u32, 64), session.snd_wnd);
    try testing.expectEqual(@as(u32, 256), session.rcv_wnd);
    try testing.expectEqual(Session.Nodelay.on, session.nodelay);
    try testing.expectEqual(@as(u32, 10), session.interval);
    try testing.expectEqual(@as(u32, 2), session.fastresend);
    try testing.expect(session.nocwnd);
    try testing.expect(session.stream);
    try testing.expectEqual(Session.rto_nodelay, session.rx_minrto);
}

test "mtu validation" {
    try testing.expectError(error.InvalidMtu, Session.init(testing.allocator, 1, .{ .mtu = 49 }));
    try testing.expectError(
        error.InvalidMtu,
        Session.init(testing.allocator, 1, .{ .mtu = Session.mtu_max + 1 }),
    );

    var session: Session = try .init(testing.allocator, 1, .{});
    defer session.deinit();
    try session.setMtu(Session.mtu_min);
    try testing.expectEqual(Session.mtu_min - Session.overhead, session.mss);
    try session.setMtu(Session.mtu_max);
    try testing.expectError(error.InvalidMtu, session.setMtu(10));
    try testing.expectEqual(Session.mtu_max, session.mtu);
}

test "window configuration" {
    var session: Session = try .init(testing.allocator, 1, .{});
    defer session.deinit();

    try session.setWindow(16, 32);
    try testing.expectEqual(@as(u32, 16), session.snd_wnd);
    try testing.expectEqual(Session.wnd_rcv_default, session.rcv_wnd); // receive window has a floor

    try session.setWindow(0, 0); // zero keeps the current values
    try testing.expectEqual(@as(u32, 16), session.snd_wnd);

    try session.setWindow(1 << 20, 1 << 20);
    try testing.expectEqual(Session.wnd_max, session.snd_wnd);
    try testing.expectEqual(Session.wnd_max, session.rcv_wnd);
}

test "mode presets and interval clamping" {
    var session: Session = try .init(testing.allocator, 1, .{});
    defer session.deinit();

    session.setMode(.normal);
    try testing.expectEqual(Session.Nodelay.off, session.nodelay);
    try testing.expectEqual(@as(u32, 40), session.interval);
    try testing.expectEqual(Session.rto_min, session.rx_minrto);
    try testing.expect(!session.nocwnd);

    session.setMode(.{ .interval = 1 });
    try testing.expectEqual(@as(u32, 10), session.interval);
    session.setMode(.{ .interval = 100_000 });
    try testing.expectEqual(@as(u32, 5000), session.interval);

    session.setMode(.{ .nodelay = .aggressive });
    try testing.expectEqual(Session.rto_nodelay, session.rx_minrto);
}

test "Output.init is type safe" {
    const Counter = struct {
        packets: usize = 0,
        bytes: usize = 0,
        fn send(self: *@This(), packet: []const u8) !void {
            self.packets += 1;
            self.bytes += packet.len;
        }
    };
    var counter: Counter = .{};
    var session: Session = try .init(
        testing.allocator,
        1,
        .{ .output = .init(&counter, Counter.send) },
    );
    defer session.deinit();

    _ = try session.send("hello");
    try session.update(0); // cwnd starts at 0, so the first flush only opens it
    try session.update(session.interval);
    try testing.expectEqual(@as(usize, 1), counter.packets);
    try testing.expectEqual(@as(usize, Session.overhead + 5), counter.bytes);
}

//=====================================================================
// send / recv
//=====================================================================

test "send rejects empty and oversized messages" {
    var session: Session = try .init(testing.allocator, 1, .{});
    defer session.deinit();

    try testing.expectError(error.EmptyData, session.send(""));

    const too_big = try testing.allocator.alloc(u8, session.maxMessageSize() + 1);
    defer testing.allocator.free(too_big);
    @memset(too_big, 'x');
    try testing.expectError(error.MessageTooLarge, session.send(too_big));
    try testing.expectEqual(@as(u32, 0), session.waitSnd());

    try testing.expectEqual(
        session.maxMessageSize(),
        try session.send(too_big[0..session.maxMessageSize()]),
    );
    try testing.expectEqual(Session.max_fragments, session.waitSnd());
}

test "fragment numbering counts down to zero" {
    var session: Session = try .init(testing.allocator, 1, .{ .mtu = 100 });
    defer session.deinit();

    var msg: [76 * 3 + 1]u8 = undefined;
    @memset(&msg, 'a');
    _ = try session.send(&msg);
    try testing.expectEqual(@as(usize, 4), session.snd_queue.len);
    for (0..4) |i| {
        try testing.expectEqual(@as(u8, @intCast(3 - i)), session.snd_queue.at(i).frg);
    }
    try testing.expectEqual(@as(usize, 1), session.snd_queue.at(3).data.items.len);
}

test "recv reports NoData and BufferTooSmall" {
    var session: Session = try .init(testing.allocator, conv, .{});
    defer session.deinit();

    var small: [2]u8 = undefined;
    try testing.expectError(error.NoData, session.recv(&small));

    var pkt: [64]u8 = undefined;
    try session.input(encodePacket(&pkt, pushHeader(0, 0), "hello"));
    try testing.expectEqual(@as(?usize, 5), session.peekSize());
    try testing.expectError(error.BufferTooSmall, session.recv(&small));

    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("hello", buf[0..try session.recv(&buf)]);
    try testing.expectError(error.NoData, session.recv(&buf));
}

test "fragments are reassembled only when complete" {
    var session: Session = try .init(testing.allocator, conv, .{});
    defer session.deinit();

    var pkt: [64]u8 = undefined;
    var buf: [64]u8 = undefined;
    try session.input(encodePacket(&pkt, pushHeader(0, 2), "AAA"));
    try session.input(encodePacket(&pkt, pushHeader(1, 1), "BBB"));
    try testing.expectEqual(@as(?usize, null), session.peekSize());
    try testing.expectError(error.NoData, session.recv(&buf));

    try session.input(encodePacket(&pkt, pushHeader(2, 0), "CCC"));
    try testing.expectEqual(@as(?usize, 9), session.peekSize());
    try testing.expectEqualStrings("AAABBBCCC", buf[0..try session.recv(&buf)]);
}

test "out of order and duplicate segments" {
    var session: Session = try .init(testing.allocator, conv, .{});
    defer session.deinit();

    var pkt: [64]u8 = undefined;
    var buf: [64]u8 = undefined;

    try session.input(encodePacket(&pkt, pushHeader(2, 0), "third"));
    try session.input(encodePacket(&pkt, pushHeader(1, 0), "second"));
    try session.input(encodePacket(&pkt, pushHeader(2, 0), "third-dup"));
    try testing.expectEqual(@as(u32, 2), session.nrcv_buf);
    try testing.expectError(error.NoData, session.recv(&buf));

    try session.input(encodePacket(&pkt, pushHeader(0, 0), "first"));
    try session.input(encodePacket(&pkt, pushHeader(0, 0), "first-dup")); // already delivered
    try testing.expectEqual(@as(u32, 0), session.nrcv_buf);
    try testing.expectEqual(@as(u32, 3), session.rcv_nxt);

    try testing.expectEqualStrings("first", buf[0..try session.recv(&buf)]);
    try testing.expectEqualStrings("second", buf[0..try session.recv(&buf)]);
    try testing.expectEqualStrings("third", buf[0..try session.recv(&buf)]);
    try testing.expectError(error.NoData, session.recv(&buf));

    // Every PUSH inside the window is acknowledged, including duplicates.
    try testing.expectEqual(@as(usize, 5), session.acklist.items.len);
}

test "segments outside the receive window are ignored" {
    var session: Session = try .init(testing.allocator, conv, .{});
    defer session.deinit();

    var pkt: [64]u8 = undefined;
    try session.input(encodePacket(&pkt, pushHeader(session.rcv_wnd, 0), "too far"));
    try testing.expectEqual(@as(u32, 0), session.nrcv_buf);
    try testing.expectEqual(@as(usize, 0), session.acklist.items.len);

    try session.input(encodePacket(&pkt, pushHeader(session.rcv_wnd - 1, 0), "edge"));
    try testing.expectEqual(@as(u32, 1), session.nrcv_buf);
}

test "growing the receive window keeps buffered segments" {
    var session: Session = try .init(testing.allocator, conv, .{});
    defer session.deinit();

    var pkt: [64]u8 = undefined;
    var buf: [64]u8 = undefined;
    const out_of_order = [_]u32{
        5,
        100,
        127,
    };
    for (out_of_order) |sn| try session.input(encodePacket(&pkt, pushHeader(sn, 0), "x"));

    try session.setWindow(0, 1024);
    try testing.expectEqual(@as(u32, 3), session.nrcv_buf);

    for (0..128) |sn| try session.input(encodePacket(&pkt, pushHeader(@intCast(sn), 0), "x"));
    try testing.expectEqual(@as(u32, 128), session.rcv_nxt);
    for (0..128) |_| _ = try session.recv(&buf);
    try testing.expectError(error.NoData, session.recv(&buf));
}

test "stream mode coalesces writes" {
    var sim: Sim = undefined;
    try sim.init(testing.allocator, .{ .options = .{ .{ .stream = true }, .{ .stream = true } } });
    defer sim.deinit();

    const a = &sim.peers[0];
    _ = try a.send("hello ");
    _ = try a.send("stream ");
    _ = try a.send("world");
    try testing.expectEqual(@as(usize, 1), a.snd_queue.len);

    // A write larger than the MSS spills into new segments with frg == 0.
    var big: [3000]u8 = undefined;
    @memset(&big, 'z');
    try testing.expectEqual(big.len, try a.send(&big));
    try testing.expectEqual(@as(usize, 3), a.snd_queue.len);
    for (0..3) |i| try testing.expectEqual(@as(u8, 0), a.snd_queue.at(i).frg);

    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(testing.allocator);
    var buf: [2048]u8 = undefined;
    while (received.items.len < 18 + big.len) {
        try received.appendSlice(testing.allocator, try sim.recvWithin(1, &buf, 2000));
    }
    try testing.expectEqualStrings("hello stream world", received.items[0..18]);
    for (received.items[18..]) |c| try testing.expectEqual(@as(u8, 'z'), c);
}

//=====================================================================
// input validation
//=====================================================================

test "input rejects malformed packets" {
    var session: Session = try .init(testing.allocator, conv, .{});
    defer session.deinit();

    var pkt: [64]u8 = undefined;
    try testing.expectError(error.Truncated, session.input(""));
    try testing.expectError(error.Truncated, session.input(pkt[0 .. Header.size - 1]));

    var h = pushHeader(0, 0);
    h.conv = conv + 1;
    try testing.expectError(error.ConvMismatch, session.input(encodePacket(&pkt, h, "x")));

    h = pushHeader(0, 0);
    h.cmd = @fromBackingInt(@intCast(99));
    try testing.expectError(error.InvalidCommand, session.input(encodePacket(&pkt, h, "x")));

    const truncated = encodePacket(&pkt, pushHeader(0, 0), "payload");
    try testing.expectError(error.Truncated, session.input(truncated[0 .. truncated.len - 1]));

    try testing.expectEqual(@as(u32, 0), session.nrcv_buf);
    try testing.expectEqual(@as(?usize, null), session.peekSize());
}

test "input processes multiple segments and ignores a short tail" {
    var session: Session = try .init(testing.allocator, conv, .{});
    defer session.deinit();

    var pkt: [256]u8 = undefined;
    var len = encodePacket(&pkt, pushHeader(0, 0), "one").len;
    len += encodePacket(pkt[len..], pushHeader(1, 0), "two").len;
    len += 10; // trailing garbage shorter than a header
    try session.input(pkt[0..len]);

    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("one", buf[0..try session.recv(&buf)]);
    try testing.expectEqualStrings("two", buf[0..try session.recv(&buf)]);
}

test "peekConv" {
    var pkt: [64]u8 = undefined;
    try testing.expectEqual(
        @as(?u32, conv),
        wire.peekConv(encodePacket(&pkt, pushHeader(0, 0), "")),
    );
    try testing.expectEqual(@as(?u32, null), wire.peekConv("short"));
}

//=====================================================================
// Reliability
//=====================================================================

test "basic round trip" {
    var sim: Sim = undefined;
    try sim.init(testing.allocator, .{ .options = .{ .{ .mode = .turbo }, .{ .mode = .turbo } } });
    defer sim.deinit();

    _ = try sim.peers[0].send("Hello, KCP!");
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Hello, KCP!", try sim.recvWithin(1, &buf, 100));

    // Once ACKed, nothing is left in flight.
    try sim.advance(50);
    try testing.expectEqual(@as(u32, 0), sim.peers[0].waitSnd());
    try testing.expectEqual(sim.peers[0].snd_nxt, sim.peers[0].snd_una);
}

test "large message over a small mtu" {
    var sim: Sim = undefined;
    try sim.init(
        testing.allocator,
        .{ .options = .{ .{ .mtu = 200, .mode = .fast }, .{ .mtu = 200, .mode = .fast } } },
    );
    defer sim.deinit();

    var msg: [176 * Session.max_fragments]u8 = undefined;
    for (&msg, 0..) |*b, i| b.* = @truncate(i *% 31);
    try testing.expectEqual(msg.len, sim.peers[0].maxMessageSize());
    _ = try sim.peers[0].send(&msg);

    var buf: [msg.len]u8 = undefined;
    try testing.expectEqualSlices(u8, &msg, try sim.recvWithin(1, &buf, 10_000));
}

test "timeout retransmission recovers a lost packet" {
    var sim: Sim = undefined;
    try sim.init(testing.allocator, .{});
    defer sim.deinit();

    sim.drop_next[0] = 1;
    _ = try sim.peers[0].send("test");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("test", try sim.recvWithin(1, &buf, 2_000));
    try testing.expectEqual(@as(u32, 1), sim.peers[0].xmit);
}

test "fast retransmission beats the timeout" {
    var sim: Sim = undefined;
    try sim.init(testing.allocator, .{ .options = .{ .{ .mode = .turbo }, .{ .mode = .turbo } } });
    defer sim.deinit();
    sim.setLink(0, 5, 5);

    sim.drop_next[0] = 1;
    _ = try sim.peers[0].send("msg0");
    try sim.advance(10);
    for (1..4) |i| {
        var name: [4]u8 = undefined;
        _ = try sim.peers[0].send(try std.fmt.bufPrint(&name, "msg{d}", .{i}));
        try sim.advance(10);
    }

    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("msg0", try sim.recvWithin(1, &buf, 100));
    // Recovered via duplicate ACKs, not by RTO expiry.
    try testing.expectEqual(@as(u32, 0), sim.peers[0].xmit);
}

test "dead link detection" {
    var sim: Sim = undefined;
    try sim.init(testing.allocator, .{ .options = .{ .{ .mode = .turbo }, .{} } });
    defer sim.deinit();

    sim.peers[0].dead_link = 5;
    sim.blackhole[0] = true;
    _ = try sim.peers[0].send("into the void");

    var elapsed: u32 = 0;
    while (!sim.peers[0].isDead()) : (elapsed += 1) {
        if (elapsed > 60_000) return error.TestUnexpectedResult;
        try sim.advance(1);
    }
    try testing.expectEqual(@as(u32, 5), sim.peers[0].snd_buf.at(0).xmit);
}

test "rto backs off per nodelay mode" {
    inline for (comptime std.enums.values(Session.Nodelay)) |nodelay| {
        var sim: Sim = undefined;
        try sim.init(
            testing.allocator,
            .{ .options = .{ .{ .mode = .{ .nodelay = nodelay, .interval = 10 } }, .{} } },
        );
        defer sim.deinit();
        sim.blackhole[0] = true;

        _ = try sim.peers[0].send("x");
        while (sim.peers[0].snd_buf.len == 0) try sim.advance(1);
        const first = sim.peers[0].snd_buf.at(0).rto;
        while (sim.peers[0].xmit == 0) try sim.advance(1);
        const second = sim.peers[0].snd_buf.at(0).rto;
        const expected = switch (nodelay) {
            .off => first * 2,
            .on => first + first / 2,
            .aggressive => first + sim.peers[0].rx_rto / 2,
        };
        try testing.expectEqual(expected, second);
    }
}

//=====================================================================
// Flow & congestion control
//=====================================================================

test "send window limits segments in flight" {
    var sim: Sim = undefined;
    try sim.init(testing.allocator, .{ .options = .{ .{ .snd_wnd = 4, .mode = .turbo }, .{} } });
    defer sim.deinit();
    sim.blackhole[0] = true;

    for (0..10) |_| _ = try sim.peers[0].send("x");
    try sim.advance(5);
    try testing.expectEqual(@as(usize, 4), sim.peers[0].snd_buf.len);
    try testing.expectEqual(@as(usize, 6), sim.peers[0].snd_queue.len);
    try testing.expectEqual(@as(u32, 10), sim.peers[0].waitSnd());
}

test "congestion window: slow start and loss reaction" {
    var sim: Sim = undefined;
    try sim.init(
        testing.allocator,
        .{ .options = .{ .{ .snd_wnd = 128, .mode = .{ .interval = 10 } }, .{} } },
    );
    defer sim.deinit();
    sim.setLink(0, 10, 10);

    const a = &sim.peers[0];
    try sim.advance(1);
    try testing.expectEqual(@as(u32, 1), a.cwnd);

    var buf: [8]u8 = undefined;
    for (0..20) |_| _ = try a.send("data");
    for (0..20) |_| _ = try sim.recvWithin(1, &buf, 1000);
    try sim.advance(50);
    try testing.expect(a.cwnd > 2); // grew through slow start / congestion avoidance

    const cwnd_before = a.cwnd;
    sim.blackhole[0] = true;
    _ = try a.send("lost");
    while (a.xmit == 0) try sim.advance(1);
    try testing.expectEqual(@as(u32, 1), a.cwnd);
    try testing.expectEqual(@max(cwnd_before / 2, Session.thresh_min), a.ssthresh);
}

test "zero window probing and recovery" {
    var sim: Sim = undefined;
    try sim.init(testing.allocator, .{ .options = .{ .{ .mode = .turbo }, .{ .mode = .turbo } } });
    defer sim.deinit();

    const a = &sim.peers[0];
    const b = &sim.peers[1];

    // Fill B's receive queue without reading it.
    var sent: usize = 0;
    while (b.rcv_queue.len < b.rcv_wnd) {
        if (a.waitSnd() < 32) {
            _ = try a.send("fill");
            sent += 1;
        }
        try sim.advance(1);
        if (sim.now > 10_000) return error.TestUnexpectedResult;
    }
    try sim.advance(50);
    try testing.expectEqual(@as(u32, 0), a.rmt_wnd);

    // A starts probing the closed window.
    _ = try a.send("after");
    sent += 1;
    try sim.advance(Session.probe_init + 100);
    try testing.expect(a.probe_wait > 0);

    // Draining B re-opens the window (WINS) and the transfer resumes.
    var buf: [16]u8 = undefined;
    var received: usize = 0;
    while (received < sent) : (received += 1) {
        const msg = try sim.recvWithin(1, &buf, 20_000);
        if (received == sent - 1) try testing.expectEqualStrings("after", msg);
    }
    try testing.expect(a.rmt_wnd > 0);
}

test "window probe sends WASK and peer answers WINS" {
    var rec: Recorder = .{ .gpa = testing.allocator };
    defer rec.deinit();

    var session: Session = try .init(
        testing.allocator,
        conv,
        .{ .output = .init(&rec, Recorder.send) },
    );
    defer session.deinit();

    try session.update(0);
    session.rmt_wnd = 0;
    var t: u32 = 0;
    while (rec.countCommand(.wask) == 0 and t < 3 * Session.probe_init) : (t += 10) {
        try session.update(t);
    }
    try testing.expectEqual(@as(usize, 1), rec.countCommand(.wask));

    var pkt: [64]u8 = undefined;
    var h = pushHeader(0, 0);
    h.cmd = .wask;
    try session.input(encodePacket(&pkt, h, ""));
    try session.flush();
    try testing.expectEqual(@as(usize, 1), rec.countCommand(.wins));
}

//=====================================================================
// RTT, timing & wraparound
//=====================================================================

test "rtt estimation converges to link latency" {
    var sim: Sim = undefined;
    try sim.init(testing.allocator, .{ .options = .{ .{ .mode = .turbo }, .{ .mode = .turbo } } });
    defer sim.deinit();
    sim.setLink(0, 25, 25);

    var buf: [8]u8 = undefined;
    for (0..30) |_| {
        _ = try sim.peers[0].send("ping");
        _ = try sim.recvWithin(1, &buf, 1000);
    }
    try sim.advance(100);
    // One-way delay 25ms each way plus up to one interval of ACK delay.
    try testing.expect(sim.peers[0].rx_srtt >= 50 and sim.peers[0].rx_srtt <= 65);
    try testing.expect(sim.peers[0].rx_rto >= Session.rto_nodelay and sim.peers[0].rx_rto < 200);
}

test "check schedules the next update" {
    var session: Session = try .init(testing.allocator, conv, .{ .mode = .{ .interval = 50 } });
    defer session.deinit();

    try testing.expectEqual(@as(u32, 1000), session.check(1000)); // before the first update
    try session.update(1000);
    try testing.expectEqual(@as(u32, 1050), session.check(1000));
    try testing.expectEqual(@as(u32, 1050), session.check(1020));
    try testing.expectEqual(@as(u32, 1060), session.check(1060)); // overdue

    // A pending retransmission pulls the deadline in.
    _ = try session.send("x");
    try session.flush();
    const resend = session.snd_buf.at(0).resendts;
    try testing.expectEqual(resend, session.check(resend));
}

test "large clock jumps resynchronise the flush timer" {
    var session: Session = try .init(testing.allocator, conv, .{});
    defer session.deinit();

    try session.update(0);
    try session.update(1_000_000);
    try testing.expectEqual(@as(u32, 1_000_000 + session.interval), session.ts_flush);
}

test "clock wraparound" {
    var sim: Sim = undefined;
    try sim.init(testing.allocator, .{
        .options = .{ .{ .mode = .turbo }, .{ .mode = .turbo } },
        .start = std.math.maxInt(u32) - 500,
    });
    defer sim.deinit();
    sim.setLink(5, 5, 20);

    var buf: [32]u8 = undefined;
    for (0..100) |i| {
        var msg: [16]u8 = undefined;
        const m = try std.fmt.bufPrint(&msg, "tick {d}", .{i});
        _ = try sim.peers[0].send(m);
        try testing.expectEqualStrings(m, try sim.recvWithin(1, &buf, 5_000));
    }
    try testing.expect(sim.now < 100_000); // wrapped past zero
}

test "sequence number wraparound" {
    var sim: Sim = undefined;
    try sim.init(
        testing.allocator,
        .{ .options = .{ .{ .mode = .turbo }, .{ .mode = .turbo } }, .seed = 3 },
    );
    defer sim.deinit();
    sim.setLink(10, 5, 30);

    const start = std.math.maxInt(u32) - 50;
    sim.peers[0].snd_una = start;
    sim.peers[0].snd_nxt = start;
    sim.peers[1].rcv_nxt = start;

    var buf: [32]u8 = undefined;
    for (0..200) |i| {
        var msg: [16]u8 = undefined;
        const m = try std.fmt.bufPrint(&msg, "seq {d}", .{i});
        _ = try sim.peers[0].send(m);
        try testing.expectEqualStrings(m, try sim.recvWithin(1, &buf, 5_000));
    }
    try testing.expect(sim.peers[1].rcv_nxt < start);
}

//=====================================================================
// Stress
//=====================================================================

/// Pushes `count` messages each way over a lossy, reordering link and checks
/// every byte arrives exactly once and in order.
fn stress(seed: u64, mode: Session.Mode, loss: u8, count: usize) !void {
    var sim: Sim = undefined;
    try sim.init(testing.allocator, .{
        .options = .{ .{ .mode = mode, .snd_wnd = 128 }, .{ .mode = mode, .snd_wnd = 128 } },
        .seed = seed,
    });
    defer sim.deinit();
    sim.setLink(loss, 5, 60);

    var sent: [2]usize = @splat(0);
    var recvd: [2]usize = @splat(0);
    var msg: [5000]u8 = undefined;
    var buf: [5000]u8 = undefined;

    while (recvd[0] < count or recvd[1] < count) {
        if (sim.now > 600_000) return error.Timeout;
        for (0..2) |s| {
            const side: u1 = @intCast(s);
            while (sent[side] < count and sim.peers[side].waitSnd() < 256) {
                const m = messageFor(&msg, side, sent[side]);
                _ = try sim.peers[side].send(m);
                sent[side] += 1;
            }
            const other: u1 = 1 - side;
            while (sim.peers[other].recv(&buf)) |n| {
                try testing.expectEqualSlices(u8, messageFor(&msg, side, recvd[other]), buf[0..n]);
                recvd[other] += 1;
            } else |err| try testing.expectEqual(error.NoData, err);
        }
        try sim.advance(1);
    }
}

fn messageFor(buf: []u8, side: u1, index: usize) []u8 {
    var prng: std.Random.DefaultPrng = .init(@as(u64, side) << 32 | index);
    const len = prng.random().intRangeAtMost(usize, 1, buf.len);
    prng.random().bytes(buf[0..len]);
    return buf[0..len];
}

test "stress: bidirectional, 10% loss, reordering, turbo" {
    try stress(1, .turbo, 10, 300);
}

test "stress: bidirectional, 5% loss, congestion control on" {
    try stress(2, .default, 5, 150);
}

test "stress: many small messages, no loss" {
    var sim: Sim = undefined;
    try sim.init(
        testing.allocator,
        .{
            .options = .{
                .{ .mode = .turbo, .snd_wnd = 256 },
                .{ .mode = .turbo, .rcv_wnd = 256 },
            },
        },
    );
    defer sim.deinit();

    const total = 5000;
    var next_send: u32 = 0;
    var next_recv: u32 = 0;
    var buf: [4]u8 = undefined;
    while (next_recv < total) {
        while (next_send < total and sim.peers[0].waitSnd() < 512) : (next_send += 1) {
            _ = try sim.peers[0].send(std.mem.asBytes(&next_send));
        }
        while (sim.peers[1].recv(&buf)) |n| : (next_recv += 1) {
            try testing.expectEqual(@as(usize, 4), n);
            try testing.expectEqual(next_recv, std.mem.readInt(u32, &buf, .little));
        } else |_| {}
        try sim.advance(1);
    }
}

//=====================================================================
// Allocation failure safety
//=====================================================================

fn transferWithAllocator(gpa: Allocator) !void {
    var sim: Sim = undefined;
    try sim.init(
        gpa,
        .{ .options = .{ .{ .mode = .turbo, .mtu = 100 }, .{ .mode = .turbo, .mtu = 100 } } },
    );
    defer sim.deinit();

    var msg: [300]u8 = undefined;
    @memset(&msg, 'm');
    _ = try sim.peers[0].send(&msg);
    _ = try sim.peers[1].send("reply");
    var buf: [300]u8 = undefined;
    try testing.expectEqualSlices(u8, &msg, try sim.recvWithin(1, &buf, 200));
    try testing.expectEqualStrings("reply", try sim.recvWithin(0, &buf, 200));
}

test "no leaks on any allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, transferWithAllocator, .{});
}

test "failed send leaves the queue untouched" {
    var session: Session = try .init(testing.allocator, conv, .{ .mtu = 100 });
    defer session.deinit();
    _ = try session.send("first");

    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 1 });
    session.gpa = failing.allocator();
    defer session.gpa = testing.allocator;

    var msg: [400]u8 = undefined;
    @memset(&msg, 'x');
    try testing.expectError(error.OutOfMemory, session.send(&msg));
    try testing.expectEqual(@as(usize, 1), session.snd_queue.len);
    try testing.expectEqualStrings("first", session.snd_queue.at(0).data.items);
}

//=====================================================================
// Fuzzing (`zig build test --fuzz`)
//=====================================================================

/// Feeds structurally plausible but arbitrary segments into a control block
/// and checks it never crashes and its bookkeeping stays consistent.
fn fuzzInput(_: void, smith: *testing.Smith) anyerror!void {
    const gpa = testing.allocator;
    var session: Session = try .init(
        gpa,
        conv,
        .{ .mtu = smith.valueRangeAtMost(u32, Session.mtu_min, 1500) },
    );
    defer session.deinit();
    if (smith.value(bool)) session.setMode(.turbo);
    session.stream = smith.value(bool);

    var packet: [2048]u8 = undefined;
    var payload: [512]u8 = undefined;
    var recv_buf: [1 << 16]u8 = undefined;
    var now: u32 = smith.value(u32);

    while (!smith.eos()) {
        switch (smith.valueRangeAtMost(u8, 0, 5)) {
            0 => {
                // Raw bytes.
                const len = smith.slice(&packet);
                session.input(packet[0..len]) catch {};
            },
            1, 2 => {
                // Near-valid segments around the current windows.
                const h: Header = .{
                    .conv = if (smith.boolWeighted(1, 15)) smith.value(u32) else conv,
                    .cmd = @fromBackingInt(@intCast(smith.valueRangeAtMost(u8, 80, 85))),
                    .frg = smith.valueRangeAtMost(u8, 0, 4),
                    .wnd = smith.value(u16),
                    .ts = now -% smith.valueRangeAtMost(u32, 0, 1000),
                    .sn = session.rcv_nxt +% smith.valueRangeAtMost(u32, 0, 200) -% 20,
                    .una = session.snd_una +% smith.valueRangeAtMost(u32, 0, 40),
                    .len = 0,
                };
                const len = smith.slice(&payload);
                session.input(encodePacket(&packet, h, payload[0..len])) catch {};
            },
            3 => {
                const len = smith.slice(&payload);
                if (len > 0) _ = session.send(payload[0..len]) catch {};
            },
            4 => {
                now +%= smith.valueRangeAtMost(u32, 0, 500);
                try session.update(now);
                const next = session.check(now);
                try testing.expect(
                    timeDiff(next, now) >= 0 and timeDiff(next, now) <= session.interval,
                );
            },
            5 => while (session.recv(&recv_buf)) |_| {} else |_| {},
            else => unreachable,
        }
        try checkInvariants(&session);
    }
}

fn checkInvariants(session: *const Session) !void {
    var unacked: u32 = 0;
    for (0..session.snd_buf.len) |i| {
        const seg = session.snd_buf.at(i);
        try testing.expectEqual(session.snd_buf.at(0).sn +% @as(u32, @intCast(i)), seg.sn);
        if (!seg.acked) unacked += 1;
    }
    try testing.expectEqual(unacked, session.nsnd_buf);
    if (session.snd_buf.len > 0) try testing.expect(!session.snd_buf.at(0).acked);

    var buffered: u32 = 0;
    for (session.rcv_buf) |slot| {
        const seg = slot orelse continue;
        buffered += 1;
        try testing.expect(timeDiff(seg.sn, session.rcv_nxt) >= 0);
        try testing.expect(timeDiff(seg.sn, session.rcv_nxt) < session.rcv_buf.len);
    }
    try testing.expectEqual(buffered, session.nrcv_buf);
}

test "fuzz input" {
    try testing.fuzz({}, fuzzInput, .{ .corpus = &.{
        "",
        "\x01\x02\x00\x10\x03\x04\x02\x00\x05\x01\x05\x02\x04\x00\x05",
        "\x04\x10\x00\x00\x00\x03\x10hello world!!!!!\x04\x20\x00\x00\x00\x05",
    } });
}

test "deterministic random input never breaks invariants" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    var input: [4096]u8 = undefined;
    for (0..200) |_| {
        const len = random.uintAtMost(usize, input.len);
        random.bytes(input[0..len]);
        var smith: testing.Smith = .{ .in = input[0..len] };
        try fuzzInput({}, &smith);
    }
}
