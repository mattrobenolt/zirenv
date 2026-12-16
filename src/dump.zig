//! Reads the environment dumps `apply_dump` is given.
//!
//! `direnv dump` defaults to gzenv, and that is what upstream `apply_dump`
//! reads. zirenv's older dumps were bash's `declare -x` block, `direnv dump
//! bash` and `direnv export bash` write `export`/`unset` statements, and fish
//! writes `set` statements. A file from any of them can be applied, so this
//! module recognizes each and returns the environment map; `main.zig` diffs
//! it against the live process environment the way direnv does.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;
const testing = std.testing;

const declare = @import("declare.zig");
const gzenv = @import("gzenv.zig");

pub const Error = error{Malformed} || Allocator.Error;

pub fn parse(gpa: Allocator, text: []const u8) Error!process.Environ.Map {
    const trimmed = mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return error.Malformed;
    if (mem.startsWith(u8, trimmed, "declare -x ")) return declare.parse(gpa, trimmed);
    if (mem.startsWith(u8, trimmed, "export ") or mem.startsWith(u8, trimmed, "unset ")) {
        return parsePosix(gpa, trimmed);
    }
    if (mem.startsWith(u8, trimmed, "set ")) return parseFish(gpa, trimmed);
    if (trimmed[0] == '{') return parseJson(gpa, trimmed);
    return parseGzenv(gpa, trimmed);
}

fn parseGzenv(gpa: Allocator, text: []const u8) Error!process.Environ.Map {
    const json = gzenv.decode(gpa, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidEncoding => return error.Malformed,
    };
    defer gpa.free(json);
    return parseJson(gpa, json);
}

fn parseJson(gpa: Allocator, json: []const u8) Error!process.Environ.Map {
    const parsed = std.json.parseFromSlice(
        std.json.Value,
        gpa,
        json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Malformed,
    };
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.Malformed,
    };
    var env: process.Environ.Map = .init(gpa);
    errdefer env.deinit();
    for (root.keys(), root.values()) |key, value| {
        if (!process.Environ.Map.validateKeyForPut(key)) return error.Malformed;
        // Go's map[string]string decode turns a JSON null into an empty value.
        const text = switch (value) {
            .string => |string| string,
            .null => "",
            else => return error.Malformed,
        };
        try env.put(key, text);
    }
    return env;
}

const Cursor = struct {
    text: []const u8,
    at: usize = 0,

    fn eof(self: *const Cursor) bool {
        return self.at >= self.text.len;
    }

    fn peek(self: *const Cursor) ?u8 {
        if (self.at >= self.text.len) return null;
        return self.text[self.at];
    }

    fn next(self: *Cursor) ?u8 {
        const byte = self.peek() orelse return null;
        self.at += 1;
        return byte;
    }

    fn skipSpaces(self: *Cursor) void {
        while (self.peek()) |byte| {
            if (byte != ' ' and byte != '\t' and byte != '\r') return;
            self.at += 1;
        }
    }

    fn skipSeparators(self: *Cursor) void {
        while (self.peek()) |byte| {
            if (byte != ' ' and byte != '\t' and byte != '\r' and byte != '\n' and byte != ';')
                return;
            self.at += 1;
        }
    }
};

fn isWordBreak(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\r', '\n', ';' => true,
        else => false,
    };
}

fn putValid(env: *process.Environ.Map, key: []const u8, value: []const u8) Error!void {
    if (!process.Environ.Map.validateKeyForPut(key)) return error.Malformed;
    try env.put(key, value);
}

fn keyword(cursor: *Cursor) Error![]const u8 {
    const start = cursor.at;
    while (cursor.peek()) |byte| {
        if (!std.ascii.isAlphabetic(byte)) break;
        cursor.at += 1;
    }
    if (cursor.at == start) return error.Malformed;
    return cursor.text[start..cursor.at];
}

