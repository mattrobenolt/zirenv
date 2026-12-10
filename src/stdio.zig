//! The one way zirenv writes to a terminal.
//!
//! `stdx.stdio` owns the buffered process-wide streams. Everything here is
//! infallible: the first failed write latches the stream's failure and later
//! writes drop. Buffered output only lands on flush, so anything that exits
//! goes through `exit`, and the one message that must land while a child is
//! still running flushes itself.

const std = @import("std");
const stdx = @import("stdx");
const builtin = @import("builtin");
const process = std.process;

/// The process's stdout.
pub const out = stdx.stdio.out;

/// The process's stderr.
pub const err = stdx.stdio.err;

pub fn flush() void {
    stdx.stdio.flush();
}

/// Ends the process with buffered output already on its way. Every exit in
/// zirenv goes through here; `process.exit` would drop the buffer.
pub fn exit(code: u8) noreturn {
    flush();
    process.exit(code);
}

/// Context for a failure that was recovered from: the old `std.log.debug`.
/// Compiled out of release builds, where it would only be noise.
pub fn debug(comptime fmt: []const u8, args: anytype) void {
    if (comptime builtin.mode != .debug) return;
    err.print("direnv: " ++ fmt ++ "\n", args);
}
