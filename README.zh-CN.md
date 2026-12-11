# zig-kcp

[English](README.md) | 简体中文

[KCP](https://github.com/skywind3000/kcp) 协议的 Zig 实现：一个快速可靠的 ARQ 协议，以少量额外带宽为代价，平均延迟通常比 TCP 低 30%–40%。

**需要 Zig 0.17。** 协议行为与上游 `ikcp.c` **逐比特一致**：差分测试会让两个实现跑过同一个模拟网络，并比较发出的每一个数据报（见[一致性测试](#一致性测试)）。

## 亮点

- **Sans-IO 核心**：`Session` 不接触 socket 和时钟。你提供数据报和时间戳，它把要发送的数据报交给你的 `Output`。因此可以搭配任意传输层和任意 `std.Io` 实现，测试也完全确定。
- **O(1) 窗口**：发送和接收窗口都是按序号索引的环形缓冲区，选择性 ACK 和乱序插入都是常数时间，不再线性扫描。载荷缓冲区会被池化复用。
- **类型化 API**：用错误集合代替 `-1/-2/-3`，用模式预设代替四个魔法整数，用类型安全的 `Output.init(ctx, fn)` 代替 `?*anyopaque` 强转。线上包头是一个 `packed struct(u192)`。
- **健壮**：RTT 采样和 RTO 退避都做了钳制，恶意数据包无法造成溢出。内存分配失败不会泄漏或破坏状态（经 `checkAllAllocationFailures` 验证）。`input` 路径使用 `std.testing.fuzz` 做覆盖率引导的模糊测试。

## 安装

```sh
zig fetch --save git+https://github.com/jinzhongjia/zig-kcp
```

```zig
// build.zig
const kcp = b.dependency("kcp", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("kcp", kcp.module("kcp"));
```

## 使用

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

    // 双方必须使用相同的会话 id
    var session: kcp.Session = try .init(init.gpa, 0x1234, .{
        .mode = .fast,
        .output = .init(&udp, Udp.send),
    });
    defer session.deinit();

    _ = try session.send("hello");

    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        // 等待数据报，但不超过 KCP 的下一个截止时间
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

完整的多用户 UDP 聊天室服务端和客户端见 [`examples/`](examples)。

## API

| | |
|---|---|
| `Session.init(gpa, conv, options)` / `deinit()` | 创建或销毁控制块。`Options`：`output`、`mode`、`mtu`、`snd_wnd`、`rcv_wnd`、`stream`。值可以自由移动。 |
| `send(data) !usize` | 把消息加入发送队列，最多分成 127 片（`maxMessageSize()`）。错误：`EmptyData`、`MessageTooLarge`、`OutOfMemory`。发送失败时队列保持不变。 |
| `recv(buf) !usize` | 读取下一条完整消息。错误：`NoData`、`BufferTooSmall`（见 `peekSize()`）。 |
| `input(packet) !void` | 输入收到的数据报。错误：`Truncated`、`ConvMismatch`、`InvalidCommand`、`OutOfMemory`。 |
| `update(now_ms)` | 驱动定时器并刷新。在 `check(now_ms)` 返回的时刻调用，或者每隔 `interval` 调用一次。 |
| `flush()` | 立即发送待发的 ACK 和数据。 |
| `setMode(mode)` / `setMtu(mtu)` / `setWindow(snd, rcv)` | 运行时重新配置。 |
| `waitSnd()`、`peekSize()`、`isDead()` | 状态查询。 |
| `kcp.now(io)` | 从 `std.Io` 读取单调毫秒时间，转成 KCP 使用的回绕 `u32` 时钟。 |
| `kcp.peekConv(packet)` | 读取原始数据报的会话 id（用于多路分发）。 |
| `kcp.Header` | 24 字节线上包头（`encode` / `decode`）。 |

### 模式

| 预设 | 等价 `ikcp_nodelay` | 适用场景 |
|---|---|---|
| `.default` | `(0, 100, 0, 0)` | ikcp 默认值 |
| `.normal` | `(0, 40, 0, 0)` | 吞吐优先，类 TCP 退避 |
| `.fast` | `(1, 20, 2, 1)` | 交互式流量 |
| `.turbo` | `(1, 10, 2, 1)` | 最低延迟 |

也可以自定义：`.{ .nodelay = .aggressive, .interval = 10, .fast_resend = 2, .congestion_control = false }`。

## 构建命令

```sh
zig build test                 # 单元测试 + 在模拟丢包网络上的行为测试
zig build test --fuzz          # 对 input 路径做覆盖率引导的模糊测试
zig build conformance          # 与上游 ikcp.c 做差分测试
zig build bench                # 微基准（ReleaseFast）
zig build sim -- 5 60 125      # 对比各模式：丢包率%、RTT 最小/最大值，确定性虚拟时间
zig build server -- 9999       # 聊天室服务端示例
zig build client -- 127.0.0.1 9999
```

## 线上格式

```
0               4       5       6       8 (字节)
+---------------+-------+-------+-------+
|     conv      |  cmd  |  frg  |  wnd  |
+---------------+-------+-------+-------+   8
|      ts       |      sn       |
+---------------+---------------+          16
|      una      |      len      |
+---------------+---------------+          24
```

所有字段均为小端序。`cmd` 取值为 `push` (81)、`ack` (82)、`wask` (83)、`wins` (84)。

## 一致性测试

`zig build conformance` 会编译上游 `ikcp.c`（未经修改，放在 [`vendor/ikcp`](vendor/ikcp)，对应提交 [`b1a7a21`](https://github.com/skywind3000/kcp/commit/b1a7a2101dcbb96017681a500d6b82bbe5a88766)），然后用相同的随机种子，让 C 实现和本库跑过同一个模拟网络。一共 54 个场景：各模式下的回显 RTT 测试，以及消息模式和流模式下的双向批量传输（消息大小随机，1 B–4 KiB），丢包率分别为 0/5/10%，延迟带抖动。

只有当两边发出的数据报完全相同（按哈希比较）、交付的数据也完全相同时，场景才算通过。每个数据报的丢包与延迟都从共享的随机数生成器中抽取，所以哪怕一个字节不同，之后的一切都会跟着不同。

关于 ikcp README 中的经典数据（default 模式平均 RTT ≈ 740ms）：在同样的往返 10% 丢包模型下，当前上游 C 代码在 default 模式下约为 1.8–4.7 秒，本库与之完全一致。

## 与 ikcp.c 的差异

以下差异只涉及一致性测试不会覆盖的输入：

- `send("")` 返回 `error.EmptyData`（C 版本会发送一条空消息）。
- MTU 限制在 `[50, 65535]`，窗口最大 65535（包头的 `wnd` 字段为 16 位）。
- RTT 采样钳制到 `rto_max`，RTO 退避使用饱和运算而不是回绕。
- 重复的分片在分配内存之前就被丢弃。
- 未实现可插拔拥塞控制钩子（`ikcp_setcc`）。

## 许可

基于 skywind3000 的原始 KCP 协议。
