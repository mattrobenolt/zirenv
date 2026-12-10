//! The shells this tool speaks.
//!
//! zsh, bash, and fish. direnv also supports pwsh, tcsh, elvish, murex, vim,
//! gha, systemd, gzenv, and json; every one of those costs a formatter and a
//! hook nobody here runs. The escaping is byte-identical to direnv's, because
//! a dropped backslash breaks a shell in a way users blame on the environment,
//! not the tool.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const Writer = Io.Writer;
const EnvDiff = @import("EnvDiff.zig");

pub const Kind = enum {
    bash,
    zsh,
    fish,

    /// `$0` arrives as the shell's name, sometimes with a leading dash.
    pub fn detect(target: []const u8) ?Kind {
        const base = Io.Dir.path.basename(target);
        const name = if (base.len > 0 and base[0] == '-') base[1..] else base;
        return std.meta.stringToEnum(Kind, name);
    }
};

const ack: u8 = 0x06;
const tab: u8 = 0x09;
const lf: u8 = 0x0a;
const cr: u8 = 0x0d;
const us: u8 = 0x1f;
const amperstand: u8 = '&';
const single_quote: u8 = '\'';
const plus: u8 = '+';
const nine: u8 = '9';
const question: u8 = '?';
const uppercase_z: u8 = 'Z';
const open_bracket: u8 = '[';
const backslash_char: u8 = '\\';
const underscore: u8 = '_';
const close_bracket: u8 = ']';
const backtick: u8 = '`';
const tilde: u8 = '~';
const del: u8 = 0x7f;

const Shape = enum {
    /// Safe bare, so the value can stay unquoted.
    literal,
    /// Written as-is, but the value needs the `$'...'` wrapper: the byte is
    /// legal inside ANSI quoting and illegal or risky outside it.
    quoted,
    /// A backslash before the byte, inside `$'...'`.
    backslashed,
    /// `\xNN`.
    hex,
    /// `\t`, `\n`, `\r`.
    named,
};

fn shape(byte: u8) Shape {
    if (byte == ack) return .hex;
    if (byte == tab) return .named;
    if (byte == lf) return .named;
    if (byte == cr) return .named;
    if (byte <= us) return .hex;
    if (byte <= amperstand) return .quoted;
    if (byte == single_quote) return .backslashed;
    if (byte <= plus) return .quoted;
    if (byte <= nine) return .literal;
    if (byte <= question) return .quoted;
    if (byte <= uppercase_z) return .literal;
    if (byte == open_bracket) return .quoted;
    if (byte == backslash_char) return .backslashed;
    if (byte == underscore) return .literal;
    if (byte <= close_bracket) return .quoted;
    if (byte <= backtick) return .quoted;
    if (byte <= tilde) return .quoted;
    if (byte == del) return .hex;
    return .hex;
}

fn hexChars(byte: u8, out: *[2]u8) void {
    const digits = "0123456789abcdef";
    out[0] = digits[byte >> 4];
    out[1] = digits[byte & 0x0f];
}

/// Escapes one string for `eval` in bash or zsh.
///
/// A value with nothing to escape comes back raw, so `PATH=/usr/bin` stays
/// readable in a trace. Anything else is wrapped in `$'...'`, where newlines,
/// control bytes, and non-ASCII bytes are spelled out. The result is one line
/// and ASCII, which is what keeps a shell trace legible.
pub fn escape(gpa: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (text.len == 0) return gpa.dupe(u8, "''");

    var escaped: bool = false;
    var size: usize = 0;
    for (text) |byte| {
        switch (shape(byte)) {
            .literal => size += 1,
            .quoted => {
                escaped = true;
                size += 1;
            },
            .backslashed => {
                escaped = true;
                size += 2;
            },
            .named => {
                escaped = true;
                size += 2;
            },
            .hex => {
                escaped = true;
                size += 4;
            },
        }
    }

    // `$'` plus the body plus `'`.
    const out = try gpa.alloc(u8, if (escaped) size + 3 else size);
    var index: usize = 0;
    if (escaped) {
        out[0] = '$';
        out[1] = '\'';
        index = 2;
    }
    for (text) |byte| {
        switch (shape(byte)) {
            .literal, .quoted => {
                out[index] = byte;
                index += 1;
            },
            .backslashed => {
                out[index] = '\\';
                out[index + 1] = byte;
                index += 2;
            },
            .named => {
                out[index] = '\\';
                out[index + 1] = switch (byte) {
                    tab => 't',
                    lf => 'n',
                    else => 'r',
                };
                index += 2;
            },
            .hex => {
                var digits: [2]u8 = undefined;
                hexChars(byte, &digits);
                out[index] = '\\';
                out[index + 1] = 'x';
                out[index + 2] = digits[0];
                out[index + 3] = digits[1];
                index += 4;
            },
        }
    }
    if (escaped) out[index] = '\'';
    return out;
}

