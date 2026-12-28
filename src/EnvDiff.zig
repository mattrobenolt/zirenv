//! What an activation changed, stored in `DIRENV_DIFF` so the change can be
//! replayed in both directions.
//!
//! `prev` holds a name only when the variable existed before the activation,
//! with the value it had then. `next` holds every name present after the
//! activation. A name that is in `next` but not `prev` was added by the rc, so
//! reverting deletes it. A name in `prev` but not `next` was removed by the
//! rc, so reverting puts the old value back.
//!
//! `DIRENV_DIFF` is direnv's gzenv: base64url(zlib(JSON)), where JSON is
//! `{"p":{...},"n":{...}}` and both maps carry values. Matching its wire
//! format lets either binary revert an environment the other activated. The
//! binary layout zirenv wrote before this still decodes.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Reader = Io.Reader;
const Writer = Io.Writer;
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;

const stdx = @import("stdx");

const gzenv = @import("gzenv.zig");

const EnvDiff = @This();

/// The old zirenv layout began with a version byte; direnv's gzenv begins with
/// a zlib header, so the first byte tells the two apart. A zlib header's low
/// nibble is always 8 (deflate), never 2.
const legacy_version: u8 = 2;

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

/// The direnv gzenv encoding: base64url(zlib(compact JSON)). Go emits padded
/// base64 and sorts map keys; matching both keeps the value stable and lets
/// direnv's `gzenv.Unmarshal` read it.
pub fn serialize(self: *const EnvDiff, gpa: Allocator) Allocator.Error![]u8 {
    var json: Writer.Allocating = .init(gpa);
    defer json.deinit();
    writeWireJson(gpa, &json.writer, self) catch return error.OutOfMemory;
    return gzenv.encode(gpa, json.written());
}

fn writeWireJson(gpa: Allocator, writer: *Writer, diff: *const EnvDiff) !void {
    try writer.writeAll("{\"p\":");
    try writeWireMap(gpa, writer, &diff.prev);
    try writer.writeAll(",\"n\":");
    try writeWireMap(gpa, writer, &diff.next);
    try writer.writeByte('}');
}

fn writeWireMap(gpa: Allocator, writer: *Writer, env: *const process.Environ.Map) !void {
    const keys = try gpa.alloc([]const u8, env.count());
    defer gpa.free(keys);
    for (env.keys(), 0..) |key, index| keys[index] = key;
    mem.sort([]const u8, keys, {}, sortedLessThan);

    try writer.writeByte('{');
    for (keys, 0..) |key, index| {
        if (index != 0) try writer.writeByte(',');
        try stdx.json.writeString(writer, key);
        try writer.writeByte(':');
        try stdx.json.writeString(writer, env.get(key).?);
    }
    try writer.writeByte('}');
}

fn sortedLessThan(_: void, left: []const u8, right: []const u8) bool {
    return mem.lessThan(u8, left, right);
}

pub const DecodeError = error{InvalidEncoding} || Allocator.Error;

const ReadError = Reader.Error || Allocator.Error || error{ Overflow, InvalidEncoding };

pub fn deserialize(gpa: Allocator, text: []const u8) DecodeError!EnvDiff {
    const trimmed = mem.trim(u8, text, " \t\r\n");
    const blob = (try gzenv.decodeBase64(gpa, trimmed)) orelse return error.InvalidEncoding;
    defer gpa.free(blob);
    if (blob.len > 0 and blob[0] == legacy_version)
        return decodeLegacy(gpa, blob);

    const json = try gzenv.inflate(gpa, blob);
    defer gpa.free(json);
    return decodeGzenvJson(gpa, json);
}

fn decodeGzenvJson(gpa: Allocator, json: []const u8) DecodeError!EnvDiff {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, json, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return error.InvalidEncoding;
    };
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidEncoding,
    };
    var diff: EnvDiff = .init(gpa);
    errdefer diff.deinit();
    try readWireMap(&root, "p", &diff.prev);
    try readWireMap(&root, "n", &diff.next);
    return diff;
}

fn readWireMap(
    root: *const std.json.ObjectMap,
    field: []const u8,
    out: *process.Environ.Map,
) DecodeError!void {
    const value = root.get(field) orelse return;
    switch (value) {
        .null => return,
        .object => |object| {
            for (object.keys(), object.values()) |key, item| {
                if (!process.Environ.Map.validateKeyForPut(key)) return error.InvalidEncoding;
                // Go unmarshals a JSON null into a string as the zero value.
                const text = switch (item) {
                    .string => |string| string,
                    .null => "",
                    else => return error.InvalidEncoding,
                };
                try out.put(key, text);
            }
        },
        else => return error.InvalidEncoding,
    }
}

