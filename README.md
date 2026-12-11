# zig-kcp

English | [简体中文](README.zh-CN.md)

A [KCP](https://github.com/skywind3000/kcp) implementation in Zig: a fast, reliable ARQ protocol that typically delivers 30–40% lower average latency than TCP, at the cost of some extra bandwidth.

**Requires Zig 0.17.** Protocol behaviour is **bit-for-bit identical** to upstream `ikcp.c`. A differential test runs both implementations through the same simulated network and compares every emitted datagram (see [Conformance](#conformance)).

## Highlights

- **Sans-IO core.** `Session` never touches sockets or clocks. You feed it datagrams and timestamps; it hands datagrams to your `Output`. That makes it usable with any transport and any `std.Io` implementation, and fully deterministic to test.
- **O(1) windows.** The send and receive windows are ring buffers indexed by sequence number. Selective ACKs and out-of-order inserts take constant time instead of a list scan. Payload buffers are pooled.
- **Typed API.** Error sets instead of `-1/-2/-3`. Mode presets instead of four magic integers. A type-safe `Output.init(ctx, fn)` instead of `?*anyopaque` casts. The wire header is a `packed struct(u192)`.
- **Hardened.** RTT samples and RTO back-off are clamped, so hostile packets can't overflow anything. Allocation failure never leaks or corrupts state (verified with `checkAllAllocationFailures`). `input` is coverage-guided fuzzed with `std.testing.fuzz`.

## Install

```sh
zig fetch --save git+https://github.com/jinzhongjia/zig-kcp
```

```zig
// build.zig
const kcp = b.dependency("kcp", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("kcp", kcp.module("kcp"));
```

## Usage

```zig
const std = @import("std");
const kcp = @import("kcp");

const Udp = struct {
    io: std.Io,
    socket: std.Io.net.Socket,
    peer: std.Io.net.IpAddress,

    fn send(udp: *Udp, packet: []const u8) !void {
        try udp.socket.send(udp.io, &udp.peer, packet);
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var udp: Udp = .{ ... };

    // Both peers must use the same conversation id.
    var session: kcp.Session = try .init(init.gpa, 0x1234, .{
        .mode = .fast,
        .output = .init(&udp, Udp.send),
    });
    defer session.deinit();

    _ = try session.send("hello");

    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        // Wait for a datagram, but no longer than KCP's next deadline.
        const now = kcp.now(io);
        const wait = kcp.timeDiff(session.check(now), now);
        const timeout: std.Io.Timeout = .{
            .duration = .{ .raw = .fromMilliseconds(wait), .clock = .awake },
        };
        if (udp.socket.receiveTimeout(io, &buf, timeout)) |msg| {
            try session.input(msg.data);
        } else |err| if (err != error.Timeout) return err;

        try session.update(kcp.now(io));

        while (session.recv(&buf)) |n| {
            std.debug.print("got: {s}\n", .{buf[0..n]});
        } else |_| {}
    }
}
```

See [`examples/`](examples) for a complete multi-user UDP chat server and client.

## API

| | |
|---|---|
| `Session.init(gpa, conv, options)` / `deinit()` | Create or destroy a control block. `Options`: `output`, `mode`, `mtu`, `snd_wnd`, `rcv_wnd`, `stream`. The value can be moved freely. |
| `send(data) !usize` | Queue a message. It is fragmented into at most 127 segments (`maxMessageSize()`). Errors: `EmptyData`, `MessageTooLarge`, `OutOfMemory`. A failed send leaves the queue unchanged. |
| `recv(buf) !usize` | Read the next complete message. Errors: `NoData`, `BufferTooSmall` (see `peekSize()`). |
| `input(packet) !void` | Feed a received datagram. Errors: `Truncated`, `ConvMismatch`, `InvalidCommand`, `OutOfMemory`. |
| `update(now_ms)` | Drive timers and flush. Call it at the time returned by `check(now_ms)`, or every `interval`. |
| `flush()` | Send pending ACKs and data immediately. |
| `setMode(mode)` / `setMtu(mtu)` / `setWindow(snd, rcv)` | Reconfigure at runtime. |
| `waitSnd()`, `peekSize()`, `isDead()` | Introspection. |
| `kcp.now(io)` | Monotonic milliseconds from `std.Io`, as KCP's wrapping `u32` clock. |
| `kcp.peekConv(packet)` | Read the conversation id of a raw datagram (for demultiplexing). |
| `kcp.Header` | The 24-byte wire header (`encode` / `decode`). |

### Modes

| Preset | Equivalent `ikcp_nodelay` | Use for |
|---|---|---|
| `.default` | `(0, 100, 0, 0)` | ikcp defaults |
| `.normal` | `(0, 40, 0, 0)` | Throughput, TCP-like back-off |
| `.fast` | `(1, 20, 2, 1)` | Interactive traffic |
| `.turbo` | `(1, 10, 2, 1)` | Lowest latency |

Or build your own: `.{ .nodelay = .aggressive, .interval = 10, .fast_resend = 2, .congestion_control = false }`.

## Build steps

```sh
zig build test                 # unit + behaviour tests on a simulated lossy network
zig build test --fuzz          # coverage-guided fuzzing of the input path
zig build conformance          # differential test against upstream ikcp.c
zig build bench                # micro benchmarks (ReleaseFast)
zig build sim -- 5 60 125      # compare modes: loss%, rtt min/max, deterministic virtual time
zig build server -- 9999       # chat server example
zig build client -- 127.0.0.1 9999
```

## Wire format

```
0               4       5       6       8 (bytes)
+---------------+-------+-------+-------+
|     conv      |  cmd  |  frg  |  wnd  |
+---------------+-------+-------+-------+   8
|      ts       |      sn       |
+---------------+---------------+          16
|      una      |      len      |
+---------------+---------------+          24
```

All fields are little-endian. `cmd` is one of `push` (81), `ack` (82), `wask` (83) or `wins` (84).

## Conformance

`zig build conformance` compiles upstream `ikcp.c`, vendored unmodified in [`vendor/ikcp`](vendor/ikcp) at commit [`b1a7a21`](https://github.com/skywind3000/kcp/commit/b1a7a2101dcbb96017681a500d6b82bbe5a88766). It runs the C code and this library through the same simulated network with the same random seed. There are 54 scenarios: echo RTT tests in every mode, plus bidirectional bulk transfer of random 1 B–4 KiB messages in message and stream mode, each at 0/5/10% loss with jittery latency.

A scenario passes only if both sides emit exactly the same datagrams (hashed) and deliver exactly the same bytes. The loss and latency of every datagram are drawn from the shared RNG, so even a one-byte difference changes everything after it.

Note on the classic numbers in ikcp's README (default mode, avg RTT ≈ 740ms): current upstream C code produces roughly 1.8–4.7s in default mode under the same 10%-round-trip-loss model, and this library matches it exactly.

## Differences from ikcp.c

These only concern inputs the conformance test does not exercise:

- `send("")` returns `error.EmptyData` (C queues an empty message).
- MTU is limited to `[50, 65535]`, and windows to 65535 (the header's `wnd` field is 16 bits).
- RTT samples are clamped to `rto_max` and RTO back-off saturates instead of wrapping.
- Duplicate segments are dropped before any allocation.
- The pluggable congestion-control hooks (`ikcp_setcc`) are not implemented.

## License

Based on the original KCP protocol by skywind3000.
