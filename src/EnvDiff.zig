//! What an activation changed, stored in `DIRENV_DIFF` so the change can be
//! replayed in both directions.
//!
//! `prev` holds a name only when the variable existed before the activation,
//! with the value it had then. `next` holds every name present after the
//! activation. A name that is in `next` but not `prev` was added by the rc, so
//! reverting deletes it. A name in `prev` but not `next` was removed by the
//! rc, so reverting puts the old value back.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Reader = Io.Reader;
const Writer = Io.Writer;
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;

const stdx = @import("stdx");

const EnvDiff = @This();

/// The wire format is ours, not direnv's gzenv, but the version byte keeps a
/// stale `DIRENV_DIFF` from parsing as a newer layout.
const wire_version: u8 = 2;

prev: process.Environ.Map,
next: process.Environ.Map,

pub fn init(gpa: Allocator) EnvDiff {
    return .{ .prev = .init(gpa), .next = .init(gpa) };
}

pub fn deinit(self: *EnvDiff) void {
    self.prev.deinit();
    self.next.deinit();
    self.* = undefined;
}

/// Builds the diff between two environments. Both are read-only here, and the
/// result owns its copies of the names and values.
pub fn build(
    gpa: Allocator,
    before: *const process.Environ.Map,
    after: *const process.Environ.Map,
) Allocator.Error!EnvDiff {
    var diff: EnvDiff = .init(gpa);
    for (before.keys(), before.values()) |key, value| {
        if (ignored(key)) continue;
        const now = after.get(key);
        if (now == null or !mem.eql(u8, now.?, value)) {
            try diff.prev.put(key, value);
        }
    }
    for (after.keys(), after.values()) |key, value| {
        if (ignored(key)) continue;
        const then = before.get(key);
        if (then == null or !mem.eql(u8, then.?, value)) {
            try diff.next.put(key, value);
        }
    }
    return diff;
}

pub fn any(self: *const EnvDiff) bool {
    return self.prev.count() > 0 or self.next.count() > 0;
}

/// The environment this diff started from. Deletes what the rc added and puts
/// back what it overwrote, which is what `cd` out of a directory needs.
pub fn revert(
    self: *const EnvDiff,
    gpa: Allocator,
    live: *const process.Environ.Map,
) Allocator.Error!process.Environ.Map {
    var out = try live.clone(gpa);
    for (self.next.keys()) |key| _ = out.swapRemove(key);
    for (self.prev.keys(), self.prev.values()) |key, value| try out.put(key, value);
    return out;
}

/// The environment this diff ends at, used when a cached activation is
/// replayed without running the rc again.
pub fn apply(
    self: *const EnvDiff,
    gpa: Allocator,
    live: *const process.Environ.Map,
) Allocator.Error!process.Environ.Map {
    var out = try live.clone(gpa);
    for (self.prev.keys()) |key| _ = out.swapRemove(key);
    for (self.next.keys(), self.next.values()) |key, value| try out.put(key, value);
    return out;
}

/// Base64url without padding: the value lands in an environment variable that
/// the shell passes around, so no `+/=` and no quoting surprises.
pub fn serialize(self: *const EnvDiff, gpa: Allocator) Allocator.Error![]u8 {
    var allocating: Writer.Allocating = .init(gpa);
    defer allocating.deinit();
    const writer = &allocating.writer;

    writer.writeByte(wire_version) catch return error.OutOfMemory;
    writeEnv(writer, &self.prev, .with_values) catch return error.OutOfMemory;
    writeEnv(writer, &self.next, .names_only) catch return error.OutOfMemory;

    const blob = allocating.written();
    const codec = stdx.base64.url_safe_no_pad;
    const encoded = try gpa.alloc(u8, codec.encodedLen(blob.len));
    _ = codec.encode(encoded, blob);
    return encoded;
}

pub const DecodeError = error{ InvalidEncoding, UnsupportedVersion } || Allocator.Error;

const ReadError = Reader.Error || Allocator.Error || error{Overflow};