fn parsePosix(gpa: Allocator, text: []const u8) Error!process.Environ.Map {
    var cursor: Cursor = .{ .text = text };
    var env: process.Environ.Map = .init(gpa);
    errdefer env.deinit();
    var key: std.ArrayList(u8) = .empty;
    defer key.deinit(gpa);
    var value: std.ArrayList(u8) = .empty;
    defer value.deinit(gpa);

    while (true) {
        cursor.skipSeparators();
        if (cursor.eof()) break;
        const command = try keyword(&cursor);
        if (mem.eql(u8, command, "export")) {
            cursor.skipSpaces();
            if (!try parsePosixWord(gpa, &cursor, true, &key)) return error.Malformed;
            if (cursor.next() != @as(?u8, '=')) return error.Malformed;
            _ = try parsePosixWord(gpa, &cursor, false, &value);
            try putValid(&env, key.items, value.items);
        } else if (mem.eql(u8, command, "unset")) {
            cursor.skipSpaces();
            if (!try parsePosixWord(gpa, &cursor, true, &key)) return error.Malformed;
            if (!process.Environ.Map.validateKeyForPut(key.items)) return error.Malformed;
            _ = env.swapRemove(key.items);
        } else return error.Malformed;
        cursor.skipSpaces();
        if (cursor.peek() == @as(?u8, ';')) _ = cursor.next();
    }
    return env;
}

fn parsePosixWord(
    gpa: Allocator,
    cursor: *Cursor,
    stop_at_equals: bool,
    out: *std.ArrayList(u8),
) Error!bool {
    out.clearRetainingCapacity();
    var consumed = false;
    while (cursor.peek()) |byte| {
        if (isWordBreak(byte)) break;
        if (stop_at_equals and byte == '=') break;
        consumed = true;
        cursor.at += 1;
        switch (byte) {
            '\'' => try parseSingleQuoted(gpa, cursor, out),
            '"' => try parseDoubleQuoted(gpa, cursor, out),
            '$' => {
                if (cursor.peek() == @as(?u8, '\'')) {
                    cursor.at += 1;
                    try parseAnsiQuoted(gpa, cursor, out);
                } else {
                    try out.append(gpa, '$');
                }
            },
            '\\' => {
                const escaped = cursor.next() orelse return error.Malformed;
                try out.append(gpa, escaped);
            },
            else => try out.append(gpa, byte),
        }
    }
    return consumed;
}

fn parseSingleQuoted(gpa: Allocator, cursor: *Cursor, out: *std.ArrayList(u8)) Error!void {
    while (cursor.next()) |byte| {
        if (byte == '\'') return;
        try out.append(gpa, byte);
    }
    return error.Malformed;
}

fn parseDoubleQuoted(gpa: Allocator, cursor: *Cursor, out: *std.ArrayList(u8)) Error!void {
    while (cursor.next()) |byte| {
        switch (byte) {
            '"' => return,
            '\\' => {
                const escaped = cursor.next() orelse return error.Malformed;
                switch (escaped) {
                    '$', '`', '"', '\\', '\n' => try out.append(gpa, escaped),
                    else => {
                        try out.append(gpa, '\\');
                        try out.append(gpa, escaped);
                    },
                }
            },
            else => try out.append(gpa, byte),
        }
    }
    return error.Malformed;
}

fn parseAnsiQuoted(gpa: Allocator, cursor: *Cursor, out: *std.ArrayList(u8)) Error!void {
    while (cursor.next()) |byte| {
        if (byte == '\'') return;
        if (byte != '\\') {
            try out.append(gpa, byte);
            continue;
        }
        const escaped = cursor.next() orelse return error.Malformed;
        switch (escaped) {
            'a' => try out.append(gpa, 0x07),
            'b' => try out.append(gpa, 0x08),
            'e', 'E' => try out.append(gpa, 0x1b),
            'f' => try out.append(gpa, 0x0c),
            'n' => try out.append(gpa, '\n'),
            'r' => try out.append(gpa, '\r'),
            't' => try out.append(gpa, '\t'),
            'v' => try out.append(gpa, 0x0b),
            '\\', '\'', '"', '?' => try out.append(gpa, escaped),
            'x' => try appendHexEscape(gpa, cursor, out, 2, 'x'),
            '0'...'7' => try appendOctalEscape(gpa, cursor, out, escaped),
            else => try out.append(gpa, escaped),
        }
    }
    return error.Malformed;
}

