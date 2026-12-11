//! A KCP control block: one reliable, ordered ARQ conversation.
//!
//! KCP is transport agnostic ("sans-IO"). The application:
//!
//! 1. hands outgoing datagrams to the user supplied `Output`,
//! 2. feeds incoming datagrams to `input`,
//! 3. calls `update` periodically (use `check` to know when), and
//! 4. exchanges application messages with `send` / `recv`.
//!
//! Protocol semantics follow `ikcp.c` by skywind3000. Internally the send and
//! receive windows are ring buffers indexed by sequence number, which makes
//! ACK processing and out-of-order insertion O(1) instead of O(n).

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const Header = @import("wire.zig").Header;

const Session = @This();

//---------------------------------------------------------------------
// Protocol constants
//---------------------------------------------------------------------

/// Size of the per-segment header in bytes.
pub const overhead: u32 = Header.size;
/// Minimum retransmission timeout when `nodelay` is enabled.
pub const rto_nodelay: u32 = 30;
/// Minimum retransmission timeout in normal mode.
pub const rto_min: u32 = 100;
pub const rto_default: u32 = 200;
pub const rto_max: u32 = 60_000;
pub const wnd_snd_default: u32 = 32;
/// Must be >= the maximum number of fragments of a message.
pub const wnd_rcv_default: u32 = 128;
pub const wnd_max: u32 = std.math.maxInt(u16);
pub const mtu_default: u32 = 1400;
pub const mtu_min: u32 = 50;
pub const mtu_max: u32 = std.math.maxInt(u16);
pub const interval_default: u32 = 100;
pub const dead_link_default: u32 = 20;
pub const thresh_init: u32 = 2;
pub const thresh_min: u32 = 2;
/// 7 seconds to probe the remote window size.
pub const probe_init: u32 = 7_000;
/// Up to 120 seconds between window probes.
pub const probe_limit: u32 = 120_000;
pub const fastack_limit_default: u32 = 5;
/// A message may be split into at most this many fragments.
pub const max_fragments: u32 = wnd_rcv_default - 1;

const time_diff_limit: i32 = 10_000;
const pool_reserve: u32 = 16;

//---------------------------------------------------------------------
// Public types
//---------------------------------------------------------------------

/// Destination for outgoing datagrams.
pub const Output = struct {
    context: ?*anyopaque,
    sendFn: *const fn (context: ?*anyopaque, packet: []const u8) anyerror!void,

    /// Drops every packet. Useful as a placeholder before the real transport
    /// is wired up.
    pub const discard: Output = .{ .context = null, .sendFn = discardFn };

    fn discardFn(_: ?*anyopaque, _: []const u8) anyerror!void {}

    /// Type-safe constructor: `sendFn` receives `context` with its original
    /// pointer type, so callers never need `@ptrCast`/`@alignCast`.
    ///
    /// ```zig
    /// const Udp = struct {
    ///     fn send(self: *Udp, packet: []const u8) !void { ... }
    /// };
    /// session.output = .init(&udp, Udp.send);
    /// ```
    pub fn init(context: anytype, comptime sendFn: anytype) Output {
        const Ptr = @TypeOf(context);
        if (@typeInfo(Ptr) != .pointer) {
            @compileError("Output context must be a pointer, found " ++ @typeName(Ptr));
        }
        const adapter = struct {
            fn call(ctx: ?*anyopaque, packet: []const u8) anyerror!void {
                return sendFn(@as(Ptr, @ptrCast(@alignCast(ctx.?))), packet);
            }
        };
        return .{ .context = @ptrCast(@constCast(context)), .sendFn = adapter.call };
    }

    pub fn send(o: Output, packet: []const u8) anyerror!void {
        return o.sendFn(o.context, packet);
    }
};

pub const Nodelay = enum(u2) {
    /// Classic TCP-like RTO back-off (RTO doubles on loss).
    off,
    /// Low latency: minimum RTO of 30ms, RTO grows by 1.5x on loss.
    on,
    /// Lowest latency: RTO grows by half of the smoothed RTO on loss.
    aggressive,
};