pub fn writeExport(writer: *Writer, gpa: Allocator, kind: Kind, diff: *const EnvDiff) !void {
    // Everything here is a small string with the same lifetime: one line of
    // shell. The arena frees the lot at once, and a failing allocation leaves
    // no partial frees to get wrong.
    var arena_allocator: ArenaAllocator = .init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    // Sorted so two runs of the same activation produce the same bytes. A
    // shell does not care, but a diff in a test does.
    const names = try arena.alloc([]const u8, diff.next.count() + diff.prev.count());
    var count: usize = 0;
    for (diff.next.keys()) |key| {
        names[count] = key;
        count += 1;
    }
    for (diff.prev.keys()) |key| {
        if (diff.next.get(key) == null) {
            names[count] = key;
            count += 1;
        }
    }
    mem.sort([]const u8, names[0..count], {}, lessThan);

    for (names[0..count]) |key| {
        const value = diff.next.get(key);
        switch (kind) {
            .bash, .zsh => try writePosixVar(writer, arena, key, value),
            .fish => try writeFishVar(writer, arena, key, value),
        }
    }
}

fn writePosixVar(writer: *Writer, arena: Allocator, key: []const u8, value: ?[]const u8) !void {
    const escaped_key = try escape(arena, key);
    if (value) |text| {
        const escaped_value = try escape(arena, text);
        try writer.print("export {s}={s};", .{ escaped_key, escaped_value });
    } else {
        try writer.print("unset {s};", .{escaped_key});
    }
}

/// `PATH` is a list in fish, not a colon-separated string, so it is the one
/// variable direnv's formatter splits. Everything else is a quoted scalar.
fn writeFishVar(writer: *Writer, arena: Allocator, key: []const u8, value: ?[]const u8) !void {
    const escaped_key = try fishEscape(arena, key);
    if (value) |text| {
        if (mem.eql(u8, key, "PATH")) {
            try writer.writeAll("set -x -g PATH");
            var parts = mem.splitScalar(u8, text, ':');
            while (parts.next()) |part| {
                try writer.print(" {s}", .{try fishEscape(arena, part)});
            }
            try writer.writeByte(';');
            return;
        }
        const escaped_value = try fishEscape(arena, text);
        try writer.print("set -x -g {s} {s};", .{ escaped_key, escaped_value });
    } else {
        try writer.print("set -e -g {s};", .{escaped_key});
    }
}

const FishShape = enum { literal, backslashed, named, hex };

fn fishShape(byte: u8) FishShape {
    if (byte == tab or byte == lf or byte == cr) return .named;
    if (byte <= us) return .hex;
    if (byte == single_quote or byte == backslash_char) return .backslashed;
    if (byte <= tilde) return .literal;
    return .hex;
}

