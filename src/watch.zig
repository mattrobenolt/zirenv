//! Which files decide that an activated directory is out of date.
//!
//! The shell hook compares each watched file's mtime against a stamp file the
//! export writes, so the prompt can answer "is this stale?" with `[[ -nt ]]`
//! and no process. The binary answers the same question with `stat`, so both
//! paths agree about when to reload.
//!
//! Two encodings leave this module. `DIRENV_WATCHES` is direnv's own
//! base64(zlib(JSON array)) blob, because the libraries in `lib/*.sh` decode
//! it: flake-env and nix-direnv both do. `DIRENV_WATCHES_TEXT` is the same
//! list as `+path`/`-path` lines, because the prompt hook reads it with shell
//! builtins and cannot inflate zlib.
//!
//! A line is `+path` when the file existed when the export ran, and `-path`
//! when it did not. That second form is what makes `dotenv` notice a `.env`
//! that appears later, and what lets a directory with no rc stop being
//! re-tested on every prompt.

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Entry = struct {
    path: []const u8,
    existed: bool,
};

/// Parses `DIRENV_WATCHES_TEXT`: `+path`, `-path`, or a bare path left by
/// `watch_file`. A marked entry keeps its mark; a bare one is stat'ed.
pub fn parseText(gpa: Allocator, io: Io, text: []const u8) Allocator.Error![]Entry {
    return (try parseList(gpa, io, text)) orelse try gpa.alloc(Entry, 0);
}

/// Renders the watch list in the form the hook reads from
/// `DIRENV_WATCHES_TEXT`.
pub fn renderText(gpa: Allocator, entries: []const Entry) Allocator.Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    for (entries) |entry| {
        const mark: u8 = if (entry.existed) '+' else '-';
        out.writer.print("{c}{s}\n", .{ mark, entry.path }) catch
            return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

/// Renders direnv's watch blob: base64url(zlib(JSON array)). The field order
/// and the zlib container match Go's encoding, because the decoder on the
/// other side is a shell library that was written against direnv.
pub fn renderBlob(gpa: Allocator, io: Io, entries: []const Entry) Allocator.Error![]u8 {
    var json: Writer.Allocating = .init(gpa);
    defer json.deinit();
    writeWireJson(io, &json.writer, entries) catch return error.OutOfMemory;

    var compressed: Writer.Allocating = try .initCapacity(gpa, 4096);
    defer compressed.deinit();

    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    const compressor = try gpa.create(std.compress.flate.Compress);
    defer gpa.destroy(compressor);
    compressor.* = std.compress.flate.Compress.init(
        &compressed.writer,
        window,
        .zlib,
        .fastest,
    ) catch return error.OutOfMemory;
    compressor.writer.writeAll(json.written()) catch return error.OutOfMemory;
    compressor.finish() catch return error.OutOfMemory;

    const codec = stdx.base64.url_safe;
    const encoded = try gpa.alloc(u8, codec.encodedLen(compressed.written().len));
    _ = codec.encode(encoded, compressed.written());
    return encoded;
}

const Wire = struct {
    path: []const u8,
    modtime: i64 = 0,
    exists: bool = false,
};

fn writeWireJson(io: Io, writer: *Writer, entries: []const Entry) Writer.Error!void {
    try writer.writeByte('[');
    for (entries, 0..) |entry, index| {
        if (index != 0) try writer.writeByte(',');
        const stat = Io.Dir.cwd().statFile(io, entry.path, .{}) catch null;
        const modtime: i64 = if (stat) |found|
            @intCast(@divTrunc(found.mtime.nanoseconds, std.time.ns_per_s))
        else
            0;
        try writer.writeAll("{\"path\":\"");
        try writeJsonString(writer, entry.path);
        try writer.print("\",\"modtime\":{d},\"exists\":{}}}", .{ modtime, stat != null });
    }
    try writer.writeByte(']');
}

fn writeJsonString(writer: *Writer, text: []const u8) Writer.Error!void {
    for (text) |byte| switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        else => if (byte < 0x20) {
            try writer.print("\\u{x:0>4}", .{byte});
        } else try writer.writeByte(byte),
    };
}

