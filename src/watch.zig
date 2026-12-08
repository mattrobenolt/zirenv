//! Which files decide that an activated directory is out of date.
//!
//! The shell hook compares each watched file's mtime against a stamp file the
//! export writes, so the prompt can answer "is this stale?" with `[[ -nt ]]`
//! and no process. The binary answers the same question with `stat`, so both
//! paths agree about when to reload.
//!
//! A line is `+path` when the file existed when the export ran, and `-path`
//! when it did not. That second form is what makes `dotenv` notice a `.env`
//! that appears later, and what lets a directory with no rc stop being
//! re-tested on every prompt.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Entry = struct {
    path: []const u8,
    existed: bool,
};

pub fn parse(gpa: Allocator, text: []const u8) Allocator.Error![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len < 2) continue;
        const existed = switch (line[0]) {
            '+' => true,
            '-' => false,
            else => continue,
        };
        try entries.append(gpa, .{ .path = line[1..], .existed = existed });
    }
    return entries.toOwnedSlice(gpa);
}

/// Renders the watch list in the form the hook reads from `DIRENV_WATCHES`.
pub fn render(gpa: Allocator, entries: []const Entry) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    for (entries) |entry| {
        const mark: u8 = if (entry.existed) '+' else '-';
        out.writer.print("{c}{s}\n", .{ mark, entry.path }) catch
            return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

/// True when any watched file changed since the stamp was written. A file that
/// was expected to exist and does not, or the reverse, is also a change.
pub fn stale(io: Io, entries: []const Entry, stamp_mtime: Io.Timestamp) bool {
    for (entries) |entry| {
        const stat = Io.Dir.cwd().statFile(io, entry.path, .{}) catch {
            if (entry.existed) return true;
            continue;
        };
        if (!entry.existed) return true;
        if (stat.mtime.nanoseconds > stamp_mtime.nanoseconds) return true;
    }
    return false;
}

pub fn stampTime(io: Io, stamp_path: []const u8) ?Io.Timestamp {
    const stat = Io.Dir.cwd().statFile(io, stamp_path, .{}) catch return null;
    return stat.mtime;
}

/// Creates the stamp file. Its mtime is the moment the activation finished, so
/// every file written before it is considered seen.
pub fn writeStamp(
    gpa: Allocator,
    io: Io,
    cache_dir: []const u8,
    key: []const u8,
) Allocator.Error![]const u8 {
    var hasher: Sha256 = .init(.{});
    hasher.update(key);
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    const name = std.fmt.bytesToHex(digest, .lower);

    const dir = try Io.Dir.path.join(gpa, &.{ cache_dir, "stamp" });
    Io.Dir.cwd().createDirPath(io, dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.OutOfMemory, // the caller only reports allocation
    };
    const path = try Io.Dir.path.join(gpa, &.{ dir, &name });
    const file = Io.Dir.cwd().createFile(io, path, .{}) catch return path;
    file.close(io);
    // Truncating an already-empty file is not a change, so the mtime would
    // stay at the first activation's. Every reload would then look stale.
    Io.Dir.cwd().setTimestampsNow(io, path, .{}) catch |err| switch (err) {
        // The stamp is optional: a failure means every watch looks stale, and
        // the next activation writes another one.
        else => std.log.debug("stamp timestamps: {s}", .{@errorName(err)}),
    };
    return path;
}

const testing = std.testing;

test "parse reads both forms" {
    const gpa = testing.allocator;
    const entries = try parse(gpa, "+/a\n-/b\n\njunk\n");
    defer gpa.free(entries);
    try testing.expectEqual(@as(usize, 2), entries.len);
    try testing.expectEqualStrings("/a", entries[0].path);
    try testing.expect(entries[0].existed);
    try testing.expectEqualStrings("/b", entries[1].path);
    try testing.expect(!entries[1].existed);
}

test "render round trips" {
    const gpa = testing.allocator;
    const entries = [_]Entry{
        .{ .path = "/a", .existed = true },
        .{ .path = "/b", .existed = false },
    };
    const text = try render(gpa, &entries);
    defer gpa.free(text);
    try testing.expectEqualStrings("+/a\n-/b\n", text);

    const parsed = try parse(gpa, text);
    defer gpa.free(parsed);
    try testing.expectEqual(@as(usize, 2), parsed.len);
    try testing.expectEqualStrings("/a", parsed[0].path);
    try testing.expect(parsed[0].existed);
}
