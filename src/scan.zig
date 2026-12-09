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
const mem = std.mem;
const Allocator = mem.Allocator;
const Writer = std.Io.Writer;

const testing = std.testing;

/// One function definition, as it appears in the file. `start..end` covers the
/// whole definition so the caller can copy it verbatim.
pub const Function = struct {
    name: []const u8,
    start: usize,
    end: usize,
    body: []const u8,
};

/// Every top-level function definition in a shell file, in file order.
///
/// The stdlib closes a function with `}` in the first column and never has one
/// inside a body, so a line-based scan is exact for it. The two definition
/// spellings in the wild are both handled: `name() {` and `function name {`.
pub fn functions(gpa: Allocator, text: []const u8) Allocator.Error![]Function {
    var found: std.ArrayList(Function) = .empty;
    errdefer found.deinit(gpa);

    var offset: usize = 0;
    var open: ?struct { name: []const u8, start: usize } = null;
    // The comment block directly above a definition belongs to it: keeping it
    // with the function means an unselected function also drops its docs, and
    // the file is mostly docs.
    var comment_start: ?usize = null;
    while (offset <= text.len) {
        const line_end = mem.findScalarPos(u8, text, offset, '\n') orelse text.len;
        const line = text[offset..line_end];
        if (open) |current| {
            if (mem.eql(u8, line, "}")) {
                const stop: usize = @min(line_end + 1, text.len);
                try found.append(gpa, .{
                    .name = current.name,
                    .start = current.start,
                    .end = stop,
                    .body = text[current.start..stop],
                });
                open = null;
            }
        } else if (definedName(line)) |name| {
            open = .{ .name = name, .start = comment_start orelse offset };
            comment_start = null;
        } else if (line.len > 0 and line[0] == '#') {
            if (comment_start == null) comment_start = offset;
        } else {
            comment_start = null;
        }
        if (line_end == text.len) break;
        offset = line_end + 1;
    }
    return found.toOwnedSlice(gpa);
}

/// One bit per function in the file. The stdlib is 66 functions; 128 leaves
/// room and keeps the set at two machine words, small enough to sit on the
/// stack and cheap enough to copy. A file larger than this is an error, not a
/// truncated closure.
const marks_capacity = 128;
const Marks = std.bit_set.Static(marks_capacity);

pub const ClosureError = Allocator.Error || error{TooManyFunctions};