/// Latency/throughput tuning, equivalent to `ikcp_nodelay`.
pub const Mode = struct {
    nodelay: Nodelay = .off,
    /// Internal flush interval in milliseconds, clamped to [10, 5000].
    interval: u32 = interval_default,
    /// Fast retransmit after this many duplicate ACKs (0 disables).
    fast_resend: u32 = 0,
    /// Disable to ignore the congestion window (only the send/remote windows
    /// limit the in-flight segments).
    congestion_control: bool = true,

    /// Library default, same as `ikcp_create`.
    pub const default: Mode = .{};
    /// `ikcp_nodelay(session, 0, 40, 0, 0)`
    pub const normal: Mode = .{ .interval = 40 };
    /// `ikcp_nodelay(session, 1, 20, 2, 1)`
    pub const fast: Mode = .{
        .nodelay = .on,
        .interval = 20,
        .fast_resend = 2,
        .congestion_control = false,
    };
    /// `ikcp_nodelay(session, 1, 10, 2, 1)`
    pub const turbo: Mode = .{
        .nodelay = .on,
        .interval = 10,
        .fast_resend = 2,
        .congestion_control = false,
    };
};

pub const Options = struct {
    output: Output = .discard,
    mode: Mode = .default,
    mtu: u32 = mtu_default,
    snd_wnd: u32 = wnd_snd_default,
    rcv_wnd: u32 = wnd_rcv_default,
    /// Stream mode: message boundaries are not preserved, small writes are
    /// coalesced into full segments.
    stream: bool = false,
};

pub const Status = enum { connected, dead };

pub const InitError = error{InvalidMtu} || Allocator.Error;
pub const SendError = error{
    EmptyData,
    /// The message needs more than `max_fragments` segments.
    MessageTooLarge,
} || Allocator.Error;
pub const RecvError = error{
    /// No complete message is available yet.
    NoData,
    /// The next message does not fit; see `peekSize`.
    BufferTooSmall,
};
pub const InputError = error{
    /// The packet (or a segment inside it) is shorter than its header claims.
    Truncated,
    /// The packet belongs to a different conversation.
    ConvMismatch,
    InvalidCommand,
} || Allocator.Error;
/// `flush`/`update` can fail with whatever the `Output` returns.
pub const FlushError = anyerror;

const Probe = packed struct(u8) {
    ask_send: bool = false,
    ask_tell: bool = false,
    _: u6 = 0,
};

const Segment = struct {
    sn: u32 = 0,
    frg: u8 = 0,
    /// Selectively acknowledged; waiting for the window front to pass it.
    acked: bool = false,
    ts: u32 = 0,
    resendts: u32 = 0,
    rto: u32 = 0,
    fastack: u32 = 0,
    xmit: u32 = 0,
    data: std.ArrayList(u8) = .empty,
};

const Ack = struct { sn: u32, ts: u32 };

//---------------------------------------------------------------------
// Fields
//---------------------------------------------------------------------

gpa: Allocator,
output: Output,
conv: u32,
mtu: u32 = 0,
mss: u32 = 0,
status: Status = .connected,
stream: bool,

snd_una: u32 = 0,
snd_nxt: u32 = 0,
rcv_nxt: u32 = 0,

ssthresh: u32 = thresh_init,
cwnd: u32 = 0,
incr: u32 = 0,
snd_wnd: u32 = wnd_snd_default,
rcv_wnd: u32 = wnd_rcv_default,
rmt_wnd: u32 = wnd_rcv_default,

rx_rttval: i32 = 0,
rx_srtt: i32 = 0,
rx_rto: u32 = rto_default,
rx_minrto: u32 = rto_min,

probe: Probe = .{},
ts_probe: u32 = 0,
probe_wait: u32 = 0,

current: u32 = 0,
interval: u32 = interval_default,
ts_flush: u32 = interval_default,
updated: bool = false,