/// A fish string literal, the way direnv writes one: single quotes, `\` and
/// `\'` inside them, and every other byte that is not printable ASCII spelled
/// as an unquoted `\Xnn` escape between two empty quoted runs. Fish has no
/// `$'...'`, so breaking the quote is the only way to write a control byte.
pub fn fishEscape(gpa: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var size: usize = 2;
    for (text) |byte| {
        size += switch (fishShape(byte)) {
            .literal => 1,
            .backslashed => 2,
            .named => 4,
            .hex => 6,
        };
    }

    const out = try gpa.alloc(u8, size);
    var index: usize = 0;
    out[index] = single_quote;
    index += 1;
    for (text) |byte| {
        switch (fishShape(byte)) {
            .literal => {
                out[index] = byte;
                index += 1;
            },
            .backslashed => {
                out[index] = backslash_char;
                out[index + 1] = byte;
                index += 2;
            },
            .named => {
                out[index] = single_quote;
                out[index + 1] = backslash_char;
                out[index + 2] = switch (byte) {
                    tab => 't',
                    lf => 'n',
                    else => 'r',
                };
                out[index + 3] = single_quote;
                index += 4;
            },
            .hex => {
                var digits: [2]u8 = undefined;
                hexChars(byte, &digits);
                out[index] = single_quote;
                out[index + 1] = backslash_char;
                out[index + 2] = 'X';
                out[index + 3] = digits[0];
                out[index + 4] = digits[1];
                out[index + 5] = single_quote;
                index += 6;
            },
        }
    }
    out[index] = single_quote;
    assert(index + 1 == out.len);
    return out;
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return mem.lessThan(u8, left, right);
}

/// The hook is evaluated once in the shell's rc file. Two jobs: run the export
/// on a directory change or a stale watch, and do nothing at all otherwise.
///
/// `__direnv_stale` is the whole performance story. On the common path it
/// compares `$PWD` and a handful of mtimes using shell builtins, so the prompt
/// costs no process at all. direnv forks a Go binary on every prompt to make
/// the same decision.
pub fn hook(gpa: Allocator, kind: Kind, self_path: []const u8) Allocator.Error![]const u8 {
    const escaped_path = switch (kind) {
        .zsh, .bash => try escape(gpa, self_path),
        .fish => try fishEscape(gpa, self_path),
    };
    defer gpa.free(escaped_path);
    const template = switch (kind) {
        .zsh => zsh_hook,
        .bash => bash_hook,
        .fish => fish_hook,
    };
    // A marker, not a format string: the hook is full of `${...}`, and every
    // brace would need doubling.
    const at = mem.find(u8, template, self_marker).?;
    var allocating: Writer.Allocating = .init(gpa);
    defer allocating.deinit();
    allocating.writer.writeAll(template[0..at]) catch return error.OutOfMemory;
    allocating.writer.writeAll(escaped_path) catch return error.OutOfMemory;
    allocating.writer.writeAll(template[at + self_marker.len ..]) catch return error.OutOfMemory;
    return allocating.toOwnedSlice();
}

const self_marker = "__DIRENV_SELF__";

