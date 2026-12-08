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
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const Env = std.process.Environ.Map;
const Config = @import("Config.zig");
const declare = @import("declare.zig");
const shell = @import("shell.zig");
const scan = @import("scan.zig");

pub const Outcome = struct {
    env: Env,
    /// The rc exited non-zero. The environment it produced is still returned,
    /// because direnv delivers the diff anyway: retrying on every prompt is
    /// worse than a half-applied environment.
    failed: bool,
};

pub const Error = error{ SpawnFailed, DumpFailed } || Allocator.Error;

/// The name the rc sees. Kept from direnv so a script that checks it still
/// works.
const marker = "DIRENV_IN_ENVRC";

pub fn run(
    gpa: Allocator,
    io: Io,
    config: *const Config,
    rc_path: []const u8,
    rc_contents: []const u8,
    previous: Env,
) Error!Outcome {
    const dump_path = try tempPath(gpa, io);
    defer Io.Dir.cwd().deleteFile(io, dump_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.debug("remove dump: {s}", .{@errorName(err)}),
    };

    const script = try buildScript(gpa, config, rc_path, rc_contents);
    var child_env = try previous.clone(gpa);
    child_env.put(marker, "1") catch return error.OutOfMemory;
    child_env.put("DIRENV_BASH", config.bash_path) catch return error.OutOfMemory;
    child_env.put("DIRENV_LOG_FORMAT", config.effectiveLogFormat()) catch return error.OutOfMemory;
    if (config.log_filter) |filter| {
        child_env.put("DIRENV_LOG_FILTER", filter) catch return error.OutOfMemory;
    }
    child_env.put("DIRENV_EXPORT_FILE", dump_path) catch return error.OutOfMemory;
    if (try skipLibs(gpa, io, config, rc_contents)) {
        child_env.put("DIRENV_SKIP_LIBS", "1") catch return error.OutOfMemory;
    }

    const argv: []const []const u8 = &.{ config.bash_path, "-c", script, "direnv", rc_path };
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = config.work_dir },
        .environ_map = &child_env,
        .stdin = if (config.disable_stdin) .ignore else .inherit,
        .stdout = .ignore,
        .stderr = .inherit,
    }) catch return error.SpawnFailed;

    const term = child.wait(io) catch return error.SpawnFailed;
    const failed = switch (term) {
        .exited => |code| code != 0,
        else => true,
    };

    // A missing dump means the shell died before the exit trap ran, which is
    // what `exit` inside an rc looks like. Keep the previous environment, as
    // direnv does, rather than unsetting everything.
    const text = Io.Dir.cwd().readFileAlloc(io, dump_path, gpa, .limited(4 << 20)) catch {
        return .{ .env = try previous.clone(gpa), .failed = failed };
    };
    const env = declare.parse(gpa, text) catch {
        return .{ .env = try previous.clone(gpa), .failed = failed };
    };
    return .{ .env = env, .failed = failed };
}

/// The stdlib is 44 KB of functions a plain `export FOO=bar` never calls. When
/// the rc names none of them, a ten-line bootstrap replaces it: source the rc
/// in its own directory and dump `export -p` through the same trap.
fn buildScript(
    gpa: Allocator,
    config: *const Config,
    rc_path: []const u8,
    rc_contents: []const u8,
) ![]const u8 {
    const is_dotenv = std.mem.eql(u8, Io.Dir.path.basename(rc_path), ".env");
    const prelude = if (config.strict_env) "set -euo pipefail\n" else "";
    if (!is_dotenv and !try needsStdlib(gpa, rc_contents)) {
        return gpa.print("{s}{s}", .{ prelude, bootstrap_script });
    }

    // The stdlib is spliced in, not fetched by `eval "$(...)"`: one parse, one
    // process. The path inside it is escaped once, here.
    const escaped_self = try shell.escape(gpa, config.self_path);
    defer gpa.free(escaped_self);
    const stdlib = try std.mem.replaceOwned(
        u8,
        gpa,
        stdlib_source,
        "__DIRENV_SELF__",
        escaped_self,
    );
    defer gpa.free(stdlib);
    const function_name = if (is_dotenv) "dotenv" else "source_env";

    return gpa.print("{s}{s}\n__main__ {s} \"$1\"\n", .{ prelude, stdlib, function_name });
}

