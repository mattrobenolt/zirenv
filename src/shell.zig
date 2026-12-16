//! The shells this tool speaks.
//!
//! direnv's `shell_*.go` files are the reference for every formatter here.
//! Quoting comes from `stdx.shell` where the dialect matches, and is ported
//! from direnv otherwise, because a dropped backslash breaks a shell in a way
//! users blame on the environment, not the tool.

const std = @import("std");
const assert = std.debug.assert;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const Writer = Io.Writer;
const mem = std.mem;
const Allocator = mem.Allocator;

const stdx = @import("stdx");

const EnvDiff = @import("EnvDiff.zig");
const stdio = @import("stdio.zig");

pub const Kind = enum {
    bash,
    zsh,
    fish,
    pwsh,
    tcsh,
    elvish,
    murex,
    vim,
    gha,
    systemd,

    /// `$0` arrives as the shell's name, sometimes with a leading dash.
    pub fn detect(target: []const u8) ?Kind {
        const base = Io.Dir.path.basename(target);
        const name = if (base.len > 0 and base[0] == '-') base[1..] else base;
        return std.meta.stringToEnum(Kind, name);
    }
};

/// `vim`, `gha`, and `systemd` consume an export or dump and have no hook.
/// direnv refuses `hook` for them; its three messages are kept verbatim.
pub fn hookUnsupportedMessage(kind: Kind) ?[]const u8 {
    return switch (kind) {
        .vim => "this feature is not supported. Install the direnv.vim plugin instead",
        .gha => "Hook not implemented for GitHub Actions shell",
        .systemd => "this feature is not supported",
        else => null,
    };
}

/// One shell word for bash or zsh, allocated for callers that build the
/// surrounding text themselves. `writePosixVar` streams the same quoting.
pub fn escape(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return quoteOwned(arena, .bash, text);
}

/// The fish spelling of `escape`.
pub fn fishEscape(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return quoteOwned(arena, .fish, text);
}

fn quoteOwned(
    arena: Allocator,
    dialect: stdx.shell.Dialect,
    text: []const u8,
) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    defer out.deinit();
    stdx.shell.quote(dialect, &out.writer, text) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn writeExport(
    io: Io,
    writer: *Writer,
    arena: Allocator,
    kind: Kind,
    diff: *const EnvDiff,
) !void {
    // Everything here is a small string with the same lifetime: one line of
    // shell, owned by the caller's arena.
    // Sorted so two runs of the same activation produce the same bytes. A
    // shell does not care, but a diff in a test does.
    const names = try sortedNames(arena, diff);
    switch (kind) {
        // Go's json.Encoder encodes a map in one object, sorted by key.
        .elvish, .murex => return writeJsonExport(writer, names, diff),
        else => {},
    }
    for (names) |key| {
        // tcsh's direnv escape table writes a newline as `\n` outside quotes;
        // tcsh's eval turns that into `n`, so the plain newline-separated watch
        // list cannot survive the round trip. The compressed DIRENV_WATCHES
        // blob is base64url and does, and zirenv's staleness check reads it;
        // the tcsh hook never reads the text list.
        if (kind == .tcsh and mem.eql(u8, key, "DIRENV_WATCHES_TEXT")) continue;
        try writeVariable(io, writer, kind, key, diff.next.get(key));
    }
}

/// `dump SHELL`: the whole environment, not a diff. Values are always
/// present, so no shell receives an unset.
pub fn writeDump(
    io: Io,
    writer: *Writer,
    arena: Allocator,
    kind: Kind,
    env: *const std.process.Environ.Map,
) !void {
    const names = try arena.alloc([]const u8, env.count());
    for (env.keys(), 0..) |key, index| names[index] = key;
    mem.sort([]const u8, names, {}, lessThan);
    switch (kind) {
        .elvish, .murex => return writeJsonEnv(writer, names, env),
        else => {},
    }
    for (names) |key| {
        try writeVariable(io, writer, kind, key, env.get(key));
    }
}

fn writeJsonEnv(
    writer: *Writer,
    names: []const []const u8,
    env: *const std.process.Environ.Map,
) !void {
    try writer.writeByte('{');
    for (names, 0..) |key, index| {
        if (index != 0) try writer.writeByte(',');
        try writeGoJsonString(writer, key);
        try writer.writeByte(':');
        try writeGoJsonString(writer, env.get(key).?);
    }
    try writer.writeAll("}\n");
}

/// One assignment for any shell. `writeExport` uses this for every target
/// except the JSON dialects; `writePwd` uses it for `DIRENV_PWD`.
pub fn writeVariable(
    io: Io,
    writer: *Writer,
    kind: Kind,
    key: []const u8,
    value: ?[]const u8,
) !void {
    switch (kind) {
        .bash, .zsh => try writePosixVar(writer, key, value),
        .fish => try writeFishVar(writer, key, value),
        .pwsh => try writePwshVar(writer, key, value),
        .tcsh => try writeTcshVar(writer, key, value),
        .elvish, .murex => try writeJsonVar(writer, key, value),
        .vim => try writeVimVar(writer, key, value),
        .gha => try writeGhaVar(io, writer, key, value),
        .systemd => try writeSystemdVar(writer, key, value),
    }
}

