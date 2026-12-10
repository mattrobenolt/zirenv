//! Runs an rc in bash and hands back the environment it produced.
//!
//! This is the one place a second process is unavoidable: `.envrc` is a bash
//! script by definition. Everything around it is ours. direnv spends five
//! processes here (`stdlib`, `watch`, `log`, `dump`, and the bash child); we
//! spend one, because the stdlib is embedded, the watch list is a variable,
//! the log is a builtin, and the dump is `export -p` into a file.

const std = @import("std");
const stdlib_source = @import("stdlib.zig").text;
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const testing = std.testing;
const process = std.process;
const Config = @import("Config.zig");
const declare = @import("declare.zig");
const shell = @import("shell.zig");
const scan = @import("scan.zig");
const warn = @import("warn.zig");

pub const Outcome = struct {
    env: process.Environ.Map,
    /// The rc exited non-zero. The environment it produced is still returned,
    /// because direnv delivers the diff anyway: retrying on every prompt is
    /// worse than a half-applied environment.
    failed: bool,
};

pub const Error = error{ SpawnFailed, DumpFailed, TooManyFunctions } || Allocator.Error;

/// The name the rc sees. Kept from direnv so a script that checks it still
/// works.
const marker = "DIRENV_IN_ENVRC";

pub fn run(
    arena: Allocator,
    io: Io,
    config: *const Config,
    rc_path: []const u8,
    rc_contents: []const u8,
    previous: *const process.Environ.Map,
) Error!Outcome {
    const dump_path = try tempPath(arena, io);
    defer Io.Dir.cwd().deleteFile(io, dump_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.debug("remove dump: {s}", .{@errorName(err)}),
    };

    const libs = readLibs(arena, io, config) catch &.{};
    const skip_libs = try shouldSkipLibs(arena, rc_contents, libs);
    const script = try buildScript(arena, config, rc_path, rc_contents, libs, skip_libs);
    var child_env = try previous.clone(arena);
    child_env.put(marker, "1") catch return error.OutOfMemory;
    child_env.put("DIRENV_BASH", config.bash_path) catch return error.OutOfMemory;
    child_env.put("DIRENV_LOG_FORMAT", config.effectiveLogFormat()) catch return error.OutOfMemory;
    if (config.log_filter) |filter| {
        child_env.put("DIRENV_LOG_FILTER", filter) catch return error.OutOfMemory;
    }
    child_env.put("DIRENV_EXPORT_FILE", dump_path) catch return error.OutOfMemory;
    if (skip_libs) {
        child_env.put("DIRENV_SKIP_LIBS", "1") catch return error.OutOfMemory;
    }

    // "$1" is the rc and "$2" its directory: the bootstrap needs the directory
    // because it sources the rc from there, the way `source_env` does.
    const rc_dir = Io.Dir.path.dirname(rc_path) orelse ".";
    const argv: []const []const u8 = &.{
        config.bash_path,
        "-c",
        script,
        "direnv",
        rc_path,
        rc_dir,
    };
    var child = process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = config.work_dir },
        .environ_map = &child_env,
        .stdin = if (config.disable_stdin) .ignore else .inherit,
        .stdout = .ignore,
        .stderr = .inherit,
    }) catch return error.SpawnFailed;

    // Preformatted because the line is printed from the wait, after the
    // deadline passes. A path too long for the buffer loses the warning, not
    // the activation.
    var message_buffer: [1024]u8 = undefined;
    const message = if (config.warn_timeout.nanoseconds == 0)
        ""
    else
        mem.print(
            &message_buffer,
            "direnv: {s} is taking a while to execute. Use CTRL-C to give up.\n",
            .{rc_path},
        ) catch "";
    const term = warn.wait(io, &child, config.warn_timeout, message) catch return error.SpawnFailed;
    const failed = switch (term) {
        .exited => |code| code != 0,
        else => true,
    };

    // A missing dump means the shell died before the exit trap ran, which is
    // what `exit` inside an rc looks like. Keep the previous environment, as
    // direnv does, rather than unsetting everything.
    const text = Io.Dir.cwd().readFileAlloc(io, dump_path, arena, .limited(4 << 20)) catch {
        return .{ .env = try previous.clone(arena), .failed = failed };
    };
    const env = declare.parse(arena, text) catch {
        return .{ .env = try previous.clone(arena), .failed = failed };
    };
    return .{ .env = env, .failed = failed };
}

