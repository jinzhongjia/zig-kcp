//! KCP chat room client over UDP.
//!
//!     zig build client -- [server_ip=127.0.0.1] [port=9999]
//!
//! Demonstrates `std.Io` concurrency: a `concurrent` task reads stdin and
//! hands lines to the network loop through an `Io.Queue`, while the main
//! task multiplexes UDP receive, KCP timers and user input.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const kcp = @import("kcp");
const Session = kcp.Session;

const conv = @import("udp_server.zig").conv;
const heartbeat_ms = 1_000;

const Line = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    fn slice(l: *const Line) []const u8 {
        return l.buf[0..l.len];
    }
};

/// KCP output: datagrams go to the server.
const Uplink = struct {
    io: Io,
    socket: net.Socket,
    server: net.IpAddress,

    fn send(u: *Uplink, packet: []const u8) !void {
        try u.socket.send(u.io, &u.server, packet);
    }
};

/// Runs concurrently with the network loop. Closes the queue on EOF.
fn readStdin(io: Io, lines: *Io.Queue(Line)) void {
    defer lines.close(io);
    var buf: [1024]u8 = undefined;
    var stdin = Io.File.stdin().reader(io, &buf);
    while (true) {
        const raw = stdin.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => continue, // skip absurdly long lines
            error.ReadFailed => return,
        } orelse return;
        const text = std.mem.trimEnd(u8, raw, "\r");
        var line: Line = .{ .len = @min(text.len, 1024) };
        @memcpy(line.buf[0..line.len], text[0..line.len]);
        lines.putOne(io, line) catch return; // closed or canceled
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const host = if (args.len > 1) args[1] else "127.0.0.1";
    const port = if (args.len > 2) try std.fmt.parseInt(u16, args[2], 10) else 9999;

    const server = try net.IpAddress.resolve(io, host, port);
    const local: net.IpAddress = switch (server) {
        .ip4 => .{ .ip4 = .unspecified(0) },
        .ip6 => .{ .ip6 = .unspecified(0) },
    };
    var uplink: Uplink = .{
        .io = io,
        .socket = try local.bind(io, .{ .mode = .dgram }),
        .server = server,
    };
    defer uplink.socket.close(io);

    var session: Session = try .init(init.gpa, conv, .{
        .mode = .fast,
        .snd_wnd = 128,
        .rcv_wnd = 128,
        .output = .init(&uplink, Uplink.send),
    });
    defer session.deinit();

    var line_storage: [8]Line = undefined;
    var lines: Io.Queue(Line) = .init(&line_storage);
    var stdin_task = try io.concurrent(readStdin, .{ io, &lines });
    defer stdin_task.cancel(io);

    std.debug.print(
        "connecting to {f} ... type a message, or /list, /rename <name>, /quit\n",
        .{server},
    );
    _ = try session.send("/ping");

    var buf: [65536]u8 = undefined;
    var last_heartbeat = kcp.now(io);
    var wait: u32 = 0;
    var quitting = false;
    while (true) {
        // 1. Network: wait for a datagram, at most until KCP needs servicing.
        const timeout: Io.Timeout = .{
            .duration = .{ .raw = .fromMilliseconds(wait), .clock = .awake },
        };
        if (uplink.socket.receiveTimeout(io, &buf, timeout)) |msg| {
            if (msg.from.eql(&server)) session.input(msg.data) catch |err| {
                std.debug.print("! dropped bad packet: {t}\n", .{err});
            };
        } else |err| switch (err) {
            error.Timeout => {},
            else => |e| return e,
        }

        // 2. Deliver complete messages.
        while (session.recv(&buf)) |n| {
            std.debug.print("{s}\n", .{buf[0..n]});
        } else |err| switch (err) {
            error.NoData => {},
            error.BufferTooSmall => unreachable, // buf holds any message
        }

        // 3. User input, without blocking.
        var pending: [8]Line = undefined;
        const got = lines.get(io, &pending, 0) catch |err| switch (err) {
            error.Closed => blk: {
                quitting = true; // stdin EOF
                break :blk 0;
            },
            error.Canceled => return err,
        };
        for (pending[0..got]) |*line| {
            if (line.len == 0) continue;
            _ = try session.send(line.slice());
            if (std.mem.eql(u8, line.slice(), "/quit")) quitting = true;
        }

        // 4. Timers.
        const now = kcp.now(io);
        if (Session.timeDiff(now, last_heartbeat) >= heartbeat_ms) {
            _ = try session.send("/ping");
            last_heartbeat = now;
        }
        try session.update(now);
        if (session.isDead()) {
            std.debug.print("connection lost\n", .{});
            return;
        }
        if (quitting) {
            try session.flush();
            std.debug.print("bye\n", .{});
            return;
        }
        // Wake up at least every 50ms to pick up typed lines.
        wait = @min(50, @as(u32, @intCast(@max(0, Session.timeDiff(session.check(now), now)))));
    }
}