// A watch line is `+path` when the file existed at activation and `-path` when
// it did not, so creating the file later triggers a reload exactly once. The
// hook reads the plain list; `DIRENV_WATCHES` is direnv's compressed blob for
// the libraries and cannot be opened with shell builtins.
const zsh_hook =
    \\
    \\_direnv_hook() {
    \\  setopt localoptions localtraps
    \\  if [[ ! -o interactive || $ZSH_SUBSHELL -ne 0 ]]; then
    \\    return
    \\  fi
    \\  __direnv_stale || return
    \\  vars="$(__DIRENV_SELF__ export zsh)"
    \\  trap -- '' SIGINT
    \\  eval "$vars"
    \\  trap - SIGINT
    \\}
    \\__direnv_stale() {
    \\  [[ -n $DIRENV_STAMP ]] || return 0
    \\  [[ $PWD == "$DIRENV_PWD" || $PWD -ef "$DIRENV_PWD" ]] || return 0
    \\  local entry
    \\  for entry in ${(f)DIRENV_WATCHES_TEXT}; do
    \\    [[ -n $entry ]] || continue
    \\    case $entry in
    \\      +*) [[ ! -e ${entry#+} || ${entry#+} -nt $DIRENV_STAMP ]] && return 0 ;;
    \\      -*) [[ -e ${entry#-} ]] && return 0 ;;
    \\    esac
    \\  done
    \\  return 1
    \\}
    \\typeset -ag precmd_functions
    \\if (( ! ${precmd_functions[(I)_direnv_hook]} )); then
    \\  precmd_functions=(_direnv_hook $precmd_functions)
    \\fi
    \\typeset -ag chpwd_functions
    \\if (( ! ${chpwd_functions[(I)_direnv_hook]} )); then
    \\  chpwd_functions=(_direnv_hook $chpwd_functions)
    \\fi
    \\
;

const bash_hook =
    \\
    \\_direnv_hook() {
    \\  local previous_exit_status=$?;
    \\  local previous_sigint_trap="$(trap -p SIGINT)";
    \\  __direnv_stale || return $previous_exit_status;
    \\  vars="$(__DIRENV_SELF__ export bash)";
    \\  trap -- '' SIGINT;
    \\  eval "$vars";
    \\  eval "${previous_sigint_trap:-trap - SIGINT}";
    \\  return $previous_exit_status;
    \\};
    \\__direnv_stale() {
    \\  [[ -n $DIRENV_STAMP ]] || return 0
    \\  [[ $PWD == "$DIRENV_PWD" || $PWD -ef "$DIRENV_PWD" ]] || return 0;
    \\  local rest=$DIRENV_WATCHES_TEXT entry;
    \\  while [[ -n $rest ]]; do
    \\    entry=${rest%%$'\n'*};
    \\    rest=${rest#*$'\n'};
    \\    [[ -n $entry ]] || continue;
    \\    case $entry in
    \\      +*) [[ ! -e ${entry#+} || ${entry#+} -nt $DIRENV_STAMP ]] && return 0 ;;
    \\      -*) [[ -e ${entry#-} ]] && return 0 ;;
    \\    esac
    \\  done
    \\  return 1;
    \\};
    \\if [[ ${BLE_VERSION-} ]] && (( _ble_version >= 400 )); then
    \\  blehook PRECMD!="_direnv_hook"
    \\elif [[ ";${PROMPT_COMMAND[*]:-};" != *";_direnv_hook;"* ]]; then
    \\  if [[ "$(declare -p PROMPT_COMMAND 2>&1)" == "declare -a"* ]]; then
    \\    PROMPT_COMMAND=(_direnv_hook "${PROMPT_COMMAND[@]}")
    \\  else
    \\    PROMPT_COMMAND="_direnv_hook${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
    \\  fi
    \\fi
    \\
;

// Fish has no precmd hooks and no `$'...'` quoting, so the guard is its own
// dialect: `string split` and `string sub` are command substitutions, but fish
// runs them without a fork, and the loop itself is builtins.
const fish_hook =
    \\
    \\function __direnv_stale
    \\  test -n "$DIRENV_STAMP"; or return 0
    \\  test "$PWD" -ef "$DIRENV_PWD"; or test "$PWD" = "$DIRENV_PWD"; or return 0
    \\  for entry in (string split \n -- "$DIRENV_WATCHES_TEXT")
    \\    test -n "$entry"; or continue
    \\    set -l path (string sub -s 2 -- "$entry")
    \\    if string match -q '+*' -- "$entry"
    \\      if not test -e "$path"; or test "$path" -nt "$DIRENV_STAMP"
    \\        return 0
    \\      end
    \\    else if test -e "$path"
    \\      return 0
    \\    end
    \\  end
    \\  return 1
    \\end
    \\
    \\function __direnv_hook --on-event fish_prompt
    \\  __direnv_stale; or return
    \\  __DIRENV_SELF__ export fish | source
    \\end
    \\
    \\function __direnv_cd_hook --on-variable PWD
    \\  __direnv_hook
    \\end
    \\
;

const testing = std.testing;

test "plain values are not quoted" {
    const gpa = testing.allocator;
    // Only these bytes stay outside the ANSI quote. Everything else, including
    // every lowercase letter, forces the wrapper.
    const cases = [_][]const u8{ "ABC", "0123", "@/_,-." };
    for (cases) |value| {
        const escaped = try escape(gpa, value);
        defer gpa.free(escaped);
        try testing.expectEqualStrings(value, escaped);
    }
}

test "empty string is explicit" {
    const gpa = testing.allocator;
    const escaped = try escape(gpa, "");
    defer gpa.free(escaped);
    try testing.expectEqualStrings("''", escaped);
}

test "escaped values use a dollar quote" {
    const gpa = testing.allocator;
    const Case = struct { in: []const u8, out: []const u8 };
    const cases = [_]Case{
        // A lowercase letter is legal but not bare: direnv wraps the whole
        // value in `$'...'` instead of leaving it unquoted.
        .{ .in = "bar", .out = "$'bar'" },
        .{ .in = "/nix/store", .out = "$'/nix/store'" },
        .{ .in = "a b", .out = "$'a b'" },
        .{ .in = "a\nb", .out = "$'a\\nb'" },
        .{ .in = "a\tb", .out = "$'a\\tb'" },
        .{ .in = "a\"b", .out = "$'a\"b'" },
        .{ .in = "a'b", .out = "$'a\\'b'" },
        .{ .in = "a\\b", .out = "$'a\\\\b'" },
        .{ .in = "a$b", .out = "$'a$b'" },
        .{ .in = "a`b", .out = "$'a`b'" },
        .{ .in = "a;b", .out = "$'a;b'" },
        .{ .in = "a{b}", .out = "$'a{b}'" },
        .{ .in = "\x01", .out = "$'\\x01'" },
        .{ .in = "\x7f", .out = "$'\\x7f'" },
        .{ .in = "é", .out = "$'\\xc3\\xa9'" },
    };
    for (cases) |case| {
        const escaped = try escape(gpa, case.in);
        defer gpa.free(escaped);
        try testing.expectEqualStrings(case.out, escaped);
    }
}

test "shell detection takes the basename and a leading dash" {
    try testing.expectEqual(Kind.zsh, Kind.detect("zsh").?);
    try testing.expectEqual(Kind.zsh, Kind.detect("-zsh").?);
    try testing.expectEqual(Kind.bash, Kind.detect("/bin/bash").?);
    try testing.expectEqual(Kind.fish, Kind.detect("fish").?);
    try testing.expect(Kind.detect("tcsh") == null);
}

test "fish values use direnv's quoting" {
    const gpa = testing.allocator;
    const Case = struct { in: []const u8, out: []const u8 };
    const cases = [_]Case{
        .{ .in = "ABC", .out = "'ABC'" },
        .{ .in = "a b", .out = "'a b'" },
        .{ .in = "it's", .out = "'it\\'s'" },
        .{ .in = "c:\\path", .out = "'c:\\\\path'" },
        .{ .in = "one\ntwo", .out = "'one'\\n'two'" },
        .{ .in = "a\tb", .out = "'a'\\t'b'" },
        .{ .in = "\x01", .out = "''\\X01''" },
        .{ .in = "\x7f", .out = "''\\X7f''" },
        // The bytes of `é`, each broken out of the quotes.
        .{ .in = "\xc3\xa9", .out = "''\\Xc3''\\Xa9''" },
    };
    for (cases) |case| {
        const escaped = try fishEscape(gpa, case.in);
        defer gpa.free(escaped);
        try testing.expectEqualStrings(case.out, escaped);
    }
}

test "a fish export writes PATH as a list and erases removed names" {
    const gpa = testing.allocator;
    var diff: EnvDiff = .init(gpa);
    defer diff.deinit();
    try diff.prev.put("GONE", "x");
    try diff.next.put("PATH", "/a:/b");
    try diff.next.put("FOO", "a b");

    var buffer: [256]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    try writeExport(&writer, gpa, .fish, &diff);
    try testing.expectEqualStrings(
        "set -x -g 'FOO' 'a b';set -e -g 'GONE';set -x -g PATH '/a' '/b';",
        writer.buffered(),
    );
}