pub fn deserialize(gpa: Allocator, text: []const u8) DecodeError!EnvDiff {
    const codec = stdx.base64.url_safe_no_pad;
    const size = codec.decodedLen(text) catch return error.InvalidEncoding;
    const blob = try gpa.alloc(u8, size);
    defer gpa.free(blob);
    _ = codec.decode(blob, text) catch return error.InvalidEncoding;

    var reader: Reader = .fixed(blob);
    const found = reader.takeByte() catch return error.InvalidEncoding;
    if (found != wire_version) return error.UnsupportedVersion;

    var diff: EnvDiff = .init(gpa);
    diff.prev = readEnv(gpa, &reader, .with_values) catch return error.InvalidEncoding;
    diff.next = readEnv(gpa, &reader, .names_only) catch return error.InvalidEncoding;
    return diff;
}

const Values = enum { with_values, names_only };

fn writeEnv(writer: *Writer, env: *const process.Environ.Map, values: Values) Writer.Error!void {
    try writer.writeLeb128(env.count());
    for (env.keys(), env.values()) |key, value| {
        try writer.writeLeb128(key.len);
        try writer.writeAll(key);
        switch (values) {
            .with_values => {
                try writer.writeLeb128(value.len);
                try writer.writeAll(value);
            },
            .names_only => try writer.writeLeb128(@as(u32, 0)),
        }
    }
}

fn readEnv(gpa: Allocator, reader: *Reader, values: Values) ReadError!process.Environ.Map {
    var env: process.Environ.Map = .init(gpa);
    const count = try reader.takeLeb128(u32);
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        try readPair(reader, &env, values);
    }
    return env;
}

fn readPair(reader: *Reader, env: *process.Environ.Map, values: Values) ReadError!void {
    const key_len: usize = @intCast(try reader.takeLeb128(u32));
    const key = try reader.take(key_len);
    const value_len: usize = @intCast(try reader.takeLeb128(u32));
    switch (values) {
        .with_values => try env.put(key, try reader.take(value_len)),
        .names_only => try env.put(key, ""),
    }
}

/// `DIRENV_CONFIG`, `DIRENV_BASH`, and `DIRENV_IN_ENVRC` describe this process.
/// The rest change on their own, and rewriting them would make every export a
/// diff.
const ignored_table = std.StaticStringMap(void).initComptime(.{
    .{ "DIRENV_CONFIG", {} },
    .{ "DIRENV_BASH", {} },
    .{ "DIRENV_IN_ENVRC", {} },
    .{ "DIRENV_EXPORT_FILE", {} },
    .{ "DIRENV_SKIP_LIBS", {} },
    .{ "DIRENV_LOG_FORMAT", {} },
    .{ "DIRENV_LOG_FILTER", {} },
    .{ "COMP_WORDBREAKS", {} },
    .{ "PS1", {} },
    .{ "OLDPWD", {} },
    .{ "PWD", {} },
    .{ "SHELL", {} },
    .{ "SHELLOPTS", {} },
    .{ "SHLVL", {} },
    .{ "_", {} },
});

/// A name whose value says nothing about the directory, or a function export
/// that belongs to one shell and not the other.
pub fn ignored(key: []const u8) bool {
    if (mem.startsWith(u8, key, "__fish")) return true;
    if (mem.startsWith(u8, key, "BASH_FUNC_")) return true;
    return ignored_table.has(key);
}

const testing = std.testing;

fn testEnv(gpa: Allocator, pairs: []const [2][]const u8) !process.Environ.Map {
    var env: process.Environ.Map = .init(gpa);
    for (pairs) |pair| try env.put(pair[0], pair[1]);
    return env;
}

test "an unchanged environment produces no diff" {
    const gpa = testing.allocator;
    var before = try testEnv(gpa, &.{ .{ "A", "1" }, .{ "B", "2" } });
    defer before.deinit();
    var after = try before.clone(gpa);
    defer after.deinit();

    var diff: EnvDiff = try build(gpa, &before, &after);
    defer diff.deinit();
    try testing.expect(!diff.any());
}