nodelay: Nodelay = .off,
fastresend: u32 = 0,
fastlimit: u32 = fastack_limit_default,
nocwnd: bool = false,
dead_link: u32 = dead_link_default,
/// Total number of timeout retransmissions.
xmit: u32 = 0,

/// Messages waiting for the send window.
snd_queue: std.Deque(Segment) = .empty,
/// In-flight segments; `snd_buf.at(i).sn == snd_buf.at(0).sn +% i`.
snd_buf: std.Deque(Segment) = .empty,
/// Number of un-acknowledged segments in `snd_buf`.
nsnd_buf: u32 = 0,
/// In-order segments ready for `recv`.
rcv_queue: std.Deque(Segment) = .empty,
/// Out-of-order receive window, slot = `sn & (rcv_buf.len - 1)`.
rcv_buf: []?Segment = &.{},
nrcv_buf: u32 = 0,
acklist: std.ArrayList(Ack) = .empty,
/// Scratch space where outgoing datagrams are assembled.
buffer: []u8 = &.{},
/// Recycled payload buffers. Its capacity is the pool limit.
pool: std.ArrayList(std.ArrayList(u8)) = .empty,

//---------------------------------------------------------------------
// Lifecycle & configuration
//---------------------------------------------------------------------

/// Creates a control block for conversation `conv`. Both peers must use the
/// same `conv`. The returned value holds no self references and may be moved.
pub fn init(gpa: Allocator, conv: u32, options: Options) InitError!Session {
    var session: Session = .{
        .gpa = gpa,
        .conv = conv,
        .output = options.output,
        .stream = options.stream,
    };
    errdefer session.deinit();
    try session.setMtu(options.mtu);
    try session.setWindow(options.snd_wnd, options.rcv_wnd);
    session.setMode(options.mode);
    return session;
}

pub fn deinit(session: *Session) void {
    const gpa = session.gpa;
    inline for (.{
        &session.snd_queue,
        &session.snd_buf,
        &session.rcv_queue,
    }) |deque| {
        var it = deque.iterator();
        while (it.nextPtr()) |seg| seg.data.deinit(gpa);
        deque.deinit(gpa);
    }
    for (session.rcv_buf) |*slot| {
        if (slot.*) |*seg| seg.data.deinit(gpa);
    }
    gpa.free(session.rcv_buf);
    for (session.pool.items) |*data| data.deinit(gpa);
    session.pool.deinit(gpa);
    session.acklist.deinit(gpa);
    gpa.free(session.buffer);
    session.* = undefined;
}

/// Sets the maximum datagram size handed to `Output` (default 1400).
pub fn setMtu(session: *Session, mtu: u32) InitError!void {
    if (mtu < mtu_min or mtu > mtu_max) return error.InvalidMtu;
    const buffer = try session.gpa.alloc(u8, (mtu + overhead) * 3);
    session.gpa.free(session.buffer);
    session.buffer = buffer;
    session.mtu = mtu;
    session.mss = mtu - overhead;
}

/// Sets the send and receive window sizes in segments. A value of 0 keeps
/// the current setting. The receive window is at least `wnd_rcv_default`.
pub fn setWindow(session: *Session, snd_wnd: u32, rcv_wnd: u32) Allocator.Error!void {
    if (rcv_wnd > 0) {
        const wnd = std.math.clamp(rcv_wnd, wnd_rcv_default, wnd_max);
        try session.reserveReceiveWindow(wnd);
        session.rcv_wnd = wnd;
    }
    if (snd_wnd > 0) session.snd_wnd = @min(snd_wnd, wnd_max);
    try session.pool.ensureTotalCapacityPrecise(
        session.gpa,
        session.snd_wnd + session.rcv_wnd + pool_reserve,
    );
}

pub fn setMode(session: *Session, mode: Mode) void {
    session.nodelay = mode.nodelay;
    session.rx_minrto = if (mode.nodelay == .off) rto_min else rto_nodelay;
    session.interval = std.math.clamp(mode.interval, 10, 5000);
    session.fastresend = mode.fast_resend;
    session.nocwnd = !mode.congestion_control;
}

