//! The shells this tool speaks.
//!
//! zsh, bash, and fish. direnv also supports pwsh, tcsh, elvish, murex, vim,
//! gha, systemd, gzenv, and json; every one of those costs a formatter and a
//! hook nobody here runs. Quoting comes from `stdx.shell`, byte-identical to
//! direnv's, because a dropped backslash breaks a shell in a way users blame
//! on the environment, not the tool.

const std = @import("std");
const assert = std.debug.assert;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const Writer = Io.Writer;
const mem = std.mem;
const Allocator = mem.Allocator;

const stdx = @import("stdx");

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

pub fn writeExport(writer: *Writer, arena: Allocator, kind: Kind, diff: *const EnvDiff) !void {
    // Everything here is a small string with the same lifetime: one line of
    // shell, owned by the caller's arena.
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
            .bash, .zsh => try writePosixVar(writer, key, value),
            .fish => try writeFishVar(writer, key, value),
        }
    }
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

    var arena_allocator: ArenaAllocator = .init(gpa);
    defer arena_allocator.deinit();

    var buffer: [256]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    try writeExport(&writer, arena_allocator.allocator(), .fish, &diff);
    try testing.expectEqualStrings(
        "set -x -g 'FOO' 'a b';set -e -g 'GONE';set -x -g PATH '/a' '/b';",
        writer.buffered(),
    );
}
