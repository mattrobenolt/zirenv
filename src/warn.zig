//! The `warn_timeout` message: one line to stderr if an activation runs long.
//!
//! The timer is a POSIX interval timer, armed for the one `fork`+`exec`+source
//! that the timeout exists to catch. It costs two syscalls, so an activation
//! that finishes on time pays nothing for a feature that almost never fires. A
//! thread would cost ~100 µs on every activation instead.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const mem = std.mem;

var message: [1024]u8 = undefined;
var message_len: usize = 0;

pub const Timer = struct {
    armed: bool,

    /// Copies `text` into a static buffer the signal handler can write, then
    /// arms SIGALRM. A `timeout_ms` of zero and an empty message both leave
    /// the timer disarmed.
    pub fn arm(text: []const u8, timeout_ms: u64) Timer {
        if (timeout_ms == 0 or text.len == 0) return .{ .armed = false };
        assert(text.len <= message.len);
        @memcpy(message[0..text.len], text);
        message_len = text.len;

        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = onAlarm },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESTART,
        };
        std.posix.sigaction(.ALRM, &action, null);
        setTimer(timeout_ms);
        return .{ .armed = true };
    }

    pub fn disarm(self: Timer) void {
        if (!self.armed) return;
        setTimer(0);
    }
};

fn onAlarm(_: std.posix.SIG) callconv(.c) void {
    const bytes = message[0..message_len];
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.write(2, bytes.ptr, bytes.len);
    } else {
        _ = std.c.write(2, bytes.ptr, bytes.len);
    }
}

/// A zero `ms` disarms. Linux gets millisecond resolution from `setitimer`;
/// macOS, which always links libc, falls back to `alarm(2)` and rounds up.
fn setTimer(ms: u64) void {
    if (builtin.os.tag == .linux) {
        const spec: std.os.linux.itimerspec = .{
            .it_interval = .{ .sec = 0, .nsec = 0 },
            // The syscall takes the old `timeval`, so the field std names
            // `nsec` is read as microseconds; passing nanoseconds gets EINVAL
            // for every value below one second.
            .it_value = .{
                .sec = @intCast(ms / std.time.ms_per_s),
                .nsec = @intCast((ms % std.time.ms_per_s) * std.time.us_per_ms),
            },
        };
        _ = std.os.linux.setitimer(@backingInt(std.os.linux.ITIMER.REAL), &spec, null);
    } else {
        _ = std.c.alarm(@intCast((ms + 999) / 1000));
    }
}

/// Go's duration syntax, which is what `direnv.toml` and `DIRENV_WARN_TIMEOUT`
/// already contain: `5s`, `1m30s`, `500ms`, `1.5s`, `2h`, or a bare `0`.
pub fn parseMs(text: []const u8) error{InvalidDuration}!u64 {
    const source = mem.trim(u8, text, " \t");
    if (mem.eql(u8, source, "0")) return 0;

    var total_ns: f64 = 0;
    var index: usize = 0;
    while (index < source.len) {
        const number_start = index;
        while (index < source.len and (std.ascii.isDigit(source[index]) or source[index] == '.')) {
            index += 1;
        }
        if (index == number_start) return error.InvalidDuration;
        const number = std.fmt.parseFloat(f64, source[number_start..index]) catch
            return error.InvalidDuration;
        if (!(number >= 0)) return error.InvalidDuration;

        const unit_start = index;
        while (index < source.len and !std.ascii.isDigit(source[index]) and source[index] != '.') {
            index += 1;
        }
        const scale: f64 = scaleOf(source[unit_start..index]) orelse return error.InvalidDuration;
        total_ns += number * scale;
    }

    if (source.len == 0) return error.InvalidDuration;
    return @intFromFloat(total_ns / @as(f64, @floatFromInt(std.time.ns_per_ms)));
}

fn scaleOf(unit: []const u8) ?f64 {
    if (mem.eql(u8, unit, "ns")) return 1;
    if (mem.eql(u8, unit, "us") or mem.eql(u8, unit, "µs") or mem.eql(u8, unit, "μs")) {
        return std.time.ns_per_us;
    }
    if (mem.eql(u8, unit, "ms")) return std.time.ns_per_ms;
    if (mem.eql(u8, unit, "s")) return std.time.ns_per_s;
    if (mem.eql(u8, unit, "m")) return 60 * @as(f64, std.time.ns_per_s);
    if (mem.eql(u8, unit, "h")) return 3600 * @as(f64, std.time.ns_per_s);
    return null;
}

/// The spelling `direnv status` uses, borrowed from Go's `Duration.String`.
pub fn formatMs(ms: u64, buffer: []u8) []const u8 {
    const ms_per_s = 1000;
    const ms_per_min = 60 * ms_per_s;
    const ms_per_hour = 60 * ms_per_min;
    if (ms == 0) return "0s";
    if (ms < ms_per_s) return std.fmt.bufPrint(buffer, "{d}ms", .{ms}) catch "?";
    if (ms < ms_per_min) {
        if (ms % ms_per_s == 0) {
            return std.fmt.bufPrint(buffer, "{d}s", .{ms / ms_per_s}) catch "?";
        }
        const text = std.fmt.bufPrint(buffer, "{d}.{d:0>3}s", .{
            ms / ms_per_s,
            ms % ms_per_s,
        }) catch return "?";
        // Go trims trailing zeros: 1.500s is 1.5s.
        var end = text.len - 1;
        while (end > 0 and text[end - 1] == '0') end -= 1;
        buffer[end] = 's';
        return buffer[0 .. end + 1];
    }
    if (ms < ms_per_hour) {
        return std.fmt.bufPrint(buffer, "{d}m{d}s", .{
            ms / ms_per_min,
            (ms % ms_per_min) / ms_per_s,
        }) catch "?";
    }
    return std.fmt.bufPrint(buffer, "{d}h{d}m{d}s", .{
        ms / ms_per_hour,
        (ms % ms_per_hour) / ms_per_min,
        (ms % ms_per_min) / ms_per_s,
    }) catch "?";
}

test parseMs {
    try std.testing.expectEqual(5000, try parseMs("5s"));
    try std.testing.expectEqual(90_000, try parseMs("1m30s"));
    try std.testing.expectEqual(500, try parseMs("500ms"));
    try std.testing.expectEqual(1500, try parseMs("1.5s"));
    try std.testing.expectEqual(500, try parseMs(".5s"));
    try std.testing.expectEqual(7_200_000, try parseMs("2h"));
    try std.testing.expectEqual(0, try parseMs("0"));
    try std.testing.expectError(error.InvalidDuration, parseMs(""));
    try std.testing.expectError(error.InvalidDuration, parseMs("5"));
    try std.testing.expectError(error.InvalidDuration, parseMs("5x"));
    try std.testing.expectError(error.InvalidDuration, parseMs("s"));
}

test formatMs {
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("5s", formatMs(5000, &buffer));
    try std.testing.expectEqualStrings("1.5s", formatMs(1500, &buffer));
    try std.testing.expectEqualStrings("1.001s", formatMs(1001, &buffer));
    try std.testing.expectEqualStrings("1m30s", formatMs(90_000, &buffer));
    try std.testing.expectEqualStrings("500ms", formatMs(500, &buffer));
    try std.testing.expectEqualStrings("0s", formatMs(0, &buffer));
    try std.testing.expectEqualStrings("1h0m0s", formatMs(3_600_000, &buffer));
}