fn sortedNames(arena: Allocator, diff: *const EnvDiff) Allocator.Error![][]const u8 {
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
    return names[0..count];
}

fn writePosixVar(writer: *Writer, key: []const u8, value: ?[]const u8) !void {
    if (value) |text| {
        try writer.print("export {f}={f};", .{
            stdx.shell.word(.bash, key),
            stdx.shell.word(.bash, text),
        });
    } else {
        try writer.print("unset {f};", .{stdx.shell.word(.bash, key)});
    }
}

/// `PATH` is a list in fish, not a colon-separated string, so it is the one
/// variable direnv's formatter splits. Everything else is a quoted scalar.
fn writeFishVar(writer: *Writer, key: []const u8, value: ?[]const u8) !void {
    if (value) |text| {
        if (mem.eql(u8, key, "PATH")) {
            try writer.writeAll("set -x -g PATH");
            var parts = mem.splitScalar(u8, text, ':');
            while (parts.next()) |part| {
                try writer.print(" {f}", .{stdx.shell.word(.fish, part)});
            }
            try writer.writeByte(';');
            return;
        }
        try writer.print("set -x -g {f} {f};", .{
            stdx.shell.word(.fish, key),
            stdx.shell.word(.fish, text),
        });
    } else {
        try writer.print("set -e -g {f};", .{stdx.shell.word(.fish, key)});
    }
}

// ---------------------------------------------------------------------------
// PowerShell
// ---------------------------------------------------------------------------

fn writePwshVar(writer: *Writer, key: []const u8, value: ?[]const u8) !void {
    // direnv skips empty key names outright; the placeholders in the escape
    // helpers are the second half of that defence.
    if (key.len == 0) return;
    if (value) |text| {
        try writer.writeAll("${env:");
        try writePwshEnvKey(writer, key);
        try writer.writeAll("}='");
        try writePwshVerbatim(writer, text);
        try writer.writeAll("';");
    } else {
        try writer.writeAll("Remove-Item -LiteralPath 'env:/");
        try writePwshVerbatimEnvKey(writer, key);
        try writer.writeAll("';");
    }
}

/// PowerShell variable names in `${env:...}` cannot contain `*?:=[]`; those
/// become `\xHH`. Braces are escaped with a backtick.
fn writePwshEnvKey(writer: *Writer, key: []const u8) !void {
    if (key.len == 0) return writer.writeAll("__DiReNv_UnReAcHaBlE__");
    for (key) |byte| switch (byte) {
        '*', ':', '=', '?', '[', ']' => try writer.print("\\x{x:0>2}", .{byte}),
        '{' => try writer.writeAll("`{"),
        '}' => try writer.writeAll("`}"),
        else => try writer.writeByte(byte),
    };
}

/// Inside a verbatim string, the only escape is doubling a single quote.
fn writePwshVerbatim(writer: *Writer, text: []const u8) !void {
    for (text) |byte| switch (byte) {
        '\'' => try writer.writeAll("''"),
        else => try writer.writeByte(byte),
    };
}

fn writePwshVerbatimEnvKey(writer: *Writer, key: []const u8) !void {
    if (key.len == 0) return writer.writeAll("__DiReNv_UnReAcHaBlE__");
    return writePwshVerbatim(writer, key);
}

// ---------------------------------------------------------------------------
// tcsh
// ---------------------------------------------------------------------------

fn writeTcshVar(writer: *Writer, key: []const u8, value: ?[]const u8) !void {
    if (value) |text| {
        if (mem.eql(u8, key, "PATH")) {
            // tcsh keeps PATH as the `path` list; direnv spells it `set path`.
            try writer.writeAll("set path = (");
            var parts = mem.splitScalar(u8, text, ':');
            while (parts.next()) |part| {
                try writer.writeByte(' ');
                try writeTcshEscaped(writer, part);
            }
            try writer.writeAll(" );");
            return;
        }
        try writer.writeAll("setenv ");
        try writeTcshEscaped(writer, key);
        try writer.writeByte(' ');
        try writeTcshEscaped(writer, text);
        try writer.writeAll(" ;");
    } else {
        try writer.writeAll("unsetenv ");
        try writeTcshEscaped(writer, key);
        try writer.writeAll(" ;");
    }
}

fn writeTcshQuoted(writer: *Writer, byte: u8) !void {
    try writer.writeByte('"');
    try writer.writeByte(byte);
    try writer.writeByte('"');
}