/// Number of segments not yet acknowledged by the peer (queued + in flight).
pub fn waitSnd(session: *const Session) u32 {
    return session.nsnd_buf + @as(u32, @intCast(session.snd_queue.len));
}

pub fn isDead(session: *const Session) bool {
    return session.status == .dead;
}

/// The largest message `send` accepts in message (non-stream) mode.
pub fn maxMessageSize(session: *const Session) usize {
    return @as(usize, session.mss) * max_fragments;
}

//---------------------------------------------------------------------
// Application interface
//---------------------------------------------------------------------

/// Queues `data` for transmission and returns the number of bytes accepted.
/// Messages larger than the MSS are fragmented. Nothing is transmitted until
/// the next `flush`/`update`.
///
/// In message mode the whole message is accepted or an error is returned. In
/// stream mode a prefix may be accepted when the rest would be too large.
pub fn send(session: *Session, data: []const u8) SendError!usize {
    if (data.len == 0) return error.EmptyData;
    var rest = data;

    // Rollback state so a failed send leaves the queue unchanged.
    // (Don't hold pointers into `snd_queue` here: it may reallocate.)
    const queued_before = session.snd_queue.len;
    var extended_from: ?usize = null;
    errdefer {
        while (session.snd_queue.len > queued_before) {
            var seg = session.snd_queue.popBack().?;
            session.freeSegment(&seg);
        }
        if (extended_from) |len| session.snd_queue.backPtr().?.data.shrinkRetainingCapacity(len);
    }

    if (session.stream) {
        if (session.snd_queue.backPtr()) |last| {
            const n = @min(session.mss -| last.data.items.len, rest.len);
            if (n > 0) {
                try last.data.appendSlice(session.gpa, rest[0..n]);
                extended_from = last.data.items.len - n;
                rest = rest[n..];
            }
        }
        if (rest.len == 0) return data.len;
    }

    const count = std.math.divCeil(usize, rest.len, session.mss) catch unreachable;
    if (count > max_fragments) {
        if (session.stream and rest.len < data.len) return data.len - rest.len;
        return error.MessageTooLarge;
    }

    try session.snd_queue.ensureUnusedCapacity(session.gpa, count);
    for (0..count) |i| {
        const n = @min(rest.len, session.mss);
        var seg = try session.newSegment(rest[0..n]);
        seg.frg = if (session.stream) 0 else @intCast(count - i - 1);
        session.snd_queue.pushBackAssumeCapacity(seg);
        rest = rest[n..];
    }
    return data.len;
}

/// Size of the next complete message, or null if none is available.
pub fn peekSize(session: *const Session) ?usize {
    const first = session.rcv_queue.frontPtr() orelse return null;
    if (first.frg == 0) return first.data.items.len;
    if (session.rcv_queue.len < @as(usize, first.frg) + 1) return null;

    var total: usize = 0;
    var it = session.rcv_queue.iterator();
    while (it.nextPtr()) |seg| {
        total += seg.data.items.len;
        if (seg.frg == 0) break;
    }
    return total;
}

/// Copies the next complete message into `buffer` and returns its length.
pub fn recv(session: *Session, buffer: []u8) RecvError!usize {
    const size = session.peekSize() orelse return error.NoData;
    if (size > buffer.len) return error.BufferTooSmall;

    const recover = session.rcv_queue.len >= session.rcv_wnd;

    var n: usize = 0;
    while (session.rcv_queue.popFront()) |popped| {
        var seg = popped;
        @memcpy(buffer[n..][0..seg.data.items.len], seg.data.items);
        n += seg.data.items.len;
        const last = seg.frg == 0;
        session.freeSegment(&seg);
        if (last) break;
    }
    assert(n == size);

    session.moveReady();

    // Tell the peer our window re-opened.
    if (recover and session.rcv_queue.len < session.rcv_wnd) session.probe.ask_tell = true;
    return n;
}

