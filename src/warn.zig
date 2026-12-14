//! The `warn_timeout` line: one message if an activation outlives its timeout.
//!
//! No signal handler, no thread. The wait itself becomes watchable: a pidfd
//! with `poll` on Linux, `kqueue` with `EVFILT_PROC` on macOS. When the
//! deadline passes first, the thread that is already waiting prints the line
//! and then waits for the child without a deadline. If the platform refuses
//! the watch (an old kernel, a seccomp filter, a child that exited during
//! setup), the plain wait still happens and only the warning is lost.

const std = @import("std");
const c = std.c;
const Io = std.Io;
const linux = std.os.linux;
const posix = std.posix;
const process = std.process;
const testing = std.testing;
const time = std.time;
const builtin = @import("builtin");

const stdx = @import("stdx");
const Duration = stdx.time.Duration;

const stdio = @import("stdio.zig");

pub fn wait(
    io: Io,
    child: *process.Child,
    timeout: Duration,
    message: []const u8,
) process.Child.WaitError!process.Child.Term {
    if (timeout.nanoseconds == 0) return child.wait(io);
    if (builtin.os.tag == .linux) return waitLinux(io, child, timeout, message);
    if (builtin.os.tag == .macos) return waitDarwin(io, child, timeout, message);
    return child.wait(io);
}

fn waitLinux(
    io: Io,
    child: *process.Child,
    timeout: Duration,
    message: []const u8,
) process.Child.WaitError!process.Child.Term {
    const pid = child.id orelse return child.wait(io);
    const opened = linux.pidfd_open(pid, 0);
    if (linux.errno(opened) != .SUCCESS) return child.wait(io);

    const pidfd: posix.fd_t = @intCast(opened);
    defer _ = linux.close(pidfd);

    var fds = [_]posix.pollfd{.{ .fd = pidfd, .events = posix.POLL.IN }};
    const ready = posix.poll(&fds, timeoutMilliseconds(timeout)) catch return child.wait(io);
    if (ready == 0) {
        // The warning has to land while the child is still running, so this
        // is the one stderr write that flushes itself.
        stdio.err.print("{s}", .{message});
        stdio.err.flush();
        // The deadline passed; wait for the exit with no deadline left.
        _ = posix.poll(&fds, -1) catch |err|
            stdio.debug("warn wait: {s}", .{@errorName(err)});
    }
    return child.wait(io);
}

fn waitDarwin(
    io: Io,
    child: *process.Child,
    timeout: Duration,
    message: []const u8,
) process.Child.WaitError!process.Child.Term {
    const pid = child.id orelse return child.wait(io);
    const kq = c.kqueue();
    if (kq < 0) return child.wait(io);
    defer _ = c.close(kq);

    var change: c.Kevent = .{
        .ident = @intCast(pid),
        .filter = c.EVFILT.PROC,
        .flags = c.EV.ADD | c.EV.ONESHOT,
        .fflags = c.NOTE.EXIT,
        .data = 0,
        .udata = 0,
    };
    var event: c.Kevent = undefined;
    var deadline: c.timespec = .{
        .sec = @intCast(timeout.nanoseconds / time.ns_per_s),
        .nsec = @intCast(timeout.nanoseconds % time.ns_per_s),
    };

    const watched = c.kevent(
        kq,
        @ptrCast(&change),
        1,
        @ptrCast(&event),
        1,
        &deadline,
    );
    if (watched < 0) return child.wait(io);
    if (watched == 0) {
        stdio.err.print("{s}", .{message});
        stdio.err.flush();
        _ = c.kevent(kq, @ptrCast(&change), 0, @ptrCast(&event), 1, null);
    }
    return child.wait(io);
}

/// `poll` counts milliseconds and treats 0 as "do not wait", so a nonzero
/// timeout smaller than a millisecond rounds up to one.
fn timeoutMilliseconds(timeout: Duration) i32 {
    const whole = timeout.nanoseconds / time.ns_per_ms;
    const rounded = whole + @intFromBool(timeout.nanoseconds % time.ns_per_ms != 0);
    const ceiling: u64 = @intCast(std.math.maxInt(i32));
    return @intCast(@min(rounded, ceiling));
}

test "a nonzero timeout never rounds down to no wait" {
    try testing.expectEqual(@as(i32, 1), timeoutMilliseconds(.fromNanoseconds(1)));
    try testing.expectEqual(@as(i32, 1), timeoutMilliseconds(.fromMilliseconds(1)));
    try testing.expectEqual(@as(i32, 1500), timeoutMilliseconds(.fromMilliseconds(1500)));
    try testing.expectEqual(@as(i32, 100_000), timeoutMilliseconds(.fromSecondsComptime(100)));
}