/// The stdlib is 44 KB of functions a plain `export FOO=bar` never calls. When
/// the rc names none of them, a ten-line bootstrap replaces it: source the rc
/// in its own directory and dump `export -p` through the same trap.
fn buildScript(
    arena: Allocator,
    config: *const Config,
    rc_path: []const u8,
    rc_contents: []const u8,
    libs: []const []const u8,
    skip_libs: bool,
) ![]const u8 {
    const is_dotenv = mem.eql(u8, Io.Dir.path.basename(rc_path), ".env");
    const prelude = if (config.strict_env) "set -euo pipefail\n" else "";

    var body: []const u8 = stdlib_source;
    var subset: ?[]const u8 = null;
    if (!is_dotenv and !scan.needsEverything(rc_contents)) {
        switch (try stdlibSubset(arena, rc_contents, libs, skip_libs)) {
            .bootstrap => {
                // Nothing the stdlib defines is reachable, so the bootstrap is
                // smaller than the smallest useful subset.
                return arena.print("{s}{s}", .{ prelude, bootstrap_script });
            },
            .subset => |text| {
                subset = text;
                body = text;
            },
            .full => {},
        }
    }
    defer if (subset) |text| arena.free(text);

    // The stdlib is spliced in, not fetched by `eval "$(...)"`: one parse, one
    // process. The path inside it is escaped once, here.
    const escaped_self = try shell.escape(arena, config.self_path);
    defer arena.free(escaped_self);
    const rendered = try mem.replaceOwned(
        u8,
        arena,
        body,
        "__DIRENV_SELF__",
        escaped_self,
    );
    defer arena.free(rendered);
    const function_name = if (is_dotenv) "dotenv" else "source_env";

    return arena.print("{s}{s}\n__main__ {s} \"$1\"\n", .{ prelude, rendered, function_name });
}