/// Processes one datagram received from the transport.
pub fn input(session: *Session, packet: []const u8) InputError!void {
    if (packet.len < overhead) return error.Truncated;

    const prev_una = session.snd_una;
    // Highest ACKed sn (with its send timestamp) seen in this packet.
    var max_ack: ?Ack = null;
    var rest = packet;

    while (rest.len >= overhead) {
        const h: Header = .decode(rest[0..overhead]);
        rest = rest[overhead..];

        if (h.conv != session.conv) return error.ConvMismatch;
        if (rest.len < h.len) return error.Truncated;
        if (!h.cmd.isValid()) return error.InvalidCommand;

        const payload = rest[0..h.len];
        rest = rest[h.len..];

        session.rmt_wnd = h.wnd;
        session.parseUna(h.una);
        session.shrinkBuf();

        switch (h.cmd) {
            .ack => {
                const rtt = timeDiff(session.current, h.ts);
                if (rtt >= 0) session.updateRtt(rtt);
                session.parseAck(h.sn);
                session.shrinkBuf();
                const newer = if (max_ack) |m|
                    timeDiff(h.sn, m.sn) > 0 and timeDiff(h.ts, m.ts) > 0
                else
                    true;
                if (newer) max_ack = .{ .sn = h.sn, .ts = h.ts };
            },
            .push => {
                if (timeDiff(h.sn, session.rcv_nxt +% session.rcv_wnd) < 0) {
                    try session.acklist.append(session.gpa, .{ .sn = h.sn, .ts = h.ts });
                    if (timeDiff(h.sn, session.rcv_nxt) >= 0) {
                        try session.parseData(h.sn, h.frg, payload);
                    }
                }
            },
            .wask => session.probe.ask_tell = true,
            .wins => {},
            _ => unreachable,
        }
    }

    if (max_ack) |m| session.parseFastack(m.sn, m.ts);

    // Congestion window growth: slow start, then congestion avoidance.
    if (timeDiff(session.snd_una, prev_una) > 0 and session.cwnd < session.rmt_wnd) {
        const mss = session.mss;
        if (session.cwnd < session.ssthresh) {
            session.cwnd += 1;
            session.incr +%= mss;
        } else {
            session.incr = @max(session.incr, mss);
            session.incr +%= (mss *% mss) / session.incr + mss / 16;
            if ((session.cwnd + 1) *% mss <= session.incr) {
                session.cwnd = (session.incr +% (mss - 1)) / mss;
            }
        }
        if (session.cwnd > session.rmt_wnd) {
            session.cwnd = session.rmt_wnd;
            session.incr = session.rmt_wnd *% mss;
        }
    }
}

/// Drives the protocol clock. Call repeatedly (every `interval` ms, or at the
/// time returned by `check`) with a monotonically increasing millisecond
/// timestamp; wrap-around is handled.
pub fn update(session: *Session, current: u32) FlushError!void {
    session.current = current;
    if (!session.updated) {
        session.updated = true;
        session.ts_flush = current;
    }

    var slap = timeDiff(current, session.ts_flush);
    if (slap >= time_diff_limit or slap < -time_diff_limit) {
        session.ts_flush = current;
        slap = 0;
    }

    if (slap >= 0) {
        session.ts_flush +%= session.interval;
        if (timeDiff(current, session.ts_flush) >= 0) {
            session.ts_flush = current +% session.interval;
        }
        try session.flush();
    }
}

/// Returns the timestamp at which `update` should next be called, assuming
/// no `input`/`send` happens in between.
pub fn check(session: *const Session, current: u32) u32 {
    if (!session.updated) return current;

    var ts_flush = session.ts_flush;
    const slap = timeDiff(current, ts_flush);
    if (slap >= time_diff_limit or slap < -time_diff_limit) ts_flush = current;
    if (timeDiff(current, ts_flush) >= 0) return current;

    var minimal: u32 = @intCast(timeDiff(ts_flush, current));
    var it = session.snd_buf.iterator();
    while (it.nextPtr()) |seg| {
        if (seg.acked) continue;
        const d = timeDiff(seg.resendts, current);
        if (d <= 0) return current;
        minimal = @min(minimal, @as(u32, @intCast(d)));
    }
    return current +% @min(minimal, session.interval);
}