/// Port of direnv's tcsh escape table. The `<=` cases at the end of direnv's
/// switch are unreachable for bytes already classified by the earlier cases;
/// this spelling keeps the same result for every byte.
pub fn writeTcshEscaped(writer: *Writer, text: []const u8) !void {
    if (text.len == 0) return writer.writeAll("''");
    for (text) |byte| {
        if (byte == 6) {
            try writer.print("\\x{x:0>2}", .{byte});
        } else if (byte == 9) {
            try writer.writeAll("\\t");
        } else if (byte == 10) {
            try writer.writeAll("\\n");
        } else if (byte == 13) {
            try writer.writeAll("\\r");
        } else if (byte == 32) {
            try writer.writeAll("\\ ");
        } else if (byte <= 31) {
            try writer.print("\\x{x:0>2}", .{byte});
        } else if (byte <= 38) {
            try writeTcshQuoted(writer, byte);
        } else if (byte == 39) {
            try writer.writeAll("\\'");
        } else if (byte <= 43) {
            try writeTcshQuoted(writer, byte);
        } else if (byte <= 57) {
            try writer.writeByte(byte);
        } else if (byte <= 63) {
            try writeTcshQuoted(writer, byte);
        } else if (byte <= 90) {
            try writer.writeByte(byte);
        } else if (byte == 91) {
            try writeTcshQuoted(writer, byte);
        } else if (byte == 92) {
            try writer.writeAll("\\\\");
        } else if (byte == 95) {
            try writer.writeByte(byte);
        } else if (byte <= 122) {
            try writer.writeByte(byte);
        } else if (byte <= 126) {
            try writeTcshQuoted(writer, byte);
        } else {
            try writer.print("\\x{x:0>2}", .{byte});
        }
    }
}

// ---------------------------------------------------------------------------
// vim
// ---------------------------------------------------------------------------

fn writeVimVar(writer: *Writer, key: []const u8, value: ?[]const u8) !void {
    try writer.writeAll("call setenv(");
    try writeVimEscaped(writer, key);
    if (value) |text| {
        try writer.writeByte(',');
        try writeVimEscaped(writer, text);
    } else {
        try writer.writeAll(",v:null");
    }
    try writer.writeAll(")\n");
}

/// direnv's vim formatter wraps the value in single quotes after doubling
/// quotes and replacing newlines with a literal `\n`.
fn writeVimEscaped(writer: *Writer, text: []const u8) !void {
    try writer.writeByte('\'');
    for (text) |byte| switch (byte) {
        '\n' => try writer.writeAll("\\n"),
        '\'' => try writer.writeAll("''"),
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('\'');
}

// ---------------------------------------------------------------------------
// gha
// ---------------------------------------------------------------------------

const gha_prefix = "ghadelimiter_";
const gha_delimiter_len = gha_prefix.len + 32;

const GhaDelimiter = struct {
    buffer: [gha_delimiter_len]u8,

    fn init(io: Io) GhaDelimiter {
        var self: GhaDelimiter = undefined;
        @memcpy(self.buffer[0..gha_prefix.len], gha_prefix);
        var random: [16]u8 = undefined;
        io.random(&random);
        const hex = std.fmt.bytesToHex(random, .lower);
        @memcpy(self.buffer[gha_prefix.len..], hex[0..]);
        return self;
    }

    fn slice(self: *const GhaDelimiter) []const u8 {
        return self.buffer[0..];
    }
};

fn writeGhaVar(io: Io, writer: *Writer, key: []const u8, value: ?[]const u8) !void {
    if (!isGhaKey(key)) {
        stdio.err.print("direnv: Skipping invalid environment variable key: {s}\n", .{key});
        return;
    }
    // GitHub Actions cannot unset a variable from GITHUB_ENV; direnv leaves
    // unset entries out and lets `> $GITHUB_ENV` replace the file.
    const text = value orelse return;
    var delimiter: GhaDelimiter = .init(io);
    if (mem.find(u8, key, delimiter.slice()) != null or
        mem.find(u8, text, delimiter.slice()) != null)
    {
        stdio.err.print(
            "direnv: Delimiter collision detected for key {s}, regenerating delimiter\n",
            .{key},
        );
        delimiter = .init(io);
        if (mem.find(u8, key, delimiter.slice()) != null or
            mem.find(u8, text, delimiter.slice()) != null)
        {
            return error.DelimiterCollision;
        }
    }
    try writer.print("{s}<<{s}\n{s}\n{s}\n", .{
        key,
        delimiter.slice(),
        text,
        delimiter.slice(),
    });
}

fn isGhaKey(key: []const u8) bool {
    if (key.len == 0) return false;
    if (!isAsciiAlpha(key[0]) and key[0] != '_') return false;
    for (key[1..]) |byte| {
        if (!isAsciiAlpha(byte) and !isAsciiDigit(byte) and byte != '_') return false;
    }
    return true;
}

fn isAsciiAlpha(byte: u8) bool {
    return (byte >= 'A' and byte <= 'Z') or (byte >= 'a' and byte <= 'z');
}

fn isAsciiDigit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

// ---------------------------------------------------------------------------
// systemd
// ---------------------------------------------------------------------------

fn writeSystemdVar(writer: *Writer, key: []const u8, value: ?[]const u8) !void {
    // systemd's EnvironmentFile has no unset; direnv skips nil values.
    const text = value orelse return;
    try writer.print("{s}=", .{key});
    try writeSystemdValue(writer, text);
    try writer.writeByte('\n');
}

/// Port of direnv's sanitizeValue: values with no special characters are
/// written bare; otherwise a value already wrapped in one kind of quote is
/// re-wrapped and its inner quotes escaped, and anything else is wrapped in
/// double quotes.
fn writeSystemdValue(writer: *Writer, value: []const u8) !void {
    if (mem.findAny(u8, value, "\n\\\"'") == null) {
        try writer.writeAll(value);
        return;
    }
    if (cutEncapsulated(value, "'")) |inner| {
        try writer.writeByte('\'');
        try writeReplaced(writer, inner, '\'', "\\'");
        try writer.writeByte('\'');
        return;
    }
    const inner = cutEncapsulated(value, "\"") orelse value;
    try writer.writeByte('"');
    try writeReplaced(writer, inner, '"', "\\\"");
    try writer.writeByte('"');
}

fn cutEncapsulated(value: []const u8, quote: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, value, quote)) return null;
    const without_prefix = value[quote.len..];
    if (!mem.endsWith(u8, without_prefix, quote)) return null;
    return without_prefix[0 .. without_prefix.len - quote.len];
}

