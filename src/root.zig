//! KCP - a fast and reliable ARQ protocol, for Zig 0.17.
//!
//! Based on ikcp.c by skywind3000. See `Session` for the control block and
//! `Header` for the wire format.

const std = @import("std");

pub const Session = @import("Session.zig");
pub const wire = @import("wire.zig");
pub const Header = wire.Header;

pub const Output = Session.Output;
pub const Options = Session.Options;
pub const Mode = Session.Mode;
pub const Nodelay = Session.Nodelay;
pub const Status = Session.Status;
pub const Command = wire.Command;

pub const timeDiff = Session.timeDiff;

/// Reads the conversation id of a raw datagram (null if it is too short).
pub const peekConv = wire.peekConv;

/// Current time in milliseconds on a monotonic clock, truncated to the
/// wrapping 32-bit timestamp KCP expects for `Session.update`/`Session.check`.
pub fn now(io: std.Io) u32 {
    const ms = std.Io.Clock.awake.now(io).toMilliseconds();
    return @truncate(@as(u64, @bitCast(ms)));
}

test {
    std.testing.refAllDecls(@This());
    _ = wire;
    _ = @import("tests.zig");
}