/// The file with only the functions reachable from `roots`, plus every line
/// that is not inside a function. Definitions stay in their original order, so
/// the result reads like a smaller copy of the file.
pub fn emitClosure(
    gpa: Allocator,
    text: []const u8,
    list: []const Function,
    roots: []const []const u8,
) ClosureError![]const u8 {
    var marked: Marks = .empty;
    try markReachable(list, roots, &marked);

    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var copied: usize = 0;
    for (list, 0..) |function, index| {
        // Everything between two definitions is top level and always kept.
        put(&out, text[copied..function.start]) catch return error.OutOfMemory;
        if (marked.isSet(index)) {
            put(&out, function.body) catch return error.OutOfMemory;
        }
        copied = function.end;
    }
    put(&out, text[copied..]) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Marks every function `roots` can reach, following the names each body
/// mentions. Both the emitter and the `eval` check ask the same question.
fn markReachable(
    list: []const Function,
    roots: []const []const u8,
    marked: *Marks,
) error{TooManyFunctions}!void {
    if (list.len > marks_capacity) return error.TooManyFunctions;

    for (roots) |root| {
        if (indexOf(list, root)) |index| marked.set(index);
    }

    // The worklist is the bitset: expand the first marked function that is not
    // expanded yet, until none is left. With a few dozen functions the scan is
    // cheaper than a stack of indices, and it needs no storage beyond one more
    // bitset.
    var expanded: Marks = .empty;
    while (firstUnexpanded(list.len, marked, &expanded)) |index| {
        expanded.set(index);
        for (list, 0..) |other, candidate| {
            if (marked.isSet(candidate)) continue;
            if (mentions(list[index].body, other.name)) marked.set(candidate);
        }
    }
}

fn firstUnexpanded(len: usize, marked: *const Marks, expanded: *const Marks) ?usize {
    var index: usize = 0;
    while (index < len) : (index += 1) {
        if (marked.isSet(index) and !expanded.isSet(index)) return index;
    }
    return null;
}

/// Whether the closure reaches a function that can run a name the scan cannot
/// see. The stdlib has wrappers that `eval` text the binary produced, and that
/// text may call any function; the caller keeps the whole library then.
pub fn closureEvals(
    list: []const Function,
    roots: []const []const u8,
) error{TooManyFunctions}!bool {
    var marked: Marks = .empty;
    try markReachable(list, roots, &marked);

    for (list, 0..) |function, index| {
        if (marked.isSet(index) and mentions(function.body, "eval")) return true;
    }
    return false;
}

fn indexOf(list: []const Function, name: []const u8) ?usize {
    for (list, 0..) |function, index| {
        if (mem.eql(u8, function.name, name)) return index;
    }
    return null;
}

/// Every identifier-like word in a shell file, for asking which function names
/// appear in code we did not write. Scanning a 60 KB library once into a set is
/// cheaper than searching it once per known name.
pub fn wordSet(gpa: Allocator, text: []const u8) Allocator.Error!StringSet {
    var set: StringSet = .empty;
    errdefer set.deinit(gpa);
    var index: usize = 0;
    while (index < text.len) {
        if (!isWordByte(text[index])) {
            index += 1;
            continue;
        }
        const start = index;
        while (index < text.len and (isWordByte(text[index]) or text[index] == '.')) index += 1;
        try set.put(gpa, text[start..index], {});
    }
    return set;
}

pub const StringSet = std.StringHashMapUnmanaged(void);

fn put(out: *Writer.Allocating, bytes: []const u8) Allocator.Error!void {
    out.writer.writeAll(bytes) catch return error.OutOfMemory;
}

fn putAll(out: *Writer.Allocating, bytes: []const u8) Allocator.Error!void {
    put(out, bytes) catch return error.OutOfMemory;
}

/// True when `name` appears in `text` as a whole word. A function call is a
/// word, so this catches `use flake` and `PATH_add bin` without matching
/// `use_flake_extra` or a substring inside a string.
pub fn mentions(text: []const u8, name: []const u8) bool {
    if (name.len == 0) return false;
    var from: usize = 0;
    while (mem.findPos(u8, text, from, name)) |at| {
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

    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (definedName(line)) |name| {
            try names.append(gpa, name);
        }
    }
    return names.toOwnedSlice(gpa);
}

fn definedName(line: []const u8) ?[]const u8 {
    if (mem.startsWith(u8, line, "function ")) {
        const rest = line["function ".len..];
        const end = nameEnd(rest);
        if (end == 0) return null;
        return rest[0..end];
    }
    const open = mem.findScalar(u8, line, '(') orelse return null;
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

/// Commands that run a function named from their argument. `use flake` runs
/// `use_flake`, which a `lib/*.sh` may define, and the rc's text names neither
/// function. A scan of that text cannot tell whether the library matters, so
/// mentioning the dispatcher loads everything. `layout` works the same way.
const dispatchers = [_][]const u8{ "use", "layout" };

pub fn needsEverything(text: []const u8) bool {
    return mentions(text, "eval") or mentions(text, "source") or
        mentionsAny(text, &file_readers) or mentionsAny(text, &dispatchers);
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

test "functions carry their span and their comment block" {
    const gpa = testing.allocator;
    const text = "# file header\n#\n# doc for foo\nfoo() {\n  echo x\n}\n\nbar() {\n  echo y\n}\n";
    const list = try functions(gpa, text);
    defer gpa.free(list);
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("foo", list[0].name);
    // The file header is contiguous with the first doc block, so it travels
    // with the first function.
    try testing.expect(mem.find(u8, list[0].body, "# doc for foo") != null);
    try testing.expectEqualStrings("bar", list[1].name);
    try testing.expectEqualStrings("bar() {\n  echo y\n}\n", list[1].body);
}

test "the closure keeps only what the roots reach" {
    const gpa = testing.allocator;
    const text = "a() {\n  b\n}\nb() {\n  echo b\n}\nc() {\n  echo c\n}\n";
    const list = try functions(gpa, text);
    defer gpa.free(list);
    const out = try emitClosure(gpa, text, list, &.{"a"});
    defer gpa.free(out);
    try testing.expectEqualStrings("a() {\n  b\n}\nb() {\n  echo b\n}\n", out);
}

test "dynamic code and file readers force a full load" {
    try testing.expect(needsEverything("eval \"$(cat x)\""));
    try testing.expect(needsEverything("source foo.sh"));
    try testing.expect(needsEverything("source_env ../common.envrc"));
    try testing.expect(needsEverything("dotenv_if_exists"));
}

test "use and layout are dynamic dispatch" {
    // Both spellings: a dispatcher call, and a call to the function the
    // stdlib defines. The latter is visible in the text, the former is not.
    try testing.expect(needsEverything("use foo\n"));
    try testing.expect(needsEverything("use flake /repo\n"));
    try testing.expect(needsEverything("layout python\n"));
    try testing.expect(!needsEverything("use_flake /repo\n"));
}

test "a list past the mark capacity is an error, not a truncated closure" {
    const gpa = testing.allocator;
    const list = try gpa.alloc(Function, marks_capacity + 1);
    defer gpa.free(list);
    for (list) |*function| {
        function.* = .{ .name = "f", .start = 0, .end = 0, .body = "" };
    }
    try testing.expectError(error.TooManyFunctions, closureEvals(list, &.{"f"}));
}