fn writeReplaced(writer: *Writer, text: []const u8, needle: u8, replacement: []const u8) !void {
    var start: usize = 0;
    for (text, 0..) |byte, index| {
        if (byte != needle) continue;
        try writer.writeAll(text[start..index]);
        try writer.writeAll(replacement);
        start = index + 1;
    }
    try writer.writeAll(text[start..]);
}

// ---------------------------------------------------------------------------
// elvish and murex: JSON
// ---------------------------------------------------------------------------

fn writeJsonExport(writer: *Writer, names: []const []const u8, diff: *const EnvDiff) !void {
    try writer.writeByte('{');
    for (names, 0..) |key, index| {
        if (index != 0) try writer.writeByte(',');
        try writeGoJsonString(writer, key);
        try writer.writeByte(':');
        if (diff.next.get(key)) |value| {
            try writeGoJsonString(writer, value);
        } else {
            try writer.writeAll("null");
        }
    }
    try writer.writeAll("}\n");
}

fn writeJsonVar(writer: *Writer, key: []const u8, value: ?[]const u8) !void {
    try writer.writeByte('{');
    try writeGoJsonString(writer, key);
    try writer.writeByte(':');
    if (value) |text| {
        try writeGoJsonString(writer, text);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll("}\n");
}

/// Go's `encoding/json` string encoder: control bytes use `\u00XX`, `<`, `>`,
/// and `&` are escaped because Encoder leaves HTML escaping on, U+2028 and
/// U+2029 are escaped, and invalid UTF-8 becomes `\ufffd`.
fn writeGoJsonString(writer: *Writer, text: []const u8) !void {
    try writer.writeByte('"');
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte < 0x80) {
            try writeGoJsonAscii(writer, byte);
            index += 1;
            continue;
        }
        const length = std.unicode.utf8ByteSequenceLength(byte) catch {
            try writer.writeAll("\\ufffd");
            index += 1;
            continue;
        };
        if (index + length > text.len or
            !std.unicode.utf8ValidateSlice(text[index .. index + length]))
        {
            try writer.writeAll("\\ufffd");
            index += 1;
            continue;
        }
        if (length == 3 and byte == 0xe2 and text[index + 1] == 0x80 and
            (text[index + 2] == 0xa8 or text[index + 2] == 0xa9))
        {
            const digit: u8 = if (text[index + 2] == 0xa8) '8' else '9';
            try writer.print("\\u202{c}", .{digit});
        } else {
            try writer.writeAll(text[index .. index + length]);
        }
        index += length;
    }
    try writer.writeByte('"');
}

fn writeGoJsonAscii(writer: *Writer, byte: u8) !void {
    switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        '<' => try writer.writeAll("\\u003c"),
        '>' => try writer.writeAll("\\u003e"),
        '&' => try writer.writeAll("\\u0026"),
        0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try writer.print("\\u00{x:0>2}", .{byte}),
        else => try writer.writeByte(byte),
    }
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return mem.lessThan(u8, left, right);
}

// ---------------------------------------------------------------------------
// hooks
// ---------------------------------------------------------------------------