const bootstrap_script =
    \\exec 1>&2
    \\__direnv_dump() {
    \\  local ret=$?
    \\  export -p >"${DIRENV_EXPORT_FILE:?}"
    \\  trap - EXIT
    \\  exit "$ret"
    \\}
    \\trap __direnv_dump EXIT
    \\cd -- "$2" && . "$1"
    \\
;

/// Reads the rc and answers whether any name the stdlib defines appears in it.
fn needsStdlib(gpa: Allocator, rc_contents: []const u8) Allocator.Error!bool {
    if (scan.needsEverything(rc_contents)) return true;
    const names = try scan.functionNames(gpa, stdlib_source);
    defer gpa.free(names);
    return scan.mentionsAny(rc_contents, names);
}

/// The same question for the user's own libraries, which live beside the
/// config. A missing directory answers "no libraries to skip".
fn skipLibs(
    gpa: Allocator,
    io: Io,
    config: *const Config,
    rc_contents: []const u8,
) Allocator.Error!bool {
    if (scan.needsEverything(rc_contents)) return false;

    const lib_dir = try Io.Dir.path.join(gpa, &.{ config.conf_dir, "lib" });
    var dir = Io.Dir.cwd().openDir(io, lib_dir, .{ .iterate = true }) catch return true;
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    while (iterator.next(io) catch return false) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".sh")) continue;
        const path = try Io.Dir.path.join(gpa, &.{ lib_dir, entry.name });
        const lib = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(8 << 20)) catch continue;
        try names.appendSlice(gpa, try scan.functionNames(gpa, lib));
    }
    return !scan.mentionsAny(rc_contents, names.items);
}

/// A dump file keeps a background process that inherits fd 3 from blocking the
/// read, which a pipe does not.
fn tempPath(gpa: Allocator, io: Io) Allocator.Error![]const u8 {
    var random: [8]u8 = undefined;
    io.random(&random);
    return gpa.print("/tmp/direnv-export-{x}.env", .{random});
}

test "a plain rc gets the bootstrap, not the stdlib" {
    const script = try scriptFor("export FOO=bar\n", false);
    defer testing.allocator.free(script);
    try testing.expect(std.mem.find(u8, script, "use_flake") == null);
    try testing.expect(std.mem.find(u8, script, "__direnv_dump") != null);
    try testing.expect(std.mem.find(u8, script, "cd -- \"$2\"") != null);
}

test "a strict rc gets errexit before anything else" {
    const script = try scriptFor("export A=1\n", true);
    defer testing.allocator.free(script);
    try testing.expect(std.mem.startsWith(u8, script, "set -euo pipefail\n"));
}

test "a .env file always gets the full stdlib" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var env: Env = .init(allocator);
    var config: Config = try testConfig(allocator, testing.io, &env);
    const script = try buildScript(allocator, &config, "/repo/.env", "A=1\n");
    try testing.expect(std.mem.endsWith(u8, script, "__main__ dotenv \"$1\"\n"));
}

test "an rc that calls a stdlib function gets the full stdlib" {
    const script = try scriptFor("PATH_add bin\n", false);
    defer testing.allocator.free(script);
    try testing.expect(std.mem.endsWith(u8, script, "__main__ source_env \"$1\"\n"));
}

test "an rc that reads another file gets the full stdlib" {
    const script = try scriptFor("source_env_if_exists .envrc.local\n", false);
    defer testing.allocator.free(script);
    try testing.expect(std.mem.endsWith(u8, script, "__main__ source_env \"$1\"\n"));
}

/// Builds a script in an arena, the way a command allocates for its lifetime.
fn scriptFor(rc_contents: []const u8, strict_env: bool) ![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var env: Env = .init(gpa);
    var config: Config = try testConfig(gpa, testing.io, &env);
    config.strict_env = strict_env;
    const script = try buildScript(gpa, &config, "/repo/.envrc", rc_contents);
    return testing.allocator.dupe(u8, script);
}

fn testConfig(gpa: Allocator, io: Io, env: *Env) !Config {
    try env.put("HOME", "/tmp");
    return Config.init(gpa, io, env, "/bin/direnv");
}