fn appendHexEscape(
    gpa: Allocator,
    cursor: *Cursor,
    out: *std.ArrayList(u8),
    comptime max_digits: u8,
    fallback: u8,
) Error!void {
    var value: u16 = 0;
    var digits: u8 = 0;
    while (digits < max_digits) : (digits += 1) {
        const next = cursor.peek() orelse break;
        const digit = std.fmt.charToDigit(next, 16) catch break;
        cursor.at += 1;
        value = value * 16 + digit;
    }
    if (digits == 0) {
        try out.append(gpa, fallback);
        return;
    }
    try out.append(gpa, @intCast(value & 0xff));
}

fn appendOctalEscape(
    gpa: Allocator,
    cursor: *Cursor,
    out: *std.ArrayList(u8),
    first: u8,
) Error!void {
    var value: u16 = first - '0';
    var digits: u8 = 1;
    while (digits < 3) : (digits += 1) {
        const next = cursor.peek() orelse break;
        if (next < '0' or next > '7') break;
        cursor.at += 1;
        value = value * 8 + (next - '0');
    }
    if (value > 0xff) return error.Malformed;
    try out.append(gpa, @intCast(value));
}

fn parseFish(gpa: Allocator, text: []const u8) Error!process.Environ.Map {
    var cursor: Cursor = .{ .text = text };
    var env: process.Environ.Map = .init(gpa);
    errdefer env.deinit();
    var token: std.ArrayList(u8) = .empty;
    defer token.deinit(gpa);
    var key: std.ArrayList(u8) = .empty;
    defer key.deinit(gpa);
    var value: std.ArrayList(u8) = .empty;
    defer value.deinit(gpa);

    while (true) {
        cursor.skipSeparators();
        if (cursor.eof()) break;
        if (!try parseFishWord(gpa, &cursor, &token)) return error.Malformed;
        if (!mem.eql(u8, token.items, "set")) return error.Malformed;

        var erase = false;
        var have_key = false;
        while (true) {
            cursor.skipSpaces();
            if (cursor.eof() or cursor.peek() == @as(?u8, ';') or
                cursor.peek() == @as(?u8, '\n')) break;
            if (!try parseFishWord(gpa, &cursor, &token)) return error.Malformed;
            if (!have_key and token.items.len > 0 and token.items[0] == '-') {
                if (mem.eql(u8, token.items, "-e") or mem.eql(u8, token.items, "--erase"))
                    erase = true;
                continue;
            }
            key.clearRetainingCapacity();
            try key.appendSlice(gpa, token.items);
            have_key = true;
            break;
        }
        if (!have_key) return error.Malformed;
        if (!process.Environ.Map.validateKeyForPut(key.items)) return error.Malformed;
        if (erase) {
            _ = env.swapRemove(key.items);
            finishStatement(&cursor);
            continue;
        }

        const join: []const u8 = if (mem.eql(u8, key.items, "PATH")) ":" else " ";
        value.clearRetainingCapacity();
        var words: usize = 0;
        while (true) {
            cursor.skipSpaces();
            const next = cursor.peek() orelse break;
            if (next == ';' or next == '\n') break;
            if (!try parseFishWord(gpa, &cursor, &token)) break;
            if (words != 0) try value.appendSlice(gpa, join);
            try value.appendSlice(gpa, token.items);
            words += 1;
        }
        try putValid(&env, key.items, value.items);
        finishStatement(&cursor);
    }
    return env;
}

fn finishStatement(cursor: *Cursor) void {
    cursor.skipSpaces();
    if (cursor.peek() == @as(?u8, ';')) _ = cursor.next();
}

fn parseFishWord(gpa: Allocator, cursor: *Cursor, out: *std.ArrayList(u8)) Error!bool {
    out.clearRetainingCapacity();
    var consumed = false;
    while (cursor.peek()) |byte| {
        if (isWordBreak(byte)) break;
        consumed = true;
        cursor.at += 1;
        switch (byte) {
            '\'' => try parseFishSingleQuoted(gpa, cursor, out),
            '\\' => try parseFishEscape(gpa, cursor, out),
            else => try out.append(gpa, byte),
        }
    }
    return consumed;
}

fn parseFishSingleQuoted(gpa: Allocator, cursor: *Cursor, out: *std.ArrayList(u8)) Error!void {
    while (cursor.next()) |byte| {
        if (byte == '\'') return;
        if (byte == '\\') {
            const next = cursor.peek() orelse return error.Malformed;
            if (next == '\'' or next == '\\') {
                cursor.at += 1;
                try out.append(gpa, next);
            } else {
                try out.append(gpa, '\\');
            }
            continue;
        }
        try out.append(gpa, byte);
    }
    return error.Malformed;
}

