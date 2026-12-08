//! Deciding what an rc actually needs before bash parses it.
//!
//! An activation currently pays for two blobs of shell it usually does not
//! touch: the 44 KB stdlib and every `lib/*.sh` a user has installed. Both are
//! function libraries, so a scan of the rc's text answers the only question
//! that matters: does it mention any name they define?
//!
//! The scan is conservative. A false positive costs the parse it was trying to
//! avoid; a false negative breaks an rc. Names that cannot be found by reading
//! the text, such as a function called through `eval`, are covered by treating
//! `eval` in the rc as "load everything".

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const testing = std.testing;

/// True when `name` appears in `text` as a whole word. A function call is a
/// word, so this catches `use flake` and `PATH_add bin` without matching
/// `use_flake_extra` or a substring inside a string.
pub fn mentions(text: []const u8, name: []const u8) bool {
    if (name.len == 0) return false;
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, name)) |at| {
        const before_ok = at == 0 or !isWordByte(text[at - 1]);
        const end = at + name.len;
        const after_ok = end == text.len or !isWordByte(text[end]);
        if (before_ok and after_ok) return true;
        from = at + 1;
    }
    return false;
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

pub fn mentionsAny(text: []const u8, names: []const []const u8) bool {
    for (names) |name| {
        if (mentions(text, name)) return true;
    }
    return false;
}

/// The names a shell file defines as functions at the top level. Both spellings
/// appear in the wild: `name() {` and `function name {`.
pub fn functionNames(gpa: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(gpa);

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (definedName(line)) |name| {
            try names.append(gpa, name);
        }
    }
    return names.toOwnedSlice(gpa);
}

fn definedName(line: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, line, "function ")) {
        const rest = line["function ".len..];
        const end = nameEnd(rest);
        if (end == 0) return null;
        return rest[0..end];
    }
    const open = std.mem.findScalar(u8, line, '(') orelse return null;
    if (open == 0 or open + 1 >= line.len or line[open + 1] != ')') return null;
    const name = line[0..open];
    for (name) |byte| {
        if (!isWordByte(byte)) return null;
    }
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return null;
    return name;
}

fn nameEnd(text: []const u8) usize {
    var index: usize = 0;
    while (index < text.len and isWordByte(text[index])) : (index += 1) {}
    return index;
}

/// Anything that can reach a name the scan cannot see: dynamic code, or a
/// helper that reads another file, whose contents were never scanned. Only the
/// local helpers count; `source_env_if_exists .envrc.local` is exactly the case
/// where the real work happens in a file we did not read.
const file_readers = [_][]const u8{
    "source_env",
    "source_env_if_exists",
    "source_up",
    "source_up_if_exists",
    "source_url",
    "dotenv",
    "dotenv_if_exists",
    "direnv_load",
};

pub fn needsEverything(text: []const u8) bool {
    return mentions(text, "eval") or mentions(text, "source") or mentionsAny(text, &file_readers);
}

test "a call is a word, a longer name is not" {
    try testing.expect(mentions("use flake\n", "use"));
    try testing.expect(!mentions("use_flake_extra\n", "use"));
    try testing.expect(!mentions("reuse flake\n", "use"));
    try testing.expect(mentions("PATH_add bin\n", "PATH_add"));
    try testing.expect(!mentions("MY_PATH_add bin\n", "PATH_add"));
}

test "function definitions are found in both spellings" {
    const gpa = testing.allocator;
    const names = try functionNames(gpa,
        \\plain() {
        \\}
        \\function keyword {
        \\}
        \\  indented() {
        \\}
        \\not_a_definition = 1
        \\
    );
    defer gpa.free(names);
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("plain", names[0]);
    try testing.expectEqualStrings("keyword", names[1]);
}

test "dynamic code and file readers force a full load" {
    try testing.expect(needsEverything("eval \"$(cat x)\""));
    try testing.expect(needsEverything("source foo.sh"));
    try testing.expect(needsEverything("source_env ../common.envrc"));
    try testing.expect(needsEverything("dotenv_if_exists"));
    try testing.expect(!needsEverything("use flake\n"));
}
