//! KCP chat room server over UDP.
//!
//!     zig build server -- [port=9999]
//!
//! A single-threaded event loop on `std.Io`: it blocks in `receiveTimeout`
//! until either a datagram arrives or the earliest KCP `check()` deadline of
//! any client expires — no busy polling.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const kcp = @import("kcp");
const Session = kcp.Session;

pub const conv: u32 = 0x4b435021; // "KCP!"
const idle_timeout_ms = 5_000;
const max_name_len = 20;

const Client = struct {
    server: *Server,
    addr: net.IpAddress,
    session: Session,
    name_buf: [max_name_len]u8 = undefined,
    name_len: usize = 0,
    last_seen: u32,
    /// Set by `/quit`; the client is dropped on the next tick (not while its
    /// messages are still being processed).
    quit: bool = false,

    fn name(c: *const Client) []const u8 {
        return c.name_buf[0..c.name_len];
    }

    fn setName(c: *Client, new: []const u8) void {
        @memcpy(c.name_buf[0..new.len], new);
        c.name_len = new.len;
    }

    /// KCP output: one datagram to this client.
    fn output(c: *Client, packet: []const u8) !void {
        try c.server.socket.send(c.server.io, &c.addr, packet);
    }

    fn say(c: *Client, comptime fmt: []const u8, args: anytype) !void {
        var buf: [1024]u8 = undefined;
        _ = try c.session.send(try std.fmt.bufPrint(&buf, fmt, args));
    }
};

