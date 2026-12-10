//! Reads the `.env` format that `dotenv` and `dotenv_if_exists` load.
//!
//! The format has no specification, so this follows the canonical parser the
//! way direnv does: `KEY=VALUE`, an optional `export`, `#` comments, single
//! quotes left alone, double quotes unescaped and expanded, and multi-line
//! values when a quote is left open.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const process = std.process;
const Allocator = mem.Allocator;
const Io = std.Io;

const testing = std.testing;

pub const Error = error{ InvalidLine, UnclosedValue } || Allocator.Error;

const Kind = enum { plain, double, single };

const Value = struct { kind: Kind, inner: []const u8 };

const Pending = struct {
    key: []const u8,
    quote: u8,
    body: std.ArrayList(u8),

    fn feed(
        self: *Pending,
        gpa: Allocator,
        line: []const u8,
        env: *process.Environ.Map,
    ) Error!?void {
        try self.body.append(gpa, '\n');
        try self.body.appendSlice(gpa, line);
        const trimmed = mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[trimmed.len - 1] != self.quote) return null;
        const full = self.body.items;
        const close = mem.findScalarLast(u8, full, self.quote) orelse full.len;
        const kind: Kind = if (self.quote == '"') .double else .single;
        try commit(gpa, self.key, full[0..close], kind, env);
        self.body.deinit(gpa);
        return {};
    }
};

pub fn parse(gpa: Allocator, text: []const u8) Error!process.Environ.Map {
    var env: process.Environ.Map = .init(gpa);
    errdefer env.deinit();

    var pending: ?Pending = null;
    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = mem.trimEnd(u8, raw, "\r");
        if (pending) |*value| {
            if (try value.feed(gpa, line, &env) != null) pending = null;
            continue;
        }
        if (try startMultiline(gpa, line)) |value| {
            pending = value;
            continue;
        }
        try parseLine(gpa, line, &env);
    }
    if (pending != null) return error.UnclosedValue;
    return env;
}

fn startMultiline(gpa: Allocator, line: []const u8) Error!?Pending {
    const trimmed = mem.trimStart(u8, line, " \t");
    if (trimmed.len > 0 and trimmed[0] == '#') return null;
    const sep = mem.findAny(u8, line, "=:") orelse return null;
    if (sep == 0 or sep + 1 >= line.len) return null;
    const after = mem.trimStart(u8, line[sep + 1 ..], " \t");
    if (after.len == 0) return null;
    if ((after[0] != '"' and after[0] != '\'') or !unclosed(after)) return null;

    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(gpa, after[1..]);
    return .{
        .key = mem.trim(u8, line[0..sep], " \t"),
        .quote = after[0],
        .body = body,
    };
}

fn unclosed(value: []const u8) bool {
    const quote = value[0];
    var index: usize = 1;
    while (index < value.len) : (index += 1) {
        if (value[index] == '\\' and index + 1 < value.len and value[index + 1] == quote) {
            index += 1;
            continue;
        }
        if (value[index] == quote) return false;
    }
    return true;
}

fn parseLine(gpa: Allocator, raw: []const u8, env: *process.Environ.Map) Error!void {
    const line = mem.trim(u8, raw, " \t");
    if (line.len == 0 or line[0] == '#') return;

    const body = if (mem.startsWith(u8, line, "export ")) line["export ".len..] else line;
    const sep = mem.findAny(u8, body, "=:") orelse return error.InvalidLine;
    const key = mem.trim(u8, body[0..sep], " \t");
    if (key.len == 0) return error.InvalidLine;

    const value = try classify(mem.trim(u8, body[sep + 1 ..], " \t"));
    try commit(gpa, key, value.inner, value.kind, env);
}

fn classify(value: []const u8) Error!Value {
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
        return .{ .kind = .double, .inner = value[1 .. value.len - 1] };
    }
    if (value.len >= 2 and value[0] == '\'' and value[value.len - 1] == '\'') {
        return .{ .kind = .single, .inner = value[1 .. value.len - 1] };
    }
    if (value.len > 0 and (value[0] == '"' or value[0] == '\'')) {
        return error.UnclosedValue;
    }
    const cut = mem.findScalar(u8, value, '#') orelse value.len;
    return .{ .kind = .plain, .inner = mem.trimEnd(u8, value[0..cut], " \t") };
}