/// Transmits pending ACKs, window probes, new and retransmitted data.
/// Usually called through `update`; calling it directly sends immediately.
pub fn flush(session: *Session) FlushError!void {
    if (!session.updated) return;

    const current = session.current;
    const prior_cwnd = session.cwnd;
    var out: PacketBuilder = .{ .session = session };
    const base: Header = .{
        .conv = session.conv,
        .cmd = .ack,
        .frg = 0,
        .wnd = @intCast(session.wndUnused()),
        .ts = 0,
        .sn = 0,
        .una = session.rcv_nxt,
        .len = 0,
    };

    // Acknowledgements. Like ikcp.c, the probe segments below reuse this
    // header, so they carry the last ACK's sn/ts (receivers ignore them for
    // probes, but this keeps the wire output identical to upstream).
    var ctrl = base;
    for (session.acklist.items) |ack| {
        ctrl.sn = ack.sn;
        ctrl.ts = ack.ts;
        try out.put(ctrl, &.{});
    }
    session.acklist.clearRetainingCapacity();

    // Probe the remote window while it is closed.
    if (session.rmt_wnd == 0) {
        if (session.probe_wait == 0) {
            session.probe_wait = probe_init;
            session.ts_probe = current +% session.probe_wait;
        } else if (timeDiff(current, session.ts_probe) >= 0) {
            session.probe_wait = @max(session.probe_wait, probe_init);
            session.probe_wait = @min(session.probe_wait + session.probe_wait / 2, probe_limit);
            session.ts_probe = current +% session.probe_wait;
            session.probe.ask_send = true;
        }
    } else {
        session.ts_probe = 0;
        session.probe_wait = 0;
    }

    if (session.probe.ask_send) {
        ctrl.cmd = .wask;
        try out.put(ctrl, &.{});
    }
    if (session.probe.ask_tell) {
        ctrl.cmd = .wins;
        try out.put(ctrl, &.{});
    }
    session.probe = .{};

    // Move messages from the queue into the send window.
    var cwnd = @min(session.snd_wnd, session.rmt_wnd);
    if (!session.nocwnd) cwnd = @min(session.cwnd, cwnd);

    while (timeDiff(session.snd_nxt, session.snd_una +% cwnd) < 0) {
        try session.snd_buf.ensureUnusedCapacity(session.gpa, 1);
        var seg = session.snd_queue.popFront() orelse break;
        seg.sn = session.snd_nxt;
        seg.ts = current;
        seg.resendts = current;
        seg.rto = session.rx_rto;
        seg.fastack = 0;
        seg.xmit = 0;
        session.snd_buf.pushBackAssumeCapacity(seg);
        session.snd_nxt +%= 1;
        session.nsnd_buf += 1;
    }

    const resent: u32 = if (session.fastresend > 0) session.fastresend else std.math.maxInt(u32);
    // A fast-retransmit limit of 0 means unlimited.
    const fastlimit = if (session.fastlimit == 0) std.math.maxInt(u32) else session.fastlimit;
    const rtomin: u32 = if (session.nodelay == .off) session.rx_rto >> 3 else 0;
    var change = false;
    var lost = false;

    // (Re)transmit data segments.
    var it = session.snd_buf.iterator();
    while (it.nextPtr()) |seg| {
        if (seg.acked) continue;

        if (seg.xmit == 0) {
            seg.xmit = 1;
            seg.rto = session.rx_rto;
            seg.resendts = current +% seg.rto +% rtomin;
        } else if (timeDiff(current, seg.resendts) >= 0) {
            // Timeout retransmission.
            seg.xmit += 1;
            session.xmit +%= 1;
            seg.rto +|= switch (session.nodelay) {
                .off => @max(seg.rto, session.rx_rto),
                .on => seg.rto / 2,
                .aggressive => session.rx_rto / 2,
            };
            seg.resendts = current +% seg.rto;
            lost = true;
        } else if (seg.fastack >= resent and seg.xmit <= fastlimit) {
            // Fast retransmission.
            seg.xmit += 1;
            seg.fastack = 0;
            seg.resendts = current +% seg.rto;
            change = true;
        } else continue;

        seg.ts = current;
        try out.put(.{
            .conv = session.conv,
            .cmd = .push,
            .frg = seg.frg,
            .wnd = base.wnd,
            .ts = current,
            .sn = seg.sn,
            .una = session.rcv_nxt,
            .len = @intCast(seg.data.items.len),
        }, seg.data.items);

        if (seg.xmit >= session.dead_link) session.status = .dead;
    }

    try out.finish();

    if (change) {
        const inflight = session.snd_nxt -% session.snd_una;
        session.ssthresh = @max(inflight / 2, thresh_min);
        session.cwnd = session.ssthresh +% resent;
        session.incr = session.cwnd *% session.mss;
    }
    if (lost) {
        session.ssthresh = @max(prior_cwnd / 2, thresh_min);
        session.cwnd = 1;
        session.incr = session.mss;
    }
    if (session.cwnd < 1) {
        session.cwnd = 1;
        session.incr = session.mss;
    }
}

