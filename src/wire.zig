//! KCP wire format.
//!
//! Every segment starts with a 24-byte header:
//!
//! ```text
//! 0               4       5       6       8 (bytes)
//! +---------------+-------+-------+-------+
//! |     conv      |  cmd  |  frg  |  wnd  |
//! +---------------+-------+-------+-------+   8
//! |      ts       |      sn       |
//! +---------------+---------------+          16
//! |      una      |      len      |
//! +---------------+---------------+          24
//! ```
//!
//! All fields are little-endian on the wire. Because a `packed struct` lays its
//! fields out from the least significant bit upwards, reading/writing the whole
//! header as a single little-endian `u192` produces exactly this layout on any
//! host endianness.

const std = @import("std");

pub const Header = packed struct(u192) {
    conv: u32,
    cmd: Command,
    frg: u8,
    wnd: u16,
    ts: u32,
    sn: u32,
    una: u32,
    /// Payload length following the header.
    len: u32,

    pub const size = @divExact(@bitSizeOf(Header), 8);

    pub fn encode(h: Header, out: *[size]u8) void {
        std.mem.writeInt(u192, out, @bitCast(h), .little);
    }

    pub fn decode(in: *const [size]u8) Header {
        return @bitCast(std.mem.readInt(u192, in, .little));
    }
};

comptime {
    std.debug.assert(Header.size == 24);
}

/// Segment command. Non-exhaustive so that arbitrary bytes from the network can
/// be decoded safely and then rejected via `Command.isValid`.
pub const Command = enum(u8) {
    /// Data segment.
    push = 81,
    ack = 82,
    /// Window probe (ask).
    wask = 83,
    /// Window size (tell).
    wins = 84,
    _,

    pub fn isValid(cmd: Command) bool {
        return switch (cmd) {
            .push, .ack, .wask, .wins => true,
            _ => false,
        };
    }
};

/// Reads the conversation id from the start of a raw packet without decoding
/// the rest of the header. Useful for demultiplexing on a shared socket.
pub fn peekConv(packet: []const u8) ?u32 {
    if (packet.len < Header.size) return null;
    return std.mem.readInt(u32, packet[0..4], .little);
}

test "wire layout is little-endian and field ordered" {
    const h: Header = .{
        .conv = 0x04030201,
        .cmd = .push,
        .frg = 0x06,
        .wnd = 0x0807,
        .ts = 0x0c0b0a09,
        .sn = 0x100f0e0d,
        .una = 0x14131211,
        .len = 0x18171615,
    };
    var buf: [Header.size]u8 = undefined;
    h.encode(&buf);
    try std.testing.expectEqualSlices(u8, &.{
        0x01, 0x02, 0x03, 0x04, 81,   0x06, 0x07, 0x08,
        0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10,
        0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18,
    }, &buf);
    try std.testing.expectEqual(h, Header.decode(&buf));
    try std.testing.expectEqual(@as(?u32, 0x04030201), peekConv(&buf));
}

test "decode accepts unknown commands" {
    var buf: [Header.size]u8 = @splat(0);
    buf[4] = 0xff;
    const h: Header = .decode(&buf);
    try std.testing.expect(!h.cmd.isValid());
    try std.testing.expectEqual(@as(?u32, null), peekConv(buf[0..23]));
}
