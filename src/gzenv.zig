//! direnv's gzenv wire format: padded base64url(zlib(compact JSON)).
//!
//! direnv uses one encoding for `DIRENV_DIFF`, `export gzenv`, and the default
//! `dump`. Speaking it lets either binary revert an environment the other
//! activated, and lets `export gzenv`/`dump` cross a process boundary between
//! them. zirenv's older binary `DIRENV_DIFF` layout still decodes in
//! `EnvDiff.zig`, so the base64 helper here accepts padded and unpadded text.

const std = @import("std");
const Io = std.Io;
const Reader = Io.Reader;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const zlib = @import("compress").zlib;
const stdx = @import("stdx");

pub const Error = error{InvalidEncoding} || Allocator.Error;

/// A compressed diff or dump is small. A stream that inflates past this is
/// not one of ours, and capping it keeps a bad environment value from
/// exhausting memory.
pub const max_json: usize = 8 << 20;

/// Compresses JSON the caller already rendered. Go pads base64url; matching
/// the padding keeps direnv's `gzenv.Unmarshal` happy.
pub fn encode(gpa: Allocator, json: []const u8) Allocator.Error![]u8 {
    const target = try gpa.alloc(u8, zlib.encode.maxCompressedLength(json.len));
    defer gpa.free(target);
    const size = zlib.encode.compress(json, target, .{}) catch return error.OutOfMemory;

    const codec = stdx.base64.url_safe;
    const encoded = try gpa.alloc(u8, codec.encodedLen(size));
    _ = codec.encode(encoded, target[0..size]);
    return encoded;
}

/// Decodes trimmed gzenv text into its JSON bytes.
pub fn decode(gpa: Allocator, text: []const u8) Error![]u8 {
    const trimmed = mem.trim(u8, text, " \t\r\n");
    const compressed = (try decodeBase64(gpa, trimmed)) orelse return error.InvalidEncoding;
    defer gpa.free(compressed);
    return inflate(gpa, compressed);
}

/// direnv writes padded base64url, while zirenv's older blobs and watch lists
/// omitted padding. Both spell the same alphabet, so the length picks the
/// codec.
pub fn decodeBase64(gpa: Allocator, text: []const u8) Allocator.Error!?[]u8 {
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

/// Inflates one zlib stream. Unlike Go's reader, `compress` verifies the
/// return code and the ADLER32 trailer before `allocRemaining` succeeds.
pub fn inflate(gpa: Allocator, compressed: []const u8) Error![]u8 {
    var input: Reader = .fixed(compressed);
    var window: zlib.Reader.Buffer = undefined;
    var reader: zlib.Reader = .init(&input, &window, null);
    return reader.reader.allocRemaining(gpa, .limited(max_json)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidEncoding,
    };
}

test "encode and decode round trip with padded base64url" {
    const gpa = testing.allocator;
    const json = "{\"A\":\"1\"}";
    const encoded = try encode(gpa, json);
    defer gpa.free(encoded);
    try testing.expectEqual(@as(usize, 0), encoded.len % 4);
    for (encoded) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '=';
        try testing.expect(ok);
    }

    const decoded = try decode(gpa, encoded);
    defer gpa.free(decoded);
    try testing.expectEqualStrings(json, decoded);
}

test "decode trims surrounding whitespace" {
    const gpa = testing.allocator;
    const encoded = try encode(gpa, "{}");
    defer gpa.free(encoded);
    const padded = try mem.concat(gpa, u8, &.{ " \n", encoded, "\t " });
    defer gpa.free(padded);

    const decoded = try decode(gpa, padded);
    defer gpa.free(decoded);
    try testing.expectEqualStrings("{}", decoded);
}

test "decode accepts the unpadded form" {
    const gpa = testing.allocator;
    // "{}" compresses to a stream whose unpadded base64 has a length of 2 mod
    // 4, which is the shape zirenv's old codec wrote.
    const encoded = try encode(gpa, "{}");
    defer gpa.free(encoded);
    const unpadded = mem.trimEnd(u8, encoded, "=");
    const decoded = try decode(gpa, unpadded);
    defer gpa.free(decoded);
    try testing.expectEqualStrings("{}", decoded);
}

test "garbage is rejected without crashing" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidEncoding, decode(gpa, "not base64!!"));
    try testing.expectError(error.InvalidEncoding, decode(gpa, "AAAA"));
    try testing.expectError(error.InvalidEncoding, decode(gpa, "="));
    try testing.expectError(error.InvalidEncoding, decode(gpa, ""));
}

test "a zlib bomb stops at the size cap" {
    const gpa = testing.allocator;
    const source = try gpa.alloc(u8, max_json + 1);
    defer gpa.free(source);
    @memset(source, 'A');
    const encoded = try encode(gpa, source);
    defer gpa.free(encoded);
    try testing.expectError(error.InvalidEncoding, decode(gpa, encoded));
}
