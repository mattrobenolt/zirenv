//! The watch blob's zlib codec, at the size zirenv produces and at a size
//! where a codec can stretch, against std's flate. `src/watch.zig` uses
//! baskingspot/compress; these numbers are how we know whether that was a
//! swap or an improvement.

const testingx = @import("testingx");
const std = @import("std");
const Io = std.Io;
const zlib = @import("compress").zlib;

const std_flate = std.compress.flate;

const small_len = 1 << 10;
const large_len = 1 << 16;

var source: [large_len]u8 = undefined;
var compressed: [1 << 18]u8 = undefined;
var plain: [large_len]u8 = undefined;
var window: [std_flate.max_window_len]u8 = undefined;

/// Deterministic input: letters compress like the JSON the blob carries.
fn fill(len: usize) []u8 {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    for (source[0..len]) |*byte| byte.* = 'a' + random.uintLessThan(u8, 26);
    return source[0..len];
}

fn compressZlib(b: *testingx.B, len: usize) !void {
    const input = fill(len);
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(input);
        sink +%= zlib.encode.compress(hidden, &compressed, .{}) catch 0;
    }
}

fn compressStd(b: *testingx.B, len: usize) !void {
    const input = fill(len);
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(input);
        var out: Io.Writer = .fixed(&compressed);
        var c = std_flate.Compress.init(&out, &window, .zlib, .fastest) catch
            return error.InitFailed;
        c.writer.writeAll(hidden) catch return error.WriteFailed;
        c.finish() catch return error.WriteFailed;
        sink +%= out.end;
    }
}

/// One stream, compressed by the codec under test; both decoders read zlib.
fn streamFor(len: usize) []u8 {
    const input = fill(len);
    const size = zlib.encode.compress(input, &compressed, .{}) catch 0;
    return compressed[0..size];
}

fn decompressZlib(b: *testingx.B, len: usize) !void {
    const stream = streamFor(len);
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(stream);
        sink +%= zlib.decode.decompress(hidden, &plain, null) catch 0;
    }
}

fn decompressStd(b: *testingx.B, len: usize) !void {
    const stream = streamFor(len);
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const hidden = b.blackBox(stream);
        var input: Io.Reader = .fixed(hidden);
        var d: std_flate.Decompress = .init(&input, .zlib, &window);
        d.reader.readSliceAll(plain[0..len]) catch return error.ReadFailed;
        sink +%= len;
    }
}

pub fn benchmarkCompressSmallZlib(b: *testingx.B) !void {
    return compressZlib(b, small_len);
}

pub fn benchmarkCompressSmallStd(b: *testingx.B) !void {
    return compressStd(b, small_len);
}

pub fn benchmarkCompressLargeZlib(b: *testingx.B) !void {
    return compressZlib(b, large_len);
}

pub fn benchmarkCompressLargeStd(b: *testingx.B) !void {
    return compressStd(b, large_len);
}

pub fn benchmarkDecompressSmallZlib(b: *testingx.B) !void {
    return decompressZlib(b, small_len);
}

pub fn benchmarkDecompressSmallStd(b: *testingx.B) !void {
    return decompressStd(b, small_len);
}

pub fn benchmarkDecompressLargeZlib(b: *testingx.B) !void {
    return decompressZlib(b, large_len);
}

pub fn benchmarkDecompressLargeStd(b: *testingx.B) !void {
    return decompressStd(b, large_len);
}