/// Signed distance `later - earlier` on the wrapping u32 clock / sequence space.
pub inline fn timeDiff(later: u32, earlier: u32) i32 {
    return @bitCast(later -% earlier);
}

//---------------------------------------------------------------------
// Internals
//---------------------------------------------------------------------

/// Packs segments into MTU sized datagrams in `session.buffer`.
const PacketBuilder = struct {
    session: *Session,
    len: usize = 0,

    fn put(b: *PacketBuilder, h: Header, payload: []const u8) FlushError!void {
        if (b.len + overhead + payload.len > b.session.mtu) try b.finish();
        h.encode(b.session.buffer[b.len..][0..overhead]);
        @memcpy(b.session.buffer[b.len + overhead ..][0..payload.len], payload);
        b.len += overhead + payload.len;
    }

    fn finish(b: *PacketBuilder) FlushError!void {
        if (b.len == 0) return;
        try b.session.output.send(b.session.buffer[0..b.len]);
        b.len = 0;
    }
};

fn wndUnused(session: *const Session) u32 {
    return session.rcv_wnd -| @as(u32, @intCast(session.rcv_queue.len));
}

fn newSegment(session: *Session, payload: []const u8) Allocator.Error!Segment {
    var data = session.pool.pop() orelse std.ArrayList(u8).empty;
    data.ensureTotalCapacity(session.gpa, @max(payload.len, session.mss)) catch |err| {
        data.deinit(session.gpa);
        return err;
    };
    data.appendSliceAssumeCapacity(payload);
    return .{ .data = data };
}

/// Releases the payload buffer of `seg` to the pool (or the allocator).
fn freeSegment(session: *Session, seg: *Segment) void {
    var data = seg.data;
    seg.data = .empty;
    if (data.capacity == 0) return;
    if (session.pool.items.len < session.pool.capacity) {
        data.clearRetainingCapacity();
        session.pool.appendAssumeCapacity(data);
    } else {
        data.deinit(session.gpa);
    }
}

fn reserveReceiveWindow(session: *Session, wnd: u32) Allocator.Error!void {
    try session.rcv_queue.ensureTotalCapacity(session.gpa, wnd);
    if (session.rcv_buf.len >= wnd) return;

    const ring = try session.gpa.alloc(?Segment, std.math.ceilPowerOfTwoAssert(usize, wnd));
    @memset(ring, null);
    for (session.rcv_buf) |slot| {
        const seg = slot orelse continue;
        ring[seg.sn & (ring.len - 1)] = seg;
    }
    session.gpa.free(session.rcv_buf);
    session.rcv_buf = ring;
}

/// Every buffered sequence number lies in `[rcv_nxt, rcv_nxt + rcv_buf.len)`,
/// so the slots never collide.
fn rcvSlot(session: *Session, sn: u32) *?Segment {
    return &session.rcv_buf[sn & (session.rcv_buf.len - 1)];
}