const bootstrap_script =
    \\exec 1>&2
    \\log_status() {
    \\  [[ -n ${DIRENV_LOG_FORMAT-} ]] || return 0
    \\  if [[ -n ${DIRENV_LOG_FILTER-} ]] && ! [[ $* =~ $DIRENV_LOG_FILTER ]]; then
    \\    return 0
    \\  fi
    \\  builtin printf "${DIRENV_LOG_FORMAT}\n" "$*" >&2
    \\}
    \\__direnv_dump() {
    \\  local ret=$?
    \\  export -p >"${DIRENV_EXPORT_FILE:?}"
    \\  trap - EXIT
    \\  exit "$ret"
    \\}
    \\trap __direnv_dump EXIT
    \\cd -- "$2" || exit
    \\__rc=$1
    \\if [[ -n ${HOME-} && $__rc == "$HOME"/* ]]; then
    \\  __rc="~/${__rc#"$HOME"/}"
    \\fi
    \\log_status "loading $__rc"
    \\. "$1"
    \\
;

const Stdlib = union(enum) {
    /// Nothing the library defines is reachable: source the rc directly.
    bootstrap,
    /// Only these functions are reachable; the caller owns the text.
    subset: []const u8,
    /// A reachable function evaluates text the scan cannot read, so every
    /// function stays.
    full,
};

/// The stdlib reduced to the functions this rc can reach.
fn stdlibSubset(
    arena: Allocator,
    rc_contents: []const u8,
    libs: []const []const u8,
    skip_libs: bool,
) scan.ClosureError!Stdlib {
    const list = try scan.functions(arena, stdlib_source);
    defer arena.free(list);

    var roots: std.ArrayList([]const u8) = .empty;
    defer roots.deinit(arena);
    for (list) |function| {
        if (scan.mentions(rc_contents, function.name)) try roots.append(arena, function.name);
    }
    if (roots.items.len == 0 and skip_libs) return .bootstrap;
    try roots.append(arena, "__main__");
    try roots.append(arena, "source_env");
    if (!skip_libs) try appendLibNames(arena, &roots, list, libs);

    if (try scan.closureEvals(list, roots.items)) return .full;
    return .{ .subset = try scan.emitClosure(arena, stdlib_source, list, roots.items) };
}

/// Every name the stdlib defines that appears anywhere in a library that is
/// about to be sourced. One word pass over the library, then a lookup per name.
fn appendLibNames(
    arena: Allocator,
    roots: *std.ArrayList([]const u8),
    list: []const scan.Function,
    libs: []const []const u8,
) Allocator.Error!void {
    var words: scan.StringSet = .empty;
    defer words.deinit(arena);
    for (libs) |lib| {
        var one = try scan.wordSet(arena, lib);
        defer one.deinit(arena);
        var iterator = one.keyIterator();
        while (iterator.next()) |word| {
            try words.put(arena, word.*, {});
        }
    }
    for (list) |function| {
        if (words.contains(function.name)) try roots.append(arena, function.name);
    }
}

fn readLibs(arena: Allocator, io: Io, config: *const Config) Allocator.Error![]const []const u8 {
    var libs: std.ArrayList([]const u8) = .empty;
    const lib_dir = try Io.Dir.path.join(arena, &.{ config.conf_dir, "lib" });
    var dir = Io.Dir.cwd().openDir(io, lib_dir, .{ .iterate = true }) catch
        return libs.toOwnedSlice(arena);
    defer dir.close(io);

    var iterator = dir.iterate();
    while (iterator.next(io) catch return libs.toOwnedSlice(arena)) |entry| {
        if (!mem.endsWith(u8, entry.name, ".sh")) continue;
        const path = try Io.Dir.path.join(arena, &.{ lib_dir, entry.name });
        // Home-manager installs a shim as `lib/flake-env.sh` pointing into the
        // nix store. The iterator reports the link, not its target, so stat
        // through it before deciding this is a library.
        const stat = Io.Dir.cwd().statFile(io, path, .{}) catch continue;
        if (stat.kind != .file) continue;
        const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(8 << 20)) catch continue;
        try libs.append(arena, text);
    }
    return libs.toOwnedSlice(arena);
}

fn shouldSkipLibs(
    arena: Allocator,
    rc_contents: []const u8,
    libs: []const []const u8,
) Allocator.Error!bool {
    if (scan.needsEverything(rc_contents)) return false;
    for (libs) |lib| {
        const names = try scan.functionNames(arena, lib);
        defer arena.free(names);
        if (scan.mentionsAny(rc_contents, names)) return false;
    }
    return true;
}

/// A dump file keeps a background process that inherits fd 3 from blocking the
/// read, which a pipe does not.
fn tempPath(arena: Allocator, io: Io) Allocator.Error![]const u8 {
    var random: [8]u8 = undefined;
    io.random(&random);
    return arena.print("/tmp/direnv-export-{x}.env", .{random});
}

test "a plain rc gets the bootstrap, not the stdlib" {
    const script = try scriptFor("export FOO=bar\n", false);
    defer testing.allocator.free(script);
    try testing.expect(mem.find(u8, script, "use_flake") == null);
    try testing.expect(mem.find(u8, script, "__direnv_dump") != null);
    try testing.expect(mem.find(u8, script, "cd -- \"$2\"") != null);
    // A plain rc still says what it is loading, as direnv does.
    try testing.expect(mem.find(u8, script, "log_status \"loading $__rc\"") != null);
}

test "a strict rc gets errexit before anything else" {
    const script = try scriptFor("export A=1\n", true);
    defer testing.allocator.free(script);
    try testing.expect(mem.startsWith(u8, script, "set -euo pipefail\n"));
}

test "a .env file always gets the full stdlib" {
    const gpa = testing.allocator;
    var arena_allocator: ArenaAllocator = .init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    var env: process.Environ.Map = .init(arena);
    var config: Config = try testConfig(arena, testing.io, &env);
    const script = try buildScript(arena, &config, "/repo/.env", "A=1\n", &.{}, true);
    try testing.expect(mem.endsWith(u8, script, "__main__ dotenv \"$1\"\n"));
}

test "an rc that calls a stdlib function gets only what it reaches" {
    const script = try scriptFor("PATH_add bin\n", false);
    defer testing.allocator.free(script);
    try testing.expect(mem.endsWith(u8, script, "__main__ source_env \"$1\"\n"));
    try testing.expect(mem.find(u8, script, "PATH_add() {") != null);
    try testing.expect(mem.find(u8, script, "expand_path() {") != null);
    // 45.8 KB is the whole library; this rc reaches a twelfth of it.
    try testing.expect(script.len < 12000);
    try testing.expect(mem.find(u8, script, "use_flake") == null);
}

test "an rc that reads another file gets the full stdlib" {
    const script = try scriptFor("source_env_if_exists .envrc.local\n", false);
    defer testing.allocator.free(script);
    try testing.expect(mem.endsWith(u8, script, "__main__ source_env \"$1\"\n"));
}

test "an rc calling a wrapper that evals gets the full stdlib" {
    // `require_allowed` runs `eval "$(... check-required ...)"`, and the text
    // it evaluates calls `log_error`. The scan cannot see into that string, so
    // the whole library has to stay.
    const script = try scriptFor("require_allowed data.txt\n", false);
    defer testing.allocator.free(script);
    try testing.expect(mem.find(u8, script, "log_error() {") != null);
}

test "an rc that dispatches through use keeps the dispatched function" {
    const script = try scriptFor("use flake /repo\n", false);
    defer testing.allocator.free(script);
    try testing.expect(mem.find(u8, script, "use_flake() {") != null);
}

test "an rc that dispatches through layout keeps every layout" {
    const script = try scriptFor("layout node\n", false);
    defer testing.allocator.free(script);
    try testing.expect(mem.find(u8, script, "layout_node() {") != null);
    try testing.expect(mem.find(u8, script, "layout_python() {") != null);
}

test "a symlinked lib is read through the link" {
    var arena_allocator: ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "lib");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "target.sh",
        .data = "use_flake() { export FROM_SHIM=1; }\n",
    });
    try tmp.dir.symLink(testing.io, "../target.sh", "lib/flake-env.sh", .{});

    var env: process.Environ.Map = .init(arena);
    defer env.deinit();
    try env.put("HOME", "/tmp");
    try env.put("DIRENV_CONFIG", try arena.print(
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path[0..]},
    ));
    const config: Config = try .init(arena, testing.io, &env, "/bin/direnv");

    const libs = try readLibs(arena, testing.io, &config);
    try testing.expectEqual(@as(usize, 1), libs.len);
    try testing.expect(mem.find(u8, libs[0], "FROM_SHIM") != null);
}

/// Builds a script in an arena, the way a command allocates for its lifetime.
fn scriptFor(rc_contents: []const u8, strict_env: bool) ![]const u8 {
    var arena_allocator: ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    var env: process.Environ.Map = .init(arena);
    var config: Config = try testConfig(arena, testing.io, &env);
    config.strict_env = strict_env;
    const script = try buildScript(arena, &config, "/repo/.envrc", rc_contents, &.{}, true);
    return testing.allocator.dupe(u8, script);
}

fn testConfig(arena: Allocator, io: Io, env: *process.Environ.Map) !Config {
    try env.put("HOME", "/tmp");
    return .init(arena, io, env, "/bin/direnv");
}