const Server = struct {
    io: Io,
    gpa: Allocator,
    socket: net.Socket,
    clients: std.ArrayList(*Client) = .empty,
    next_id: u32 = 1,

    fn deinit(s: *Server) void {
        for (s.clients.items) |c| s.destroy(c);
        s.clients.deinit(s.gpa);
    }

    fn destroy(s: *Server, c: *Client) void {
        c.session.deinit();
        s.gpa.destroy(c);
    }

    fn find(s: *Server, addr: *const net.IpAddress) ?*Client {
        for (s.clients.items) |c| if (c.addr.eql(addr)) return c;
        return null;
    }

    fn accept(s: *Server, addr: net.IpAddress, now: u32) !*Client {
        const c = try s.gpa.create(Client);
        errdefer s.gpa.destroy(c);
        c.* = .{
            .server = s,
            .addr = addr,
            .last_seen = now,
            .session = try .init(s.gpa, conv, .{
                .mode = .fast,
                .snd_wnd = 128,
                .rcv_wnd = 128,
            }),
        };
        errdefer c.session.deinit();
        c.session.output = .init(c, Client.output);
        c.name_len = (std.fmt.bufPrint(&c.name_buf, "user{d}", .{s.next_id}) catch unreachable).len;
        s.next_id += 1;
        try s.clients.append(s.gpa, c);

        std.debug.print("+ {s} connected from {f}\n", .{ c.name(), addr });
        try c.say("── welcome! you are {s}. commands: /list /rename <name> /quit ──", .{c.name()});
        try s.broadcast(c, "── {s} joined ──", .{c.name()});
        return c;
    }

    fn drop(s: *Server, index: usize, reason: []const u8) !void {
        const c = s.clients.swapRemove(index);
        defer s.destroy(c);
        std.debug.print("- {s} left ({s})\n", .{ c.name(), reason });
        try s.broadcast(null, "── {s} left ({s}) ──", .{ c.name(), reason });
    }

    fn broadcast(s: *Server, except: ?*Client, comptime fmt: []const u8, args: anytype) !void {
        for (s.clients.items) |c| {
            if (c != except) try c.say(fmt, args);
        }
    }

    fn handlePacket(s: *Server, from: net.IpAddress, packet: []const u8, now: u32) !void {
        if (kcp.peekConv(packet) != conv) return; // not ours
        const c = s.find(&from) orelse try s.accept(from, now);
        c.last_seen = now;
        c.session.input(packet) catch |err| {
            std.debug.print("! bad packet from {s}: {t}\n", .{ c.name(), err });
            return;
        };

        var buf: [4096]u8 = undefined;
        while (c.session.recv(&buf)) |n| {
            try s.handleMessage(c, buf[0..n]);
        } else |err| switch (err) {
            error.NoData => {},
            error.BufferTooSmall => std.debug.print("! oversized message from {s}\n", .{c.name()}),
        }
    }

    fn handleMessage(s: *Server, c: *Client, msg: []const u8) !void {
        const text = std.mem.trim(u8, msg, " \t\r\n");
        if (text.len == 0 or std.mem.eql(u8, text, "/ping")) return; // heartbeat

        if (text[0] != '/') {
            std.debug.print("[{s}] {s}\n", .{ c.name(), text });
            return s.broadcast(c, "[{s}] {s}", .{ c.name(), text });
        }

        var words = std.mem.tokenizeScalar(u8, text, ' ');
        const Command = enum {
            @"/list",
            @"/rename",
            @"/quit",
        };
        const cmd = std.meta.stringToEnum(Command, words.next().?) orelse
            return c.say("── unknown command: {s} ──", .{text});

        switch (cmd) {
            .@"/list" => {
                var buf: [1024]u8 = undefined;
                var w: Io.Writer = .fixed(&buf);
                w.writeAll("── online ──") catch {};
                for (s.clients.items) |other| {
                    w.print(
                        "\n  {s}{s}",
                        .{ other.name(), if (other == c) " (you)" else "" },
                    ) catch break;
                }
                _ = try c.session.send(w.buffered());
            },
            .@"/rename" => {
                const new = words.rest();
                if (new.len == 0 or new.len > max_name_len) {
                    return c.say("── name must be 1-{d} bytes ──", .{max_name_len});
                }
                for (s.clients.items) |other| {
                    if (std.mem.eql(u8, other.name(), new)) {
                        return c.say("── {s} is taken ──", .{new});
                    }
                }
                var old: [max_name_len]u8 = undefined;
                const old_name = old[0..c.name_len];
                @memcpy(old_name, c.name());
                c.setName(new);
                std.debug.print("* {s} is now {s}\n", .{ old_name, new });
                try s.broadcast(null, "── {s} is now known as {s} ──", .{ old_name, new });
            },
            .@"/quit" => c.quit = true,
        }
    }

    /// Runs KCP timers, drops idle/dead clients and returns how long the
    /// event loop may sleep.
    fn tick(s: *Server, now: u32) !u32 {
        var wait: u32 = 1000;
        var i: usize = s.clients.items.len;
        while (i > 0) {
            i -= 1;
            const c = s.clients.items[i];
            if (c.quit) {
                try s.drop(i, "quit");
                continue;
            }
            if (Session.timeDiff(now, c.last_seen) > idle_timeout_ms) {
                try s.drop(i, "timeout");
                continue;
            }
            if (c.session.isDead()) {
                try s.drop(i, "link dead");
                continue;
            }
            c.session.update(now) catch |err| std.debug.print(
                "! send to {s} failed: {t}\n",
                .{ c.name(), err },
            );
            wait = @min(
                wait,
                @as(u32, @intCast(@max(0, Session.timeDiff(c.session.check(now), now)))),
            );
        }
        return wait;
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const port = if (args.len > 1) try std.fmt.parseInt(u16, args[1], 10) else 9999;

    const addr: net.IpAddress = .{ .ip4 = .unspecified(port) };
    var server: Server = .{
        .io = io,
        .gpa = init.gpa,
        .socket = try addr.bind(io, .{ .mode = .dgram }),
    };
    defer server.socket.close(io);
    defer server.deinit();

    std.debug.print("KCP chat server listening on udp {f}\n", .{addr});

    var buf: [65536]u8 = undefined;
    var wait: u32 = 0;
    while (true) {
        const timeout: Io.Timeout = .{
            .duration = .{ .raw = .fromMilliseconds(wait), .clock = .awake },
        };
        if (server.socket.receiveTimeout(io, &buf, timeout)) |msg| {
            try server.handlePacket(msg.from, msg.data, kcp.now(io));
        } else |err| switch (err) {
            error.Timeout => {},
            else => |e| return e,
        }
        wait = try server.tick(kcp.now(io));
    }
}
