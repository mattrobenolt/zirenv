//! Reads the environment back out of bash.
//!
//! The rc runs in bash, and `export -p` is the cheapest way to get the result
//! back: a builtin, no helper process, no JSON. Each variable is one line of
//! `declare -x NAME="value"`, or `declare -x NAME=$'...'` once the value holds
//! a byte that is not printable ASCII. Bash quotes anything that could break a
//! line, so a line is always a complete record.
//!
//! The output also carries `declare -x NAME` with no `=`, which is a variable
//! that was exported but never assigned. `os.Environ()` does not report those,
//! so neither does this parser.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;
const testing = std.testing;

pub const Error = error{Malformed} || Allocator.Error;

const prefix = "declare -x ";

/// Parses a whole `export -p` dump. A malformed line fails the whole parse:
/// a partial environment would unset variables the user still has.
///
/// Bash 5 writes a newline inside a value as `$'...\n...'`, but bash 3.2
/// prints it literally inside double quotes, so one record can span several
/// lines. A continuation line is only accepted while a double-quoted value is
/// still open; outside that, a line without the prefix is malformed.
pub fn parse(gpa: Allocator, text: []const u8) Error!process.Environ.Map {
    var env: process.Environ.Map = .init(gpa);
    errdefer env.deinit();

    var record: std.ArrayList(u8) = .empty;
    defer record.deinit(gpa);
    var open = false;

    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!open) {
            if (line.len == 0) continue;
            if (!mem.startsWith(u8, line, prefix)) return error.Malformed;
            record.clearRetainingCapacity();
            try record.appendSlice(gpa, line);
        } else {
            try record.append(gpa, '\n');
            try record.appendSlice(gpa, line);
        }
        open = unterminatedDouble(record.items);
        if (open) continue;
        try parseLine(gpa, record.items, &env);
    }
    if (open) return error.Malformed;
    return env;
}

/// True when the value of a `declare -x NAME="...` record has not reached its
/// closing quote yet. Only the double-quoted form can hold a literal newline.
fn unterminatedDouble(record: []const u8) bool {
    const equals = mem.findScalar(u8, record, '=') orelse return false;
    const value = record[equals + 1 ..];
    if (value.len == 0 or value[0] != '"') return false;
    var index: usize = 1;
    while (index < value.len) : (index += 1) {
        if (value[index] == '\\') {
            index += 1;
            continue;
        }
        if (value[index] == '"') return false;
    }
    return true;
}

fn parseLine(gpa: Allocator, line: []const u8, env: *process.Environ.Map) Error!void {
    if (!mem.startsWith(u8, line, prefix)) return error.Malformed;
    const record = line[prefix.len..];
    const equals = mem.findScalar(u8, record, '=') orelse return;
    const name = record[0..equals];
    if (!process.Environ.Map.validateKeyForPut(name)) return error.Malformed;

    const value = try decode(gpa, record[equals + 1 ..]);
    defer gpa.free(value);
    try env.put(name, value);
}

/// Decodes one value, whatever quoting bash chose.
fn decode(gpa: Allocator, text: []const u8) Error![]u8 {
    if (text.len >= 3 and text[0] == '$' and text[1] == '\'') {
        if (text[text.len - 1] != '\'') return error.Malformed;
        return decodeAnsi(gpa, text[2 .. text.len - 1]);
    }
    if (text.len >= 2 and text[0] == '"') {
        if (text[text.len - 1] != '"') return error.Malformed;
        return decodeDouble(gpa, text[1 .. text.len - 1]);
    }
    if (text.len >= 2 and text[0] == '\'') {
        if (text[text.len - 1] != '\'') return error.Malformed;
        return gpa.dupe(u8, text[1 .. text.len - 1]);
    }
    return gpa.dupe(u8, text);
}

fn decodeDouble(gpa: Allocator, body: []const u8) Error![]u8 {
    if (body.len == 0) return gpa.dupe(u8, "");
    const out = try gpa.alloc(u8, body.len);
    var read: usize = 0;
    var write: usize = 0;
    while (read < body.len) {
        // Bash escapes only these four inside double quotes, and escapes the
        // backslash itself, so any backslash here starts an escape.
        if (body[read] == '\\' and read + 1 < body.len) {
            out[write] = body[read + 1];
            read += 2;
        } else {
            out[write] = body[read];
            read += 1;
        }
        write += 1;
    }
    return gpa.realloc(out, write);
}

