//! The `warn_timeout` message: one line to stderr if an activation runs long.
//!
//! The timer is a POSIX interval timer, armed for the one `fork`+`exec`+source
//! that the timeout exists to catch. It costs two syscalls, so an activation
//! that finishes on time pays nothing for a feature that almost never fires. A
//! thread would cost ~100 µs on every activation instead.

const std = @import("std");
const stdx = @import("stdx");
const builtin = @import("builtin");
const assert = std.debug.assert;
const posix = std.posix;
const linux = std.os.linux;
const time = std.time;
const Duration = stdx.time.Duration;

var message: [1024]u8 = undefined;
var message_len: usize = 0;

pub const Timer = struct {
    armed: bool,

    /// Copies `text` into a static buffer the signal handler can write, then
    /// arms SIGALRM. A zero timeout and an empty message both leave the timer
    /// disarmed.
    pub fn arm(text: []const u8, timeout: Duration) Timer {
        if (timeout.nanoseconds == 0 or text.len == 0) return .{ .armed = false };
        assert(text.len <= message.len);
        @memcpy(message[0..text.len], text);
        message_len = text.len;

        const action: posix.Sigaction = .{
            .handler = .{ .handler = onAlarm },
            .mask = posix.sigemptyset(),
            .flags = posix.SA.RESTART,
        };
        posix.sigaction(.ALRM, &action, null);
        setTimer(timeout);
        return .{ .armed = true };
    }

    pub fn disarm(self: Timer) void {
        if (!self.armed) return;
        setTimer(.zero);
    }
};

fn onAlarm(_: posix.SIG) callconv(.c) void {
    const bytes = message[0..message_len];
    if (builtin.os.tag == .linux) {
        _ = linux.write(2, bytes.ptr, bytes.len);
    } else {
        _ = std.c.write(2, bytes.ptr, bytes.len);
    }
}

/// A zero duration disarms. Linux gets microsecond resolution from
/// `setitimer`; macOS, which always links libc, falls back to `alarm(2)`, so a
/// timeout is rounded up to a whole second there.
fn setTimer(timeout: Duration) void {
    if (builtin.os.tag == .linux) {
        const seconds = timeout.nanoseconds / time.ns_per_s;
        var micros = (timeout.nanoseconds % time.ns_per_s) / time.ns_per_us;
        // A sub-microsecond timeout would otherwise become {0, 0}, which
        // disarms the timer instead of firing it.
        if (timeout.nanoseconds != 0 and seconds == 0 and micros == 0) micros = 1;

        const spec: linux.itimerspec = .{
            .it_interval = .{ .sec = 0, .nsec = 0 },
            // The syscall takes the old `timeval`, so the field std names
            // `nsec` is read as microseconds; passing nanoseconds gets EINVAL
            // for every value below one second.
            .it_value = .{ .sec = @intCast(seconds), .nsec = @intCast(micros) },
        };
        _ = linux.setitimer(@backingInt(linux.ITIMER.REAL), &spec, null);
    } else {
        const whole = timeout.nanoseconds / time.ns_per_s;
        const seconds = whole + @as(u64, @intFromBool(timeout.nanoseconds % time.ns_per_s != 0));
        _ = std.c.alarm(@intCast(seconds));
    }
}
