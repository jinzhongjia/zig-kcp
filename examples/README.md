# Examples: KCP chat room over UDP

A multi-user chat server and an interactive client, built on `std.Io` (Zig 0.17).

```sh
zig build server               # listens on 0.0.0.0:9999
zig build server -- 8888       # custom port

zig build client               # connects to 127.0.0.1:9999
zig build client -- 10.0.0.5 8888
```

Run one server and as many clients as you like, each in its own terminal. Type a line to chat. Commands:

| Command | |
|---|---|
| `/list` | List online users |
| `/rename <name>` | Change your name (1–20 bytes, unique) |
| `/quit` | Leave |

`zig build examples` installs both binaries into `zig-out/bin/`.

## How it works

**Server** ([`udp_server.zig`](udp_server.zig)) is a single-threaded event loop with one `Session` per client, keyed by source address:

1. `socket.receiveTimeout(io, buf, timeout)` blocks until a datagram arrives or the earliest `check()` deadline among all clients passes. There's no busy polling.
2. Datagrams with a foreign conversation id (`kcp.peekConv`) are ignored. Unknown addresses become new clients.
3. `tick()` runs `update()` for every client and drops clients that sent `/quit`, went silent for 5s, or whose link died (`isDead()`).

Each client's KCP output is a method on the client itself, wired with `Output.init(client, Client.output)`, so the callback receives a typed `*Client`.

**Client** ([`udp_client.zig`](udp_client.zig)) shows `std.Io` concurrency:

```
 stdin task (io.concurrent)            main task
 ──────────────────────────            ─────────────────────────────────
 takeDelimiter('\n') ──► Io.Queue ──►  receiveTimeout ─► input ─► recv ─► print
                         (bounded)     queue.get(min = 0)  ─► send
                                       update / check / heartbeat
```

When the user types `/quit`, or stdin closes, the main task flushes and returns. The `defer stdin_task.cancel(io)` then interrupts the blocked stdin read. A `/ping` heartbeat every second keeps the server from timing the client out.