pub const BlobError = Allocator.Error || error{ NotBlob, InvalidBlob };

/// Reads an inherited `DIRENV_WATCHES`. Returns null when the value is not a
/// format this build can read: a compressed blob that fails to inflate, or a
/// path list that contains what looks like a blob path. The caller warns and
/// rebuilds instead of inventing a file name from another tool's encoding.
pub fn parseInherited(gpa: Allocator, io: Io, text: []const u8) Allocator.Error!?[]Entry {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) {
        const none = try gpa.alloc(Entry, 0);
        return none;
    }
    if (looksLikeBlob(trimmed)) {
        return decodeBlob(gpa, trimmed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotBlob, error.InvalidBlob => null,
        };
    }
    return parseList(gpa, io, trimmed);
}

/// Every zlib stream starts with 0x78, whose first base64 digit is `e`, and
/// direnv writes the blob as one line. A path list cannot start that way and
/// still consist only of base64url bytes.
fn looksLikeBlob(text: []const u8) bool {
    if (text.len < 32) return false;
    if (text[0] != 'e') return false;
    for (text) |byte| {
        const allowed = std.ascii.isAlphanumeric(byte) or
            byte == '-' or byte == '_' or byte == '=';
        if (!allowed) return false;
    }
    return true;
}

pub fn decodeBlob(gpa: Allocator, text: []const u8) BlobError![]Entry {
    const compressed = (try decodeBase64(gpa, text)) orelse return error.NotBlob;
    defer gpa.free(compressed);

    // The limit is the same one a dump uses. A watch list that inflates past
    // it is not one of ours.
    var input: Io.Reader = .fixed(compressed);
    var inflate: std.compress.flate.Decompress = .init(&input, .zlib, &.{});
    const json = inflate.reader.allocRemaining(gpa, .limited(4 << 20)) catch
        return error.InvalidBlob;
    defer gpa.free(json);

    const parsed = std.json.parseFromSlice(
        []Wire,
        gpa,
        json,
        .{ .ignore_unknown_fields = true },
    ) catch return error.InvalidBlob;
    defer parsed.deinit();

    var entries: std.ArrayList(Entry) = .empty;
    errdefer entries.deinit(gpa);
    for (parsed.value) |wire| {
        try entries.append(gpa, .{
            .path = try gpa.dupe(u8, wire.path),
            .existed = wire.exists,
        });
    }
    return entries.toOwnedSlice(gpa);
}

fn decodeBase64(gpa: Allocator, text: []const u8) Allocator.Error!?[]u8 {
    if (text.len % 4 == 0) return decodeCodec(gpa, stdx.base64.url_safe, text);
    return decodeCodec(gpa, stdx.base64.url_safe_no_pad, text);
}

fn decodeCodec(
    gpa: Allocator,
    comptime codec: anytype,
    text: []const u8,
) Allocator.Error!?[]u8 {
    const size = codec.decodedLen(text) catch return null;
    const out = try gpa.alloc(u8, size);
    _ = codec.decode(out, text) catch {
        gpa.free(out);
        return null;
    };
    return out;
}

/// A `+path`/`-path` or bare path per line. Null means one of the paths is a
/// compressed blob that a previous build recorded as a file: the basename is
/// long, base64url, and does not exist. Treating that as a path would watch a
/// name that can never change.
fn parseList(gpa: Allocator, io: Io, text: []const u8) Allocator.Error!?[]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    errdefer entries.deinit(gpa);

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const marked: ?bool = switch (line[0]) {
            '+' => true,
            '-' => false,
            else => null,
        };
        const path = if (marked != null) line[1..] else line;
        if (path.len == 0) continue;
        if (isForeignBlobPath(io, path)) {
            entries.deinit(gpa);
            return null;
        }
        const existed = marked orelse exists(io, path);
        try entries.append(gpa, .{ .path = path, .existed = existed });
    }
    const list = try entries.toOwnedSlice(gpa);
    return list;
}

fn isForeignBlobPath(io: Io, path: []const u8) bool {
    const base = Io.Dir.path.basename(path);
    if (base.len < 64) return false;
    var upper = false;
    for (base) |byte| {
        if (std.ascii.isUpper(byte)) upper = true;
        const allowed = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_';
        if (!allowed) return false;
    }
    // A hash in the allow directory is all lowercase and a real file; a blob
    // recorded as a relative path never exists.
    if (!upper) return false;
    return !exists(io, path);
}

fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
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
    const entries = try parseText(gpa, testing.io, "+/a\n-/b\n\njunk\n");
    defer gpa.free(entries);
    try testing.expectEqual(@as(usize, 3), entries.len);
    try testing.expectEqualStrings("/a", entries[0].path);
    try testing.expect(entries[0].existed);
    try testing.expectEqualStrings("/b", entries[1].path);
    try testing.expect(!entries[1].existed);
    try testing.expectEqualStrings("junk", entries[2].path);
}

test "renderText round trips" {
    const gpa = testing.allocator;
    const entries = [_]Entry{
        .{ .path = "/a", .existed = true },
        .{ .path = "/b", .existed = false },
    };
    const text = try renderText(gpa, &entries);
    defer gpa.free(text);
    try testing.expectEqualStrings("+/a\n-/b\n", text);

    const parsed = try parseText(gpa, testing.io, text);
    defer gpa.free(parsed);
    try testing.expectEqual(@as(usize, 2), parsed.len);
    try testing.expectEqualStrings("/a", parsed[0].path);
    try testing.expect(parsed[0].existed);
}

test "a blob from direnv decodes with its paths and existence" {
    const gpa = testing.allocator;
    // Captured from direnv 2.38.2: one existing file, one missing file.
    const blob =
        "eJys0Etu8zAMBOC7aB1E1MOknHv8qx9dUCKNuLBjQ1KTPtC7d5lmU6BAD0DON_P_w-zcz-Zk7F7nK3e1fd3te73" ++
        "ZvW7P9qiXay3mYNZN-ryqOTkakdIwBjwYfZ1bb-bU64t-Hu6v_jWtza7cuz0uW-HFtjNXtTJXvVwtL8t2s6whgN" ++
        "M4AaSJJVNkDLFwKhQhQ2QaguOxJJ98VC-JSQLjUEjigOmvUaKXN5vJl0AjRSdZHKAMEyYhVGBIqJhj8oyQC7OMa" ++
        "UQEcqJBvGeHEuC7Ce6UiZf2YHnYmH_b5OE6_5j59DUAQiuY_w==";
    const entries = try decodeBlob(gpa, blob);
    defer {
        for (entries) |entry| gpa.free(entry.path);
        gpa.free(entries);
    }
    try testing.expectEqual(@as(usize, 5), entries.len);
    try testing.expectEqualStrings("/tmp/zrw/proj/a", entries[3].path);
    try testing.expect(entries[3].existed);
    try testing.expectEqualStrings("/tmp/zrw/proj/b", entries[4].path);
    try testing.expect(!entries[4].existed);
}

test "our blob round trips through direnv's reader" {
    const gpa = testing.allocator;
    const entries = [_]Entry{
        .{ .path = "/", .existed = true },
        .{ .path = "/zirenv-no-such-watch", .existed = false },
    };
    const blob = try renderBlob(gpa, testing.io, &entries);
    defer gpa.free(blob);

    const parsed = try decodeBlob(gpa, blob);
    defer {
        for (parsed) |entry| gpa.free(entry.path);
        gpa.free(parsed);
    }
    try testing.expectEqual(@as(usize, 2), parsed.len);
    try testing.expectEqualStrings("/", parsed[0].path);
    try testing.expect(parsed[0].existed);
    try testing.expectEqualStrings("/zirenv-no-such-watch", parsed[1].path);
    try testing.expect(!parsed[1].existed);
}

test "a foreign blob is not read as a path list" {
    const gpa = testing.allocator;
    // Valid base64 that is not a zlib stream.
    const entries = try parseInherited(gpa, testing.io, "eJy" ++
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA");
    try testing.expect(entries == null);
}

test "an old zirenv blob-as-path is rejected" {
    const gpa = testing.allocator;
    const corrupt = "-/private/tmp/proj/eJy" ++
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    const entries = try parseInherited(gpa, testing.io, corrupt);
    try testing.expect(entries == null);
}
