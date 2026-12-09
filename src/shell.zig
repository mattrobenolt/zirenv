//! The shells this tool speaks.
//!
//! Only zsh and bash. direnv also supports fish, pwsh, tcsh, elvish, murex,
//! vim, gha, systemd, gzenv, and json; every one of those costs a formatter
//! and a hook nobody here runs. The escaping is byte-identical to direnv's,
//! because a dropped backslash breaks a shell in a way users blame on the
//! environment, not the tool.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const EnvDiff = @import("EnvDiff.zig");

pub const Kind = enum {
    bash,
    zsh,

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
    _ = kind;
    // Sorted so two runs of the same activation produce the same bytes. A
    // shell does not care, but a diff in a test does.
    const names = try gpa.alloc([]const u8, diff.next.count() + diff.prev.count());
    defer gpa.free(names);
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
        if (diff.next.get(key)) |value| {
            const escaped_key = try escape(gpa, key);
            const escaped_value = try escape(gpa, value);
            try writer.print("export {s}={s};", .{ escaped_key, escaped_value });
        } else {
            const escaped_key = try escape(gpa, key);
            try writer.print("unset {s};", .{escaped_key});
        }
    }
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
    const escaped_path = try escape(gpa, self_path);
    defer gpa.free(escaped_path);
    const template = switch (kind) {
        .zsh => zsh_hook,
        .bash => bash_hook,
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
    try testing.expect(Kind.detect("fish") == null);
}