fn moveReady(session: *Session) void {
    while (session.rcv_queue.len < session.rcv_wnd) {
        const slot = session.rcvSlot(session.rcv_nxt);
        const seg = slot.* orelse break;
        assert(seg.sn == session.rcv_nxt);
        slot.* = null;
        session.rcv_queue.pushBackAssumeCapacity(seg);
        session.nrcv_buf -= 1;
        session.rcv_nxt +%= 1;
    }
}

fn parseData(session: *Session, sn: u32, frg: u8, payload: []const u8) Allocator.Error!void {
    const offset = timeDiff(sn, session.rcv_nxt);
    if (offset < 0 or offset >= session.rcv_wnd) return; // outside the receive window

    const slot = session.rcvSlot(sn);
    if (slot.* != null) return; // duplicate

    var seg = try session.newSegment(payload);
    seg.sn = sn;
    seg.frg = frg;
    slot.* = seg;
    session.nrcv_buf += 1;
    session.moveReady();
}

fn updateRtt(session: *Session, sample: i32) void {
    // Clamp absurd samples so hostile timestamps cannot overflow the estimator.
    const rtt: i32 = @min(sample, @as(i32, rto_max));
    if (session.rx_srtt == 0) {
        session.rx_srtt = rtt;
        session.rx_rttval = @divTrunc(rtt, 2);
    } else {
        const delta: i32 = @intCast(@abs(rtt - session.rx_srtt));
        session.rx_rttval = @divTrunc(3 * session.rx_rttval + delta, 4);
        session.rx_srtt = @max(1, @divTrunc(7 * session.rx_srtt + rtt, 8));
    }
    const rto = session.rx_srtt + @max(@as(i32, @intCast(session.interval)), 4 * session.rx_rttval);
    session.rx_rto = std.math.clamp(@as(u32, @intCast(rto)), session.rx_minrto, rto_max);
}

/// Drops segments the peer has cumulatively acknowledged (`sn < una`).
fn parseUna(session: *Session, una: u32) void {
    while (session.snd_buf.frontPtr()) |seg| {
        if (timeDiff(una, seg.sn) <= 0) break;
        if (!seg.acked) session.nsnd_buf -= 1;
        var removed = session.snd_buf.popFront().?;
        session.freeSegment(&removed);
    }
}

/// Marks a single segment as selectively acknowledged. O(1) because
/// sequence numbers in `snd_buf` are contiguous.
fn parseAck(session: *Session, sn: u32) void {
    if (timeDiff(sn, session.snd_una) < 0 or timeDiff(sn, session.snd_nxt) >= 0) return;
    const first = session.snd_buf.frontPtr() orelse return;
    const index = sn -% first.sn;
    if (index >= session.snd_buf.len) return;

    const seg = session.snd_buf.atPtr(index);
    assert(seg.sn == sn);
    if (seg.acked) return;
    seg.acked = true;
    session.nsnd_buf -= 1;
    session.freeSegment(seg);
}

/// Pops acknowledged segments off the window front and updates `snd_una`.
fn shrinkBuf(session: *Session) void {
    while (session.snd_buf.frontPtr()) |seg| {
        if (!seg.acked) break;
        _ = session.snd_buf.popFront();
    }
    session.snd_una = if (session.snd_buf.frontPtr()) |seg| seg.sn else session.snd_nxt;
}

/// Counts a "skip" for every in-flight segment older than `sn` that was sent
/// no later than the ACKed one (upstream's `IKCP_FASTACK_CONSERVE`, so that
/// ACKs of older transmissions don't trigger spurious fast retransmits).
fn parseFastack(session: *Session, sn: u32, ts: u32) void {
    if (timeDiff(sn, session.snd_una) < 0 or timeDiff(sn, session.snd_nxt) >= 0) return;
    var it = session.snd_buf.iterator();
    while (it.nextPtr()) |seg| {
        if (timeDiff(sn, seg.sn) <= 0) break;
        if (!seg.acked and timeDiff(ts, seg.ts) >= 0) seg.fastack += 1;
    }
}