fn decodeAnsi(gpa: Allocator, body: []const u8) Error![]u8 {
    if (body.len == 0) return gpa.dupe(u8, "");
    const out = try gpa.alloc(u8, body.len);
    var read: usize = 0;
    var write: usize = 0;
    while (read < body.len) {
        if (body[read] != '\\') {
            out[write] = body[read];
            read += 1;
            write += 1;
            continue;
        }
        read += 1;
        if (read == body.len) return error.Malformed;
        const escape = body[read];
        read += 1;
        switch (escape) {
            'a' => out[write] = 0x07,
            'b' => out[write] = 0x08,
            'e' => out[write] = 0x1b,
            'f' => out[write] = 0x0c,
            'n' => out[write] = '\n',
            'r' => out[write] = '\r',
            't' => out[write] = '\t',
            'v' => out[write] = 0x0b,
            'x' => {
                out[write] = try readHex(body, &read);
            },
            '0'...'7' => {
                read -= 1;
                out[write] = try readOctal(body, &read);
            },
            else => out[write] = escape,
        }
        write += 1;
    }
    return gpa.realloc(out, write);
}

fn readOctal(body: []const u8, read: *usize) Error!u8 {
    var value: u16 = 0;
    var digits: u3 = 0;
    while (digits < 3 and read.* < body.len) : (digits += 1) {
        const digit = body[read.*];
        if (digit < '0' or digit > '7') break;
        value = value * 8 + (digit - '0');
        read.* += 1;
    }
    if (digits == 0) return error.Malformed;
    if (value > 0xff) return error.Malformed;
    return @intCast(value);
}

fn readHex(body: []const u8, read: *usize) Error!u8 {
    var value: u16 = 0;
    var digits: u3 = 0;
    while (digits < 2 and read.* < body.len) : (digits += 1) {
        const digit = std.fmt.charToDigit(body[read.*], 16) catch break;
        value = value * 16 + digit;
        read.* += 1;
    }
    if (digits == 0) return error.Malformed;
    return @intCast(value);
}

test "plain values come back unchanged" {
    const gpa = testing.allocator;
    var env = try parse(gpa, "declare -x PATH=\"/usr/bin:/bin\"\n");
    defer env.deinit();
    try testing.expectEqualStrings("/usr/bin:/bin", env.get("PATH").?);
}

test "a double quoted value unescapes its four sequences" {
    const gpa = testing.allocator;
    const line = "declare -x A=\"q\\\" back\\\\ dollar\\$ tick\\` end\"\n";
    var env = try parse(gpa, line);
    defer env.deinit();
    try testing.expectEqualStrings("q\" back\\ dollar$ tick` end", env.get("A").?);
}

test "an ansi quoted value decodes octal and named escapes" {
    const gpa = testing.allocator;
    const line = "declare -x A=$'a\\nb\\tc\\001\\177\\303\\251'\n";
    var env = try parse(gpa, line);
    defer env.deinit();
    try testing.expectEqualStrings("a\nb\tc\x01\x7f\xc3\xa9", env.get("A").?);
}

test "an empty value is present and empty" {
    const gpa = testing.allocator;
    var env = try parse(gpa, "declare -x A=\"\"\n");
    defer env.deinit();
    try testing.expectEqualStrings("", env.get("A").?);
}

test "an exported but unassigned name is absent" {
    const gpa = testing.allocator;
    var env = try parse(gpa, "declare -x OLDPWD\n");
    defer env.deinit();
    try testing.expect(env.get("OLDPWD") == null);
}

test "a malformed line fails the parse rather than dropping variables" {
    const gpa = testing.allocator;
    try testing.expectError(error.Malformed, parse(gpa, "PATH=/usr/bin\n"));
    try testing.expectError(error.Malformed, parse(gpa, "declare -x =\"x\"\n"));
    try testing.expectError(error.Malformed, parse(gpa, "declare -x A=$'unterminated\n"));
}

test "blank lines are ignored" {
    const gpa = testing.allocator;
    var env = try parse(gpa, "\ndeclare -x A=\"1\"\n\n");
    defer env.deinit();
    try testing.expectEqual(@as(usize, 1), env.count());
}

test "a newline inside a double quoted value spans lines" {
    const gpa = testing.allocator;
    // This is what bash 3.2's `export -p` emits for a value with a newline.
    var env = try parse(
        gpa,
        "declare -x A=\"one\ntwo\"\ndeclare -x B=\"3\"\n",
    );
    defer env.deinit();
    try testing.expectEqualStrings("one\ntwo", env.get("A").?);
    try testing.expectEqualStrings("3", env.get("B").?);
}