/// The hook is evaluated once in the shell's rc file. Two jobs: run the export
/// on a directory change or a stale watch, and do nothing at all otherwise.
///
/// `__direnv_stale` is the whole performance story. On the common path it
/// compares `$PWD` and a handful of mtimes using shell builtins, so the prompt
/// costs no process at all. direnv forks a Go binary on every prompt to make
/// the same decision.
pub fn hook(
    gpa: Allocator,
    kind: Kind,
    self_path: []const u8,
) (Allocator.Error || error{HookNotSupported})![]const u8 {
    if (hookUnsupportedMessage(kind) != null) return error.HookNotSupported;
    const escaped_path = switch (kind) {
        .zsh, .bash => try escape(gpa, self_path),
        .fish => try fishEscape(gpa, self_path),
        .pwsh, .elvish => try quoteSingleOwned(gpa, self_path),
        // murex has no escape inside a quoted string and direnv embeds the path
        // in double quotes; tcsh's alias keeps it raw as direnv does.
        .tcsh, .murex => try gpa.dupe(u8, self_path),
        .vim, .gha, .systemd => unreachable,
    };
    defer gpa.free(escaped_path);
    const template = switch (kind) {
        .zsh => zsh_hook,
        .bash => bash_hook,
        .fish => fish_hook,
        .pwsh => pwsh_hook,
        .tcsh => tcsh_hook,
        .elvish => elvish_hook,
        .murex => murex_hook,
        .vim, .gha, .systemd => unreachable,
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

/// PowerShell verbatim strings and Elvish raw strings both spell a single
/// quote as `''`.
fn quoteSingleOwned(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    defer out.deinit();
    for (text) |byte| {
        if (byte == '\'') {
            out.writer.writeAll("''") catch return error.OutOfMemory;
        } else {
            out.writer.writeByte(byte) catch return error.OutOfMemory;
        }
    }
    return out.toOwnedSlice();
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

// PowerShell can compare `$PWD` and each watch's LastWriteTimeUtc with
// in-process cmdlets and .NET calls. The prompt wrapper is what notices a
// watched file changing while the directory stands still; LocationChangedAction
// keeps direnv's cd-time load. `$env:PWD` is kept in sync because PowerShell
// does not update it on Set-Location, and zirenv records the shell's spelling
// of the working directory.
const pwsh_hook =
    \\
    \\using namespace System;
    \\using namespace System.Management.Automation;
    \\
    \\$ps = $PSVersionTable.PSVersion
    \\if ($ps.Major -lt 7 -or ($ps.Major -eq 7 -and $ps.Minor -lt 2)) {
    \\    throw ("direnv: PowerShell version $ps " +
    \\        "does not meet the minimum required version 7.2!")
    \\}
    \\
    \\function global:__direnv_stale {
    \\    if (-not $env:DIRENV_STAMP -or -not $env:DIRENV_PWD) { return $true }
    \\    if ($PWD.Path -cne $env:DIRENV_PWD) { return $true }
    \\    $stamp = [System.IO.File]::GetLastWriteTimeUtc($env:DIRENV_STAMP)
    \\    if ($stamp.Year -lt 1970) { return $true }
    \\    foreach ($line in ($env:DIRENV_WATCHES_TEXT -split "`n")) {
    \\        if (-not $line) { continue }
    \\        $path = $line.Substring(1)
    \\        $exists = Test-Path -LiteralPath $path
    \\        if ($line.StartsWith('+')) {
    \\            if (-not $exists) { return $true }
    \\            if ([System.IO.File]::GetLastWriteTimeUtc($path) -gt $stamp) { return $true }
    \\        } elseif ($exists) {
    \\            return $true
    \\        }
    \\    }
    \\    return $false
    \\}
    \\function global:__direnv_export {
    \\    $env:PWD = $PWD.Path
    \\    $export = (& '__DIRENV_SELF__' export pwsh) -join [Environment]::NewLine
    \\    if ($export) { Invoke-Expression -Command $export }
    \\}
    \\function global:__direnv_hook {
    \\    if (__direnv_stale) { __direnv_export }
    \\}
    \\if (-not $global:__zirenv_location_hooked) {
    \\    $global:__zirenv_location_hooked = $true
    \\    $locationHook = [EventHandler[LocationChangedEventArgs]] {
    \\        param([object] $source, [LocationChangedEventArgs] $eventArgs)
    \\        end { __direnv_hook }
    \\    }
    \\    $current = $ExecutionContext.SessionState.InvokeCommand.LocationChangedAction
    \\    if ($current) {
    \\        $ExecutionContext.SessionState.InvokeCommand.LocationChangedAction = `
    \\            [Delegate]::Combine($current, $locationHook)
    \\    } else {
    \\        $ExecutionContext.SessionState.InvokeCommand.LocationChangedAction = $locationHook
    \\    }
    \\}
    \\if (-not $global:__zirenv_prompt_hooked) {
    \\    $global:__zirenv_prompt_hooked = $true
    \\    $global:__zirenv_previous_prompt = $function:prompt
    \\    function global:prompt {
    \\        __direnv_hook
    \\        if ($global:__zirenv_previous_prompt) {
    \\            & $global:__zirenv_previous_prompt
    \\        } else {
    \\            "PS $($executionContext.SessionState.Path.CurrentLocation)" +
    \\                "$('>' * ($nestedPromptLevel + 1)) "
    \\        }
    \\    }
    \\}
    \\
;

// tcsh's `-M` file inquiry operator reads a file's mtime in-process, so the
// stale check stays fork-free; `-M` has whole-second precision. The
// newline-separated watch list cannot survive
// tcsh's quoting, so zirenv writes a tcsh array next to DIRENV_STAMP and the
// hook sources it; `source` is a builtin. The alias body uses backslash
// continuations because tcsh aliases cannot contain literal newlines.
const tcsh_hook =
    \\
    \\alias precmd 'set __s = 0;\
    \\if ( ! $?DIRENV_STAMP ) setenv DIRENV_STAMP "";\
    \\if ( ! $?DIRENV_PWD ) setenv DIRENV_PWD "";\
    \\set __t = "$DIRENV_STAMP";\
    \\if ( "$__t" == "" ) set __s = 1;\
    \\if ( "$cwd" != "$DIRENV_PWD" ) set __s = 1;\
    \\if ( ! -e "$__t" ) set __s = 1;\
    \\set __w = ( "+" );\
    \\if ( -r "${__t}.tcsh" ) source "${__t}.tcsh";\
    \\if ( ! -r "${__t}.tcsh" ) set __s = 1;\
    \\foreach __e ($__w);\
    \\  set __p = $__e:s/+//;\
    \\  if ( "$__e" =~ -* ) set __p = $__e:s/-//;\
    \\  if ( "$__e" =~ +* ) if ( "$__p" != "" ) if ( ! -e "$__p" ) set __s = 1;\
    \\  if ( "$__e" =~ +* ) if ( "$__p" != "" ) if ( -M "$__p" > -M "$__t" ) set __s = 1;\
    \\  if ( "$__e" =~ -* ) if ( "$__p" != "" ) if ( -e "$__p" ) set __s = 1;\
    \\end;\
    \\if ( $__s ) eval `__DIRENV_SELF__ export tcsh`'
    \\
;

// Elvish 0.21's os:stat deliberately does not expose timestamps ("timestamp
// fields are not exposed yet"), and no other builtin compares mtimes. Without
// an in-process mtime check the hook cannot both skip a fresh prompt and notice
// a touched watch, so it keeps direnv's per-prompt export. `edit:` only exists
// in interactive sessions; tests provide a minimal edit module to load this
// hook outside a tty.
const elvish_hook =
    \\
    \\## hook for zirenv
    \\set @edit:before-readline = $@edit:before-readline {
    \\  try {
    \\    var m = [('__DIRENV_SELF__' export elvish | from-json)]
    \\    if (> (count $m) 0) {
    \\      set m = (all $m)
    \\      keys $m | each { |k|
    \\        if $m[$k] {
    \\          set-env $k $m[$k]
    \\        } else {
    \\          unset-env $k
    \\        }
    \\      }
    \\    }
    \\  } catch e {
    \\    echo $e
    \\  }
    \\}
    \\
;

// Murex has no builtin stat either: globbing (`g`) and filtering (`f`) can
// test existence and type, but nothing exposes an mtime to compare against
// DIRENV_STAMP. Like direnv, run the export on every prompt; empty output is
// ignored by the `$exports != ""` guard.
const murex_hook =
    \\
    \\function __direnv_hook {
    \\  "__DIRENV_SELF__" export murex -> set exports
    \\  if { $exports != "" } {
    \\    $exports -> :json: formap key value {
    \\      if { is-null value } then {
    \\        !export "$key"
    \\      } else {
    \\        $value -> export "$key"
    \\      }
    \\    }
    \\  }
    \\}
    \\event: onPrompt direnv_hook=before {
    \\  __direnv_hook
    \\}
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
    try testing.expectEqual(Kind.pwsh, Kind.detect("-pwsh").?);
    try testing.expectEqual(Kind.tcsh, Kind.detect("tcsh").?);
    try testing.expectEqual(Kind.elvish, Kind.detect("elvish").?);
    try testing.expectEqual(Kind.murex, Kind.detect("murex").?);
    try testing.expectEqual(Kind.vim, Kind.detect("vim").?);
    try testing.expectEqual(Kind.gha, Kind.detect("gha").?);
    try testing.expectEqual(Kind.systemd, Kind.detect("systemd").?);
    try testing.expect(Kind.detect("nope") == null);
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

fn renderTestExport(
    arena: Allocator,
    kind: Kind,
    prev: []const struct { []const u8, []const u8 },
    next: []const struct { []const u8, []const u8 },
) ![]u8 {
    const gpa = testing.allocator;
    var diff: EnvDiff = .init(gpa);
    defer diff.deinit();
    for (prev) |pair| try diff.prev.put(pair[0], pair[1]);
    for (next) |pair| try diff.next.put(pair[0], pair[1]);

    var allocating: Writer.Allocating = .init(gpa);
    defer allocating.deinit();
    try writeExport(testing.io, &allocating.writer, arena, kind, &diff);
    return gpa.dupe(u8, allocating.written());
}

test "a fish export writes PATH as a list and erases removed names" {
    var arena_allocator: ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const out = try renderTestExport(
        arena_allocator.allocator(),
        .fish,
        &.{.{ "GONE", "x" }},
        &.{ .{ "PATH", "/a:/b" }, .{ "FOO", "a b" } },
    );
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "set -x -g 'FOO' 'a b';set -e -g 'GONE';set -x -g PATH '/a' '/b';",
        out,
    );
}

test "pwsh escapes env keys, verbatim values, and unsets" {
    var arena_allocator: ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const out = try renderTestExport(
        arena_allocator.allocator(),
        .pwsh,
        &.{.{ "GONE*KEY'", "x" }},
        &.{
            .{ "A*B", "star" },
            .{ "C:D", "colon" },
            .{ "Q?", "question" },
            .{ "OPEN[", "open" },
            .{ "CLOSE]", "close" },
            .{ "CURLY{", "curly" },
            .{ "BRACE}", "brace" },
            .{ "QUO'TE", "it's a\nline" },
            .{ "EMPTY", "" },
        },
    );
    defer testing.allocator.free(out);
    try testing.expect(mem.find(u8, out, "Remove-Item -LiteralPath 'env:/GONE*KEY''';") != null);
    try testing.expect(mem.find(u8, out, "${env:A\\x2aB}='star';") != null);
    try testing.expect(mem.find(u8, out, "${env:C\\x3aD}='colon';") != null);
    try testing.expect(mem.find(u8, out, "${env:Q\\x3f}='question';") != null);
    try testing.expect(mem.find(u8, out, "${env:OPEN\\x5b}='open';") != null);
    try testing.expect(mem.find(u8, out, "${env:CLOSE\\x5d}='close';") != null);
    try testing.expect(mem.find(u8, out, "${env:CURLY`{}='curly';") != null);
    try testing.expect(mem.find(u8, out, "${env:BRACE`}}='brace';") != null);
    try testing.expect(mem.find(u8, out, "${env:QUO'TE}='it''s a\nline';") != null);
    try testing.expect(mem.find(u8, out, "${env:EMPTY}='';") != null);
}

test "pwsh env key helper handles equals and the empty placeholder" {
    var allocating: Writer.Allocating = .init(testing.allocator);
    defer allocating.deinit();
    try writePwshEnvKey(&allocating.writer, "E=F");
    try testing.expectEqualStrings("E\\x3dF", allocating.written());
    try writePwshVerbatimEnvKey(&allocating.writer, "");
    try testing.expectEqualStrings("E\\x3dF__DiReNv_UnReAcHaBlE__", allocating.written());
}

test "tcsh escapes values and PATH like direnv" {
    var arena_allocator: ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const out = try renderTestExport(
        arena_allocator.allocator(),
        .tcsh,
        &.{.{ "GONE", "x" }},
        &.{
            .{ "FOO", "a b" },
            .{ "QUOTE", "it's" },
            .{ "DQUOTE", "a\"b" },
            .{ "BACKSLASH", "c:\\path" },
            .{ "UTF8", "héllo" },
            .{ "TAB", "a\tb" },
            .{ "NEWLINE", "a\nb" },
            .{ "CTRL", "\x01\x1f\x7f" },
            .{ "EMPTY", "" },
            .{ "PATH", "/a:/b::/c" },
        },
    );
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "setenv BACKSLASH c\":\"\\\\path ;" ++
            "setenv CTRL \\x01\\x1f\\x7f ;" ++
            "setenv DQUOTE a\"\"\"b ;" ++
            "setenv EMPTY '' ;" ++
            "setenv FOO a\\ b ;" ++
            "unsetenv GONE ;" ++
            "setenv NEWLINE a\\nb ;" ++
            "set path = ( /a /b '' /c );" ++
            "setenv QUOTE it\\'s ;" ++
            "setenv TAB a\\tb ;" ++
            "setenv UTF8 h\\xc3\\xa9llo ;",
        out,
    );
}

test "vim writes setenv and v:null with direnv's escaping" {
    var arena_allocator: ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const out = try renderTestExport(
        arena_allocator.allocator(),
        .vim,
        &.{.{ "GONE", "x" }},
        &.{
            .{ "FOO", "bar" },
            .{ "QUOTE", "it's" },
            .{ "NEWLINE", "a\nb" },
            .{ "EMPTY", "" },
        },
    );
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "call setenv('EMPTY','')\n" ++
            "call setenv('FOO','bar')\n" ++
            "call setenv('GONE',v:null)\n" ++
            "call setenv('NEWLINE','a\\nb')\n" ++
            "call setenv('QUOTE','it''s')\n",
        out,
    );
}

test "systemd sanitizes values and skips unsets" {
    var arena_allocator: ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const out = try renderTestExport(
        arena_allocator.allocator(),
        .systemd,
        &.{.{ "GONE", "x" }},
        &.{
            .{ "PLAIN", "value" },
            .{ "SPACE", "a b" },
            .{ "EMPTY", "" },
            .{ "SQ", "it's" },
            .{ "DQ", "a\"b" },
            .{ "ENC_SQ", "'quoted'" },
            .{ "ENC_DQ", "\"quoted\"" },
            .{ "NEWLINE", "one\ntwo" },
            .{ "BACKSLASH", "c:\\path" },
        },
    );
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "BACKSLASH=\"c:\\path\"\n" ++
            "DQ=\"a\\\"b\"\n" ++
            "EMPTY=\n" ++
            "ENC_DQ=\"quoted\"\n" ++
            "ENC_SQ='quoted'\n" ++
            "NEWLINE=\"one\ntwo\"\n" ++
            "PLAIN=value\n" ++
            "SPACE=a b\n" ++
            "SQ=\"it's\"\n",
        out,
    );
}

test "elvish and murex encode diffs as Go JSON with a trailing newline" {
    var arena_allocator: ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const out = try renderTestExport(
        arena_allocator.allocator(),
        .elvish,
        &.{.{ "GONE", "x" }},
        &.{
            .{ "A", "b" },
            .{ "HTML", "<tag>&\"" },
            .{ "UTF8", "héllo" },
            .{ "CTRL", "\x01\x7f\u{2028}" },
            .{ "EMPTY", "" },
        },
    );
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "{\"A\":\"b\",\"CTRL\":\"\\u0001\x7f\\u2028\",\"EMPTY\":\"\"," ++
            "\"GONE\":null,\"HTML\":\"\\u003ctag\\u003e\\u0026\\\"\",\"UTF8\":\"héllo\"}\n",
        out,
    );
}