fn commit(
    gpa: Allocator,
    key: []const u8,
    inner: []const u8,
    kind: Kind,
    env: *process.Environ.Map,
) Error!void {
    const value = switch (kind) {
        .single => try gpa.dupe(u8, inner),
        .double => blk: {
            const unescaped = try unescape(gpa, inner);
            defer gpa.free(unescaped);
            break :blk try expand(gpa, unescaped, env);
        },
        .plain => try expand(gpa, inner, env),
    };
    defer gpa.free(value);
    try env.put(key, value);
}

fn put(out: *Io.Writer.Allocating, byte: u8) Allocator.Error!void {
    out.writer.writeByte(byte) catch return error.OutOfMemory;
}

fn putAll(out: *Io.Writer.Allocating, bytes: []const u8) Allocator.Error!void {
    out.writer.writeAll(bytes) catch return error.OutOfMemory;
}

/// `\n` and `\r` become their bytes, and a backslash before anything but `$`
/// disappears. `\$` is left for the expansion pass, which turns it back into a
/// literal dollar.
fn unescape(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        if (text[index] != '\\' or index + 1 == text.len) {
            try put(&out, text[index]);
            continue;
        }
        const next = text[index + 1];
        switch (next) {
            'n' => try put(&out, '\n'),
            'r' => try put(&out, '\r'),
            '$' => {
                try putAll(&out, "\\$");
            },
            else => try put(&out, next),
        }
        index += 1;
    }
    return out.toOwnedSlice();
}

/// `$NAME`, `${NAME}`, and `${NAME:-fallback}`. A backslash before the dollar
/// keeps it literal.
fn expand(
    gpa: Allocator,
    text: []const u8,
    env: *const process.Environ.Map,
) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte == '\\' and index + 1 < text.len and text[index + 1] == '$') {
            try put(&out, '$');
            index += 2;
            continue;
        }
        if (byte != '$') {
            try put(&out, byte);
            index += 1;
            continue;
        }
        const end = nameEnd(text, index + 1);
        if (end == index + 1) {
            try put(&out, '$');
            index += 1;
            continue;
        }
        try putAll(&out, resolve(text[index + 1 .. end], env));
        index = end;
    }
    return out.toOwnedSlice();
}

fn nameEnd(text: []const u8, start: usize) usize {
    if (start < text.len and text[start] == '{') {
        const close = mem.findScalarPos(u8, text, start, '}') orelse return start;
        return close + 1;
    }
    var index = start;
    while (index < text.len and (std.ascii.isAlphanumeric(text[index]) or text[index] == '_')) {
        index += 1;
    }
    return index;
}

fn resolve(token: []const u8, env: *const process.Environ.Map) []const u8 {
    const braced = token.len > 0 and token[0] == '{';
    const body = if (braced and token.len >= 2) token[1 .. token.len - 1] else token;
    if (mem.find(u8, body, ":-")) |sep| {
        const name = body[0..sep];
        const fallback = body[sep + 2 ..];
        const found = env.get(name) orelse "";
        return if (found.len > 0) found else fallback;
    }
    return env.get(body) orelse "";
}

test "plain assignments" {
    const gpa = testing.allocator;
    var env = try parse(gpa, "A=1\nB=two\n");
    defer env.deinit();
    try testing.expectEqualStrings("1", env.get("A").?);
    try testing.expectEqualStrings("two", env.get("B").?);
}

test "export prefix and comments" {
    const gpa = testing.allocator;
    var env = try parse(gpa, "# note\nexport A=1 # trailing\n\nB=2\n");
    defer env.deinit();
    try testing.expectEqualStrings("1", env.get("A").?);
    try testing.expectEqualStrings("2", env.get("B").?);
}

test "single quotes are literal" {
    const gpa = testing.allocator;
    var env = try parse(gpa, "A='$HOME x'\n");
    defer env.deinit();
    try testing.expectEqualStrings("$HOME x", env.get("A").?);
}

test "double quotes unescape and expand" {
    const gpa = testing.allocator;
    var env = try parse(gpa, "A=1\nB=\"x\\ny $A\"\n");
    defer env.deinit();
    try testing.expectEqualStrings("x\ny 1", env.get("B").?);
}

test "fallback expansion" {
    const gpa = testing.allocator;
    var env = try parse(gpa, "A=${MISSING:-default}\n");
    defer env.deinit();
    try testing.expectEqualStrings("default", env.get("A").?);
}

test "multiline quoted values" {
    const gpa = testing.allocator;
    var env = try parse(gpa, "A=\"one\ntwo\"\nB=2\n");
    defer env.deinit();
    try testing.expectEqualStrings("one\ntwo", env.get("A").?);
    try testing.expectEqualStrings("2", env.get("B").?);
}