fn parseFishEscape(gpa: Allocator, cursor: *Cursor, out: *std.ArrayList(u8)) Error!void {
    const escaped = cursor.next() orelse return error.Malformed;
    switch (escaped) {
        'a' => try out.append(gpa, 0x07),
        'b' => try out.append(gpa, 0x08),
        'e' => try out.append(gpa, 0x1b),
        'f' => try out.append(gpa, 0x0c),
        'n' => try out.append(gpa, '\n'),
        'r' => try out.append(gpa, '\r'),
        't' => try out.append(gpa, '\t'),
        'v' => try out.append(gpa, 0x0b),
        'x', 'X' => try appendHexEscape(gpa, cursor, out, 2, escaped),
        '0'...'7' => try appendOctalEscape(gpa, cursor, out, escaped),
        else => try out.append(gpa, escaped),
    }
}

test "parse reads direnv dump bash and export bash statements" {
    const gpa = testing.allocator;
    const text =
        "export FOO=$'bar';export EMPTY='';export SPACE=$'a b';\n" ++
        "export $'weird key'=$'a\\nb\\tc\\x01\\'q';\nunset GONE;\n";
    var env = try parse(gpa, text);
    defer env.deinit();
    try testing.expectEqualStrings("bar", env.get("FOO").?);
    try testing.expectEqualStrings("", env.get("EMPTY").?);
    try testing.expectEqualStrings("a b", env.get("SPACE").?);
    try testing.expectEqualStrings("a\nb\tc\x01'q", env.get("weird key").?);
    try testing.expect(env.get("GONE") == null);
}

test "parse reads fish dump output whether PATH is a list or a scalar" {
    const gpa = testing.allocator;
    const text =
        "set -x -g 'FOO' 'bar';set -x -g PATH '/a' '/b';\n" ++
        "set -x -g 'NL' 'one'\\n'two';set -e -g 'GONE';\n";
    var env = try parse(gpa, text);
    defer env.deinit();
    try testing.expectEqualStrings("bar", env.get("FOO").?);
    try testing.expectEqualStrings("/a:/b", env.get("PATH").?);
    try testing.expectEqualStrings("one\ntwo", env.get("NL").?);
    try testing.expect(env.get("GONE") == null);
}

test "parse reads gzenv and json dumps" {
    const gpa = testing.allocator;
    const json = "{\"A\":\"1\",\"B\":\"a b\"}";
    const encoded = try gzenv.encode(gpa, json);
    defer gpa.free(encoded);

    var env = try parse(gpa, encoded);
    defer env.deinit();
    try testing.expectEqualStrings("1", env.get("A").?);
    try testing.expectEqualStrings("a b", env.get("B").?);

    var from_json = try parse(gpa, "{\n  \"A\": \"1\"\n}\n");
    defer from_json.deinit();
    try testing.expectEqualStrings("1", from_json.get("A").?);
}

test "parse reads the old declare -x dump" {
    const gpa = testing.allocator;
    var env = try parse(
        gpa,
        "declare -x A=\"1\"\ndeclare -x B=$'two\\nlines'\n",
    );
    defer env.deinit();
    try testing.expectEqualStrings("1", env.get("A").?);
    try testing.expectEqualStrings("two\nlines", env.get("B").?);
}

test "parse rejects malformed input safely" {
    const gpa = testing.allocator;
    try testing.expectError(error.Malformed, parse(gpa, ""));
    try testing.expectError(error.Malformed, parse(gpa, "garbage"));
    try testing.expectError(error.Malformed, parse(gpa, "export A=1 extra"));
    try testing.expectError(error.Malformed, parse(gpa, "export A=unterminated'"));
    try testing.expectError(error.Malformed, parse(gpa, "export =empty;"));
    try testing.expectError(error.Malformed, parse(gpa, "set -x -g 'A' 'unterminated"));
    try testing.expectError(error.Malformed, parse(gpa, "{} trailing"));
    try testing.expectError(error.Malformed, parse(gpa, "{\"A\":1}"));
}