test "gha blocks use a random delimiter and valid identifier keys" {
    var arena_allocator: ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const out = try renderTestExport(
        arena_allocator.allocator(),
        .gha,
        &.{.{ "GONE", "x" }},
        &.{ .{ "FOO", "bar" }, .{ "MULTI", "one\ntwo" } },
    );
    defer testing.allocator.free(out);
    // Unset GONE produces nothing; each value is a heredoc with 32 hex digits.
    try testing.expectStringStartsWith(out, "FOO<<ghadelimiter_");
    const first_end = mem.findScalar(u8, out, '\n').?;
    const delim = out["FOO<<".len..first_end];
    try testing.expectEqual(gha_delimiter_len, delim.len);
    for (delim[gha_prefix.len..]) |byte| {
        try testing.expect(std.ascii.isHex(byte));
    }
    const expected_first = try testing.allocator.print(
        "FOO<<{s}\nbar\n{s}\n",
        .{ delim, delim },
    );
    defer testing.allocator.free(expected_first);
    try testing.expectStringStartsWith(out, expected_first);
    try testing.expect(mem.find(u8, out, "MULTI<<ghadelimiter_") != null);
    try testing.expect(mem.find(u8, out, "\none\ntwo\nghadelimiter_") != null);
    try testing.expect(mem.find(u8, out, "GONE") == null);
    try testing.expect(isGhaKey("FOO"));
    try testing.expect(isGhaKey("_A1"));
    try testing.expect(!isGhaKey("1FOO"));
    try testing.expect(!isGhaKey("FOO-BAR"));
    try testing.expect(!isGhaKey(""));
}