fn decodeLegacy(gpa: Allocator, blob: []const u8) DecodeError!EnvDiff {
    var reader: Reader = .fixed(blob);
    const found = reader.takeByte() catch return error.InvalidEncoding;
    if (found != legacy_version) return error.InvalidEncoding;

    var diff: EnvDiff = .init(gpa);
    errdefer diff.deinit();
    diff.prev = readEnv(gpa, &reader, .with_values) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidEncoding,
    };
    diff.next = readEnv(gpa, &reader, .names_only) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidEncoding,
    };
    return diff;
}

const Values = enum { with_values, names_only };

fn readEnv(gpa: Allocator, reader: *Reader, values: Values) ReadError!process.Environ.Map {
    var env: process.Environ.Map = .init(gpa);
    errdefer env.deinit();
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
    if (!process.Environ.Map.validateKeyForPut(key)) return error.InvalidEncoding;
    const value_len: usize = @intCast(try reader.takeLeb128(u32));
    switch (values) {
        .with_values => try env.put(key, try reader.take(value_len)),
        .names_only => try env.put(key, ""),
    }
}

/// `DIRENV_CONFIG`, `DIRENV_BASH`, and `DIRENV_IN_ENVRC` describe this process.
/// The rest change on their own, and rewriting them would make every export a
/// diff.
const ignored_table: std.StaticStringMap(void) = .initComptime(.{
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
    try testing.expectEqualStrings("2", decoded.next.get("A").?);
    try testing.expectEqualStrings("y y", decoded.next.get("ADDED").?);
    try testing.expect(decoded.next.get("GONE") == null);
}

test "reads direnv's gzenv encoding" {
    const gpa = testing.allocator;
    // base64url(zlib(`{"p":{"A":"1","GONE":"x"},"n":{"A":"2","ADDED":"y y"}}`))
    const text = "eJyrVipQsqpWclSyUjJU0lFy9_dzBTIrlGp1lPJgEkZACUcXF1cXILtSoVKpthYAYzcNOQ==";
    const decoded: EnvDiff = try deserialize(gpa, text);
    defer {
        var owned = decoded;
        owned.deinit();
    }
    try testing.expectEqualStrings("1", decoded.prev.get("A").?);
    try testing.expectEqualStrings("x", decoded.prev.get("GONE").?);
    try testing.expectEqualStrings("2", decoded.next.get("A").?);
    try testing.expectEqualStrings("y y", decoded.next.get("ADDED").?);
    try testing.expect(decoded.next.get("GONE") == null);
}

test "reads the legacy zirenv encoding" {
    const gpa = testing.allocator;
    // version 2, prev {A: 1}, next names {B}
    const text = "AgEBQQExAQFCAA";
    const decoded: EnvDiff = try deserialize(gpa, text);
    defer {
        var owned = decoded;
        owned.deinit();
    }
    try testing.expectEqualStrings("1", decoded.prev.get("A").?);
    try testing.expect(decoded.next.get("B") != null);
    try testing.expectEqualStrings("", decoded.next.get("B").?);
}

test "gzenv diffs trim whitespace and accept a trailing newline" {
    const gpa = testing.allocator;
    const json = "{\"p\":{\"A\":\"1\"},\"n\":{\"A\":\"2\"}}";
    const encoded = try gzenv.encode(gpa, json);
    defer gpa.free(encoded);
    const padded = try mem.concat(gpa, u8, &.{ "\n", encoded, " \n" });
    defer gpa.free(padded);
    const decoded: EnvDiff = try deserialize(gpa, padded);
    defer {
        var owned = decoded;
        owned.deinit();
    }
    try testing.expectEqualStrings("2", decoded.next.get("A").?);
}

test "garbage does not parse" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidEncoding, EnvDiff.deserialize(gpa, "not base64!!"));
    // "AAAA" decodes to zero bytes; the zlib header is not valid.
    try testing.expectError(error.InvalidEncoding, EnvDiff.deserialize(gpa, "AAAA"));
    try testing.expectError(error.InvalidEncoding, EnvDiff.deserialize(gpa, ""));
}

test "malformed gzenv diffs are rejected safely" {
    const gpa = testing.allocator;
    const cases = [_][]const u8{
        // Valid zlib, but the root is an array, not an object.
        "[]",
        // A map value that is not a string or null.
        "{\"p\":{\"A\":1}}",
        // A key the environment map cannot hold.
        "{\"p\":{\"A=B\":\"1\"}}",
        "{\"p\":{\"\":\"1\"}}",
    };
    for (cases) |json| {
        const encoded = try gzenv.encode(gpa, json);
        defer gpa.free(encoded);
        try testing.expectError(error.InvalidEncoding, EnvDiff.deserialize(gpa, encoded));
    }
}

test "a diff with no changes still encodes as gzenv" {
    const gpa = testing.allocator;
    var empty: EnvDiff = .init(gpa);
    defer empty.deinit();
    const text = try empty.serialize(gpa);
    defer gpa.free(text);
    const decoded: EnvDiff = try deserialize(gpa, text);
    defer {
        var owned = decoded;
        owned.deinit();
    }
    try testing.expect(!decoded.any());
}