test "an added variable reverts to absent" {
    const gpa = testing.allocator;
    var before = try testEnv(gpa, &.{.{ "A", "1" }});
    defer before.deinit();
    var after = try testEnv(gpa, &.{ .{ "A", "1" }, .{ "B", "2" } });
    defer after.deinit();

    var diff: EnvDiff = try build(gpa, &before, &after);
    defer diff.deinit();
    try testing.expectEqualStrings("2", diff.next.get("B").?);
    try testing.expect(diff.prev.get("B") == null);

    var reverted = try diff.revert(gpa, &after);
    defer reverted.deinit();
    try testing.expect(reverted.get("B") == null);
    try testing.expectEqualStrings("1", reverted.get("A").?);
}

test "an overwritten variable reverts to its old value" {
    const gpa = testing.allocator;
    var before = try testEnv(gpa, &.{.{ "PATH", "/usr/bin" }});
    defer before.deinit();
    var after = try testEnv(gpa, &.{.{ "PATH", "/nix/bin:/usr/bin" }});
    defer after.deinit();

    var diff: EnvDiff = try build(gpa, &before, &after);
    defer diff.deinit();
    try testing.expectEqualStrings("/usr/bin", diff.prev.get("PATH").?);
    try testing.expectEqualStrings("/nix/bin:/usr/bin", diff.next.get("PATH").?);

    var reverted = try diff.revert(gpa, &after);
    defer reverted.deinit();
    try testing.expectEqualStrings("/usr/bin", reverted.get("PATH").?);
}

test "a removed variable comes back on revert" {
    const gpa = testing.allocator;
    var before = try testEnv(gpa, &.{ .{ "A", "1" }, .{ "B", "2" } });
    defer before.deinit();
    var after = try testEnv(gpa, &.{.{ "A", "1" }});
    defer after.deinit();

    var diff: EnvDiff = try build(gpa, &before, &after);
    defer diff.deinit();
    var reverted = try diff.revert(gpa, &after);
    defer reverted.deinit();
    try testing.expectEqualStrings("2", reverted.get("B").?);
}

test "ignored names never enter a diff" {
    const gpa = testing.allocator;
    var before = try testEnv(gpa, &.{.{ "PWD", "/a" }});
    defer before.deinit();
    var after = try testEnv(gpa, &.{ .{ "PWD", "/b" }, .{ "SHLVL", "3" } });
    defer after.deinit();

    var diff: EnvDiff = try build(gpa, &before, &after);
    defer diff.deinit();
    try testing.expect(!diff.any());
}

test "serialize round trips" {
    const gpa = testing.allocator;
    var before = try testEnv(gpa, &.{ .{ "A", "1" }, .{ "GONE", "x" } });
    defer before.deinit();
    var after = try testEnv(gpa, &.{ .{ "A", "2" }, .{ "ADDED", "y y" } });
    defer after.deinit();

    const source: EnvDiff = try build(gpa, &before, &after);
    defer {
        var owned = source;
        owned.deinit();
    }
    const text = try source.serialize(gpa);
    defer gpa.free(text);

    const decoded: EnvDiff = try deserialize(gpa, text);
    defer {
        var owned = decoded;
        owned.deinit();
    }
    try testing.expectEqualStrings("1", decoded.prev.get("A").?);
    try testing.expectEqualStrings("x", decoded.prev.get("GONE").?);
    // `next` carries names only: its values are never read.
    try testing.expect(decoded.next.get("A") != null);
    try testing.expect(decoded.next.get("ADDED") != null);
    try testing.expect(decoded.next.get("GONE") == null);
}

test "garbage does not parse" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidEncoding, EnvDiff.deserialize(gpa, "not base64!!"));
    // "AAAA" decodes to zero bytes, which is a version this build does not read.
    try testing.expectError(error.UnsupportedVersion, EnvDiff.deserialize(gpa, "AAAA"));
}