test "export-only targets have no hook" {
    try testing.expectError(error.HookNotSupported, hook(testing.allocator, .vim, "/bin/zirenv"));
    try testing.expectError(error.HookNotSupported, hook(testing.allocator, .gha, "/bin/zirenv"));
    try testing.expectError(
        error.HookNotSupported,
        hook(testing.allocator, .systemd, "/bin/zirenv"),
    );
    try testing.expect(hookUnsupportedMessage(.vim) != null);
    try testing.expect(hookUnsupportedMessage(.gha) != null);
    try testing.expect(hookUnsupportedMessage(.systemd) != null);
    try testing.expect(hookUnsupportedMessage(.pwsh) == null);
    try testing.expect(hookUnsupportedMessage(.tcsh) == null);
}

test "writeVariable publishes DIRENV_PWD in every shell's syntax" {
    const Case = struct { kind: Kind, expected: []const u8 };
    const cases = [_]Case{
        .{ .kind = .bash, .expected = "export DIRENV_PWD=$'/tmp/proj';" },
        .{ .kind = .zsh, .expected = "export DIRENV_PWD=$'/tmp/proj';" },
        .{ .kind = .fish, .expected = "set -x -g 'DIRENV_PWD' '/tmp/proj';" },
        .{ .kind = .pwsh, .expected = "${env:DIRENV_PWD}='/tmp/proj';" },
        .{ .kind = .tcsh, .expected = "setenv DIRENV_PWD /tmp/proj ;" },
        .{ .kind = .elvish, .expected = "{\"DIRENV_PWD\":\"/tmp/proj\"}\n" },
        .{ .kind = .murex, .expected = "{\"DIRENV_PWD\":\"/tmp/proj\"}\n" },
        .{ .kind = .vim, .expected = "call setenv('DIRENV_PWD','/tmp/proj')\n" },
        .{ .kind = .systemd, .expected = "DIRENV_PWD=/tmp/proj\n" },
    };
    for (cases) |case| {
        var allocating: Writer.Allocating = .init(testing.allocator);
        defer allocating.deinit();
        try writeVariable(testing.io, &allocating.writer, case.kind, "DIRENV_PWD", "/tmp/proj");
        try testing.expectEqualStrings(case.expected, allocating.written());
    }
    var gha: Writer.Allocating = .init(testing.allocator);
    defer gha.deinit();
    try writeVariable(testing.io, &gha.writer, .gha, "DIRENV_PWD", "/tmp/proj");
    try testing.expectStringStartsWith(gha.written(), "DIRENV_PWD<<ghadelimiter_");
    try testing.expect(mem.find(u8, gha.written(), "\n/tmp/proj\nghadelimiter_") != null);
}

test "new interactive hooks embed the self path and their registration" {
    const gpa = testing.allocator;
    const Case = struct { kind: Kind, needle: []const u8 };
    const cases = [_]Case{
        .{ .kind = .pwsh, .needle = "LocationChangedAction" },
        .{ .kind = .tcsh, .needle = "alias precmd" },
        .{ .kind = .elvish, .needle = "edit:before-readline" },
        .{ .kind = .murex, .needle = "event: onPrompt" },
    };
    for (cases) |case| {
        const text = try hook(gpa, case.kind, "/tmp/zirenv");
        defer gpa.free(text);
        try testing.expect(mem.find(u8, text, "/tmp/zirenv") != null);
        try testing.expect(mem.find(u8, text, case.needle) != null);
    }
    // Single-quoted hook paths double the quote in PowerShell and Elvish.
    for ([_]Kind{ .pwsh, .elvish }) |kind| {
        const text = try hook(gpa, kind, "/tmp/zi'renv");
        defer gpa.free(text);
        try testing.expect(mem.find(u8, text, "/tmp/zi''renv") != null);
    }
}
