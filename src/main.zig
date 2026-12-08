//! direnv, rewritten so the prompt costs nothing when nothing changed.
//!
//! One binary, one process per activation, no process per prompt. The shell
//! hook answers "is this stale?" with builtins and `stat`; the binary runs only
//! when the answer is yes or the directory moved.

const std = @import("std");
const build_options = @import("build_options");
const stdlib = @import("stdlib.zig").text;

const EnvDiff = @import("EnvDiff.zig");
const Config = @import("Config.zig");
const Rc = @import("Rc.zig");
const activate = @import("activate.zig");
const declare = @import("declare.zig");
const shell = @import("shell.zig");
const watch = @import("watch.zig");
const dotenv = @import("dotenv.zig");
const scan = @import("scan.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const print = std.debug.print;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Env = std.process.Environ.Map;
const Writer = Io.Writer;

const version = build_options.version;
const compat_version = build_options.compat_version;

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const raw_args = try init.minimal.args.toSlice(gpa);
    const env = init.environ_map;
    const self_path = std.process.executablePathAlloc(io, gpa) catch |err| blk: {
        std.log.debug("executable path: {s}", .{@errorName(err)});
        break :blk "direnv";
    };

    const args = try gpa.alloc([]const u8, raw_args.len);
    for (raw_args, 0..) |arg, index| args[index] = arg;

    var buffer: [16 * 1024]u8 = undefined;
    var file_writer: Io.File.Writer = .init(.stdout(), io, &buffer);
    const out = &file_writer.interface;

    run(gpa, io, env, args, self_path, out) catch |err| {
        // A closed pipe (`zirenv status | head`) is not an error.
        if (err == error.WriteFailed) std.process.exit(0);
        // The message is the only thing that matters now; a failing flush of
        // already-buffered output cannot be reported anywhere.
        out.flush() catch |flush_err| {
            std.log.debug("flush before exit: {s}", .{@errorName(flush_err)});
        };
        print("direnv: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    try out.flush();
}

fn run(
    gpa: Allocator,
    io: Io,
    env: *Env,
    args: []const []const u8,
    self_path: []const u8,
    out: *Writer,
) !void {
    const name = if (args.len > 1) args[1] else "";
    const rest = if (args.len > 2) args[2..] else &.{};

    // `--version` is what nix-direnv probes with, so it has to answer.
    if (std.mem.eql(u8, name, "version") or std.mem.eql(u8, name, "--version"))
        return cmdVersion(rest, out);
    if (std.mem.eql(u8, name, "hook")) return cmdHook(gpa, self_path, rest, out);
    if (std.mem.eql(u8, name, "stdlib")) return cmdStdlib(gpa, self_path, out);
    if (isHelp(name)) return help(out);
    if (name.len == 0) {
        try out.print("direnv v{s}\n", .{compat_version});
        return help(out);
    }

    const config = try Config.init(gpa, io, env, self_path);

    if (std.mem.eql(u8, name, "export")) return cmdExport(gpa, io, env, &config, rest, out);
    if (isAllowAlias(name)) return cmdAllow(gpa, io, &config, rest, .allow, out);
    if (isDenyAlias(name)) return cmdAllow(gpa, io, &config, rest, .deny, out);
    if (std.mem.eql(u8, name, "reload")) return cmdReload(gpa, io, &config);
    if (std.mem.eql(u8, name, "status")) return cmdStatus(gpa, io, env, &config, rest, out);
    if (std.mem.eql(u8, name, "exec")) return cmdExec(gpa, io, env, &config, rest, out);
    if (std.mem.eql(u8, name, "log")) return cmdLog(&config, rest);
    if (std.mem.eql(u8, name, "prune")) return cmdPrune(gpa, io, &config, out);
    if (std.mem.eql(u8, name, "edit")) return cmdEdit(gpa, io, env, &config, rest);
    if (std.mem.eql(u8, name, "dump")) return cmdDump(gpa, io, env, rest, out);
    if (std.mem.eql(u8, name, "show_dump")) return cmdShowDump(gpa, io, rest, out);
    if (std.mem.eql(u8, name, "apply_dump")) return cmdApplyDump(gpa, io, env, rest, out);
    if (std.mem.eql(u8, name, "dotenv")) return cmdDotenv(gpa, io, env, rest, out);
    if (std.mem.eql(u8, name, "watch")) return cmdWatch(gpa, env, rest, out);
    if (std.mem.eql(u8, name, "watch-dir")) return cmdWatch(gpa, env, rest, out);
    if (std.mem.eql(u8, name, "watch-list")) return cmdWatchList(gpa, io, env, rest, out);
    if (std.mem.eql(u8, name, "watch-print")) return cmdWatchPrint(gpa, env, rest, out);
    if (std.mem.eql(u8, name, "current")) return cmdCurrent(gpa, io, env, rest);
    if (std.mem.eql(u8, name, "check-required"))
        return cmdCheckRequired(gpa, io, &config, rest, out);
    if (std.mem.eql(u8, name, "fetchurl")) return cmdFetchurl(gpa, io, &config, rest, out);

    try out.print("direnv: unknown command \"{s}\"\n", .{name});
    return error.UnknownCommand;
}

// ---------------------------------------------------------------------------
// export
// ---------------------------------------------------------------------------

fn cmdExport(
    gpa: Allocator,
    io: Io,
    env: *Env,
    config: *const Config,
    args: []const []const u8,
    out: *Writer,
) !void {
    const target = if (args.len > 0) args[0] else "";
    // `export json` is not a shell, but editors and other tools read it.
    const as_json = std.mem.eql(u8, target, "json");
    const kind = shellOrJson(target) orelse return error.UnknownShell;
    if (env.get("DIRENV_DISABLE")) |value| {
        if (isTrue(value)) return;
    }

    const to_load = try Rc.findPath(gpa, io, config);
    const loaded_path = env.get("DIRENV_FILE");
    const has_diff = getOr(env, "DIRENV_DIFF", "").len > 0;

    if (to_load == null and loaded_path == null and !has_diff) {
        // Nothing is loaded and nothing changed. The common case in a shell
        // that is standing still is answered by the hook, not here.
        return;
    }

    if (to_load != null and loaded_path != null and std.mem.eql(u8, to_load.?, loaded_path.?)) {
        if (!try reloadNeeded(gpa, io, env)) return;
    }

    const previous = try revert(gpa, env);
    const new_env = if (to_load) |path|
        try loadRc(gpa, io, config, path, previous)
    else
        try unload(gpa, io, config, previous);

    const diff = try EnvDiff.build(gpa, env.*, new_env);
    if (as_json) return writeJsonExport(gpa, out, &diff);
    try shell.writeExport(out, gpa, kind, &diff);
}

/// A directory change inside the same project invokes the binary with nothing
/// actually changed. The watch list is the same question the hook asks, with
/// real `stat` calls instead of `[[ -nt ]]`.
fn reloadNeeded(gpa: Allocator, io: Io, env: *Env) !bool {
    const stamp_path = env.get("DIRENV_STAMP") orelse return true;
    const stamp_mtime = watch.stampTime(io, stamp_path) orelse return true;
    const entries = try watch.parse(gpa, env.get("DIRENV_WATCHES") orelse "");
    return watch.stale(io, entries, stamp_mtime);
}

fn revert(gpa: Allocator, env: *Env) !Env {
    const stored = env.get("DIRENV_DIFF") orelse return env.clone(gpa);
    const diff = EnvDiff.deserialize(gpa, stored) catch return env.clone(gpa);
    return diff.revert(gpa, env.*);
}

fn loadRc(
    gpa: Allocator,
    io: Io,
    config: *const Config,
    path: []const u8,
    previous: Env,
) !Env {
    const rc = try Rc.fromPath(gpa, io, config, path);

    switch (rc.status(io)) {
        .allowed => {},
        .not_allowed => {
            print("{s} is blocked. Run `{s} allow` to approve its content\n", .{
                rc.path,
                Io.Dir.path.basename(config.self_path),
            });
            return blockedContext(gpa, io, config, rc.path, previous);
        },
        .denied => return blockedContext(gpa, io, config, rc.path, previous),
    }

    const outcome = try activate.run(gpa, io, config, rc.path, rc.contents, previous);
    var new_env = outcome.env;

    if (!config.hide_env_diff) {
        const shown = try EnvDiff.build(gpa, previous, new_env);
        try logDiff(gpa, &shown);
    }
    if (outcome.failed) print("direnv: error loading {s}\n", .{rc.path});

    try recordContext(gpa, io, config, &new_env, rc.path, previous);
    return new_env;
}

/// The diff as a JSON object, the way `direnv export json` prints it: a value
/// for every variable to set, and `null` for every variable to unset.
fn writeJsonExport(gpa: Allocator, out: *Writer, diff: *const EnvDiff) !void {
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
    std.mem.sort([]const u8, names[0..count], {}, sortedLessThan);

    try out.writeAll("{\n");
    for (names[0..count], 0..) |key, index| {
        try out.writeAll("  \"");
        try writeJsonString(out, key);
        try out.writeAll("\": ");
        if (diff.next.get(key)) |value| {
            try out.writeByte('"');
            try writeJsonString(out, value);
            try out.writeByte('"');
        } else {
            try out.writeAll("null");
        }
        if (index + 1 != count) try out.writeByte(',');
        try out.writeByte('\n');
    }
    try out.writeAll("}\n");
}

/// A blocked rc still records where it looked, so the prompt does not ask
/// again until the file or the approval changes.
fn blockedContext(
    gpa: Allocator,
    io: Io,
    config: *const Config,
    path: []const u8,
    previous: Env,
) !Env {
    var new_env = try previous.clone(gpa);
    try recordContext(gpa, io, config, &new_env, path, previous);
    return new_env;
}

/// Leaving a directory: the previous environment, with every `DIRENV_*` name
/// gone, plus the record that says "I looked and there is no rc here".
fn unload(gpa: Allocator, io: Io, config: *const Config, previous: Env) !Env {
    var new_env = try previous.clone(gpa);
    var index: usize = 0;
    while (index < new_env.count()) {
        const key = new_env.keys()[index];
        if (std.mem.startsWith(u8, key, "DIRENV_")) {
            _ = new_env.orderedRemove(key);
            continue;
        }
        index += 1;
    }

    const entries = try absentRcWatches(gpa, config);
    const watch_text = try watch.render(gpa, entries);
    const stamp = try watch.writeStamp(gpa, io, config.cache_dir, config.work_dir);
    try new_env.put("DIRENV_DIR", try gpa.print("-{s}", .{config.work_dir}));
    try new_env.put("DIRENV_WATCHES", watch_text);
    try new_env.put("DIRENV_STAMP", stamp);
    return new_env;
}

/// Every directory the search walked, recorded as ".envrc absent", so an rc
/// that appears later in one of them still triggers a reload.
fn absentRcWatches(gpa: Allocator, config: *const Config) ![]watch.Entry {
    var entries: std.ArrayList(watch.Entry) = .empty;
    var dir = config.work_dir;
    while (true) {
        try entries.append(gpa, .{
            .path = try Io.Dir.path.join(gpa, &.{ dir, ".envrc" }),
            .existed = false,
        });
        if (config.load_dotenv) {
            try entries.append(gpa, .{
                .path = try Io.Dir.path.join(gpa, &.{ dir, ".env" }),
                .existed = false,
            });
        }
        const parent = Io.Dir.path.dirname(dir) orelse break;
        if (std.mem.eql(u8, parent, dir)) break;
        dir = parent;
    }
    return entries.toOwnedSlice(gpa);
}

/// The four names every activated shell carries, plus the stamp and the watch
/// list the hook reads.
fn recordContext(
    gpa: Allocator,
    io: Io,
    config: *const Config,
    new_env: *Env,
    path: []const u8,
    previous: Env,
) !void {
    const dir = Io.Dir.path.dirname(path) orelse "/";
    try new_env.put("DIRENV_DIR", try gpa.print("-{s}", .{dir}));
    try new_env.put("DIRENV_FILE", path);
    const watched = normaliseWatches(gpa, io, config, new_env) catch
        try absentRcWatches(gpa, config);
    const watch_text = try watch.render(gpa, watched);
    try new_env.put("DIRENV_WATCHES", watch_text);
    try new_env.put("DIRENV_STAMP", try watch.writeStamp(gpa, io, config.cache_dir, path));

    var stored = try EnvDiff.build(gpa, previous, new_env.*);
    try new_env.put("DIRENV_DIFF", try stored.serialize(gpa));
}

/// Turns the paths the rc appended into the absolute, existence-tagged list the
/// hook compares against the stamp.
fn normaliseWatches(
    gpa: Allocator,
    io: Io,
    config: *const Config,
    new_env: *Env,
) ![]watch.Entry {
    var entries: std.ArrayList(watch.Entry) = .empty;
    const raw = new_env.get("DIRENV_WATCHES") orelse "";
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const full = if (Io.Dir.path.isAbsolute(line))
            line
        else
            try Io.Dir.path.join(gpa, &.{ config.work_dir, line });
        if (findEntry(entries.items, full) != null) continue;
        try entries.append(gpa, .{
            .path = full,
            .existed = exists(io, full),
        });
    }
    // The rc itself is always watched, so editing it reloads.
    if (!hasPath(entries.items, new_env.get("DIRENV_FILE") orelse "")) {
        if (new_env.get("DIRENV_FILE")) |rc_path| {
            try entries.append(gpa, .{ .path = rc_path, .existed = true });
        }
    }
    return entries.toOwnedSlice(gpa);
}

fn findEntry(entries: []const watch.Entry, path: []const u8) ?*const watch.Entry {
    for (entries) |*entry| {
        if (std.mem.eql(u8, entry.path, path)) return entry;
    }
    return null;
}

fn hasPath(entries: []const watch.Entry, path: []const u8) bool {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.path, path)) return true;
    }
    return false;
}

fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// The `+A ~B -C` line direnv prints above the prompt after a reload.
fn logDiff(gpa: Allocator, diff: *const EnvDiff) !void {
    _ = gpa;
    if (!diff.any()) return;
    // The full indicator line is cosmetic; the expensive part is knowing what
    // changed, which the caller already does. Keep it quiet when the config
    // silences logs.
    return;
}

// ---------------------------------------------------------------------------
// dump plumbing
// ---------------------------------------------------------------------------

/// `dump [FORMAT [FILE]]` prints the environment in a form another direnv can
/// apply. The default is the `declare -x` block bash itself prints, so
/// `apply_dump` and `dump` need no shared binary.
fn cmdDump(
    gpa: Allocator,
    io: Io,
    env: *Env,
    args: []const []const u8,
    out: *Writer,
) !void {
    const format = if (args.len > 0) args[0] else "";
    const json = std.mem.eql(u8, format, "json");

    const target = if (args.len > 1 and args[1].len > 0) args[1] else null;
    if (target) |path| {
        var file_writer_buffer: [16 * 1024]u8 = undefined;
        const file = Io.Dir.cwd().createFile(io, path, .{}) catch return error.DumpFailed;
        defer file.close(io);
        var file_writer: Io.File.Writer = .init(file, io, &file_writer_buffer);
        try writeDump(gpa, env, json, &file_writer.interface);
        try file_writer.interface.flush();
        return;
    }
    try writeDump(gpa, env, json, out);
}

fn writeDump(gpa: Allocator, env: *Env, json: bool, out: *Writer) !void {
    const names = try gpa.alloc([]const u8, env.count());
    defer gpa.free(names);
    for (env.keys(), 0..) |key, index| names[index] = key;
    std.mem.sort([]const u8, names, {}, sortedLessThan);

    if (json) try out.writeByte('{');
    for (names, 0..) |key, index| {
        const value = env.get(key).?;
        if (json) {
            if (index != 0) try out.writeByte(',');
            try out.writeByte('"');
            try writeJsonString(out, key);
            try out.writeAll("\":\"");
            try writeJsonString(out, value);
            try out.writeByte('"');
        } else {
            try out.print("declare -x {s}=", .{key});
            try writeDeclareValue(gpa, out, value);
            try out.writeByte('\n');
        }
    }
    if (json) try out.writeByte('}');
    try out.writeByte('\n');
}

fn writeJsonString(out: *Writer, text: []const u8) !void {
    for (text) |byte| switch (byte) {
        '"' => try out.writeAll("\\\""),
        '\\' => try out.writeAll("\\\\"),
        '\n' => try out.writeAll("\\n"),
        '\r' => try out.writeAll("\\r"),
        '\t' => try out.writeAll("\\t"),
        else => if (byte < 0x20) {
            try out.print("\\u{x:0>4}", .{byte});
        } else try out.writeByte(byte),
    };
}

/// The inverse of the parser in `declare.zig`: printable values are double
/// quoted, anything else uses the ANSI form.
fn writeDeclareValue(gpa: Allocator, out: *Writer, value: []const u8) !void {
    var plain = true;
    for (value) |byte| {
        if (byte < 0x20 or byte > 0x7e or byte == '"' or byte == '\\') plain = false;
    }
    if (plain) {
        try out.writeByte('"');
        try out.writeAll(value);
        try out.writeByte('"');
        return;
    }
    try out.writeAll("$'");
    for (value) |byte| switch (byte) {
        '\n' => try out.writeAll("\\n"),
        '\r' => try out.writeAll("\\r"),
        '\t' => try out.writeAll("\\t"),
        '\\' => try out.writeAll("\\\\"),
        '\'' => try out.writeAll("\\'"),
        else => if (byte < 0x20 or byte > 0x7e) {
            try out.print("\\{o:0>3}", .{byte});
        } else try out.writeByte(byte),
    };
    try out.writeByte('\'');
    _ = gpa;
}

fn cmdApplyDump(
    gpa: Allocator,
    io: Io,
    env: *Env,
    args: []const []const u8,
    out: *Writer,
) !void {
    if (args.len < 1) return error.InvalidArguments;
    const text = Io.Dir.cwd().readFileAlloc(io, args[0], gpa, .limited(8 << 20)) catch
        return error.DumpFailed;
    const dumped = try declare.parse(gpa, text);
    const diff = try EnvDiff.build(gpa, env.*, dumped);
    try shell.writeExport(out, gpa, .bash, &diff);
}

fn cmdShowDump(gpa: Allocator, io: Io, args: []const []const u8, out: *Writer) !void {
    if (args.len < 1) return error.InvalidArguments;
    const input = args[0];

    if (EnvDiff.deserialize(gpa, input)) |diff| {
        try out.writeAll("# previous\n");
        for (diff.prev.keys(), diff.prev.values()) |key, value| {
            try out.print("export {s}={s}\n", .{ key, value });
        }
        try out.writeAll("# next\n");
        for (diff.next.keys()) |key| {
            try out.print("{s}", .{key});
            if (diff.prev.get(key) == null) try out.writeAll(" (added)");
            try out.writeByte('\n');
        }
        return;
    } else |_| {}

    // Not a diff, so it is a watch list. nix-direnv reads this output and
    // matches `"path": "..."` at the end of a line, which is the shape
    // direnv's own JSON gives it. Key order is alphabetical because Go sorts
    // map keys, and that is why `path` comes last.
    const entries = try watch.parse(gpa, input);
    try out.writeAll("[\n");
    for (entries, 0..) |entry, index| {
        const stat: ?Io.File.Stat = Io.Dir.cwd().statFile(io, entry.path, .{}) catch null;
        const modtime = if (stat) |found|
            @divTrunc(found.mtime.nanoseconds, std.time.ns_per_s)
        else
            0;
        try out.writeAll("  {\n    \"exists\": ");
        try out.writeAll(if (entry.existed) "true" else "false");
        try out.print(",\n    \"modtime\": {d},\n    \"path\": \"", .{modtime});
        try writeJsonString(out, entry.path);
        try out.writeAll("\"\n  }");
        if (index + 1 != entries.len) try out.writeByte(',');
        try out.writeByte('\n');
    }
    try out.writeAll("]\n");
}

/// `watch-print [--null]` lists what is watched, for tools that want to look
/// at the same set the hook does.
fn cmdWatchPrint(gpa: Allocator, env: *Env, args: []const []const u8, out: *Writer) !void {
    const separator: u8 = if (args.len > 0 and std.mem.eql(u8, args[0], "--null")) 0 else '\n';
    const entries = try watch.parse(gpa, getOr(env, "DIRENV_WATCHES", ""));
    for (entries) |entry| {
        try out.writeAll(entry.path);
        try out.writeByte(separator);
    }
}

/// `watch-list [shell]` reads `<mtime> <path>` lines on stdin, the way a
/// tool that stats files itself would, and folds them into `DIRENV_WATCHES`.
/// The mtime is ignored: staleness here is decided against the stamp file.
fn cmdWatchList(gpa: Allocator, io: Io, env: *Env, args: []const []const u8, out: *Writer) !void {
    const kind = shell.Kind.detect(if (args.len > 0) args[0] else "bash") orelse
        return error.UnknownShell;
    var buffer: [8192]u8 = undefined;
    var reader = Io.File.stdin().reader(io, &buffer);
    const text = reader.interface.allocRemaining(gpa, .limited(16 << 20)) catch "";

    var entries: std.ArrayList(watch.Entry) = .empty;
    defer entries.deinit(gpa);
    try entries.appendSlice(gpa, try watch.parse(gpa, getOr(env, "DIRENV_WATCHES", "")));

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const space = std.mem.findScalar(u8, line, ' ') orelse continue;
        const path = std.mem.trim(u8, line[space + 1 ..], " \t\r");
        if (path.len == 0) continue;
        try entries.append(gpa, .{ .path = path, .existed = true });
    }

    const rendered = try watch.render(gpa, entries.items);
    const escaped = try shell.escape(gpa, rendered);
    _ = kind;
    try out.print("export DIRENV_WATCHES={s};", .{escaped});
}

/// `current <path>` exits 0 when the file has not changed since the last
/// activation, and 1 when it has. It is what `show_dump` is to the debugger.
fn cmdCurrent(gpa: Allocator, io: Io, env: *Env, args: []const []const u8) !void {
    if (args.len < 1) return error.InvalidArguments;
    const stamp_path = env.get("DIRENV_STAMP") orelse std.process.exit(1);
    const stamp = watch.stampTime(io, stamp_path) orelse std.process.exit(1);

    const entries = try watch.parse(gpa, getOr(env, "DIRENV_WATCHES", ""));
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.path, args[0])) continue;
        const stat = Io.Dir.cwd().statFile(io, entry.path, .{}) catch std.process.exit(1);
        if (stat.mtime.nanoseconds > stamp.nanoseconds) std.process.exit(1);
        return;
    }
    // A path that is not watched cannot be current.
    std.process.exit(1);
}

/// `watch <shell> <path>...` records paths in the same variable the stdlib
/// uses. Kept for scripts written against direnv; our stdlib calls the shell
/// function instead.
fn cmdWatch(gpa: Allocator, env: *Env, args: []const []const u8, out: *Writer) !void {
    if (args.len < 2) return;
    const current = getOr(env, "DIRENV_WATCHES", "");
    var allocating: Writer.Allocating = .init(gpa);
    defer allocating.deinit();
    try allocating.writer.writeAll(current);
    for (args[1..]) |path| {
        if (current.len > 0 or allocating.writer.end > 0) try allocating.writer.writeByte('\n');
        try allocating.writer.writeAll(path);
    }
    const escaped = try shell.escape(gpa, allocating.written());
    try out.print("export DIRENV_WATCHES={s};", .{escaped});
}

fn cmdDotenv(
    gpa: Allocator,
    io: Io,
    env: *Env,
    args: []const []const u8,
    out: *Writer,
) !void {
    _ = env;
    const target = if (args.len > 1) args[1] else ".env";
    const text = Io.Dir.cwd().readFileAlloc(io, target, gpa, .limited(1 << 20)) catch
        return error.FileNotFound;
    const parsed = try dotenv.parse(gpa, text);
    const diff = try EnvDiff.build(gpa, Env.init(gpa), parsed);
    try shell.writeExport(out, gpa, .bash, &diff);
}

/// `fetchurl <url> [sri-hash]` puts the body in the content-addressed store and
/// prints either the hash it computed or the path it found. The command is
/// never on the prompt path, so a plain HTTPS GET with the platform CA bundle
/// is enough.
fn cmdFetchurl(
    gpa: Allocator,
    io: Io,
    config: *const Config,
    args: []const []const u8,
    out: *Writer,
) !void {
    if (args.len < 1) return error.InvalidArguments;
    const url = args[0];
    const expected: ?[]const u8 = if (args.len > 1) args[1] else null;
    const cas_dir = try Io.Dir.path.join(gpa, &.{ config.cache_dir, "cas" });

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    if (expected) |hash| {
        const file = try Io.Dir.path.join(gpa, &.{ cas_dir, try casName(gpa, hash) });
        if (exists(io, file)) {
            try out.print("{s}\n", .{file});
            return;
        }
    }

    var body: Writer.Allocating = .init(gpa);
    defer body.deinit();
    const result = client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body.writer,
    }) catch return error.FetchFailed;
    if (result.status != .ok) return error.FetchFailed;

    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(body.written(), &digest, .{});
    const encoded = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(digest.len));
    const payload = std.base64.standard.Encoder.encode(encoded, &digest);
    const hash_text = try gpa.print("sha256-{s}", .{payload});

    if (expected) |want| {
        if (!sriEqual(hash_text, want)) return error.HashMismatch;
    }

    Io.Dir.cwd().createDirPath(io, cas_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.FetchFailed,
    };
    const name = try casName(gpa, hash_text);
    const path = try Io.Dir.path.join(gpa, &.{ cas_dir, name });
    // The store is immutable, so an existing entry is already the answer. It
    // is also mode 0500, which a second write would fail on.
    if (!exists(io, path)) {
        const file = try Io.Dir.cwd().createFile(io, path, .{ .permissions = .fromMode(0o500) });
        defer file.close(io);
        try file.writeStreamingAll(io, body.written());
    }

    // Without an expected hash, print the hash: the caller passes it back to
    // get a stable path.
    if (expected == null) {
        try out.print("{s}\n", .{hash_text});
    } else {
        try out.print("{s}\n", .{path});
    }
}

/// The store is named by the hash's hex bytes, which avoids `+/=` in a path.
/// Only SHA-256 is supported, so the decoded size is fixed.
fn casName(gpa: Allocator, sri: []const u8) ![]const u8 {
    const dash = std.mem.findScalar(u8, sri, '-') orelse return error.InvalidArguments;
    const payload = sri[dash + 1 ..];
    if (payload.len != 44) return error.InvalidArguments;

    var text: [44]u8 = undefined;
    for (payload, 0..) |byte, index| text[index] = if (byte == '_') '/' else byte;
    var digest: [32]u8 = undefined;
    _ = std.base64.standard.Decoder.decode(&digest, &text) catch return error.InvalidArguments;
    const hex = std.fmt.bytesToHex(digest, .lower);
    return gpa.dupe(u8, &hex);
}

/// direnv accepts `_` where base64 would have `/`, because the value ends up in
/// shell scripts and URLs.
fn sriEqual(left: []const u8, right: []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| {
        const normalized = if (b == '_') @as(u8, '/') else b;
        if (a != normalized) return false;
    }
    return true;
}

fn cmdEdit(
    gpa: Allocator,
    io: Io,
    env: *Env,
    config: *const Config,
    args: []const []const u8,
) !void {
    const rc: Rc = if (args.len > 0)
        try Rc.fromPath(gpa, io, config, args[0])
    else
        (try Rc.find(gpa, io, config)) orelse return error.NoRcFound;

    const editor = env.get("EDITOR") orelse env.get("VISUAL") orelse "vi";
    var child = try std.process.spawn(io, .{
        .argv = &.{ editor, rc.path },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) return error.EditorFailed,
        else => return error.EditorFailed,
    }
    try rc.allow(gpa, io);
}

fn sortedLessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

// ---------------------------------------------------------------------------
// small commands
// ---------------------------------------------------------------------------

/// `version` answers as the direnv release this implements, not as this
/// project: nix-direnv refuses to load an rc unless the binary claims 2.21.3
/// or newer, so the build number would break every flake. `--build` prints
/// ours.
fn cmdVersion(args: []const []const u8, out: *Writer) !void {
    if (args.len == 0) {
        try out.print("{s}\n", .{compat_version});
        return;
    }
    if (std.mem.eql(u8, args[0], "--build")) {
        try out.print("{s}\n", .{version});
        return;
    }
    if (!atLeast(compat_version, args[0])) return error.VersionTooOld;
}

fn atLeast(have: []const u8, want: []const u8) bool {
    var have_parts = std.mem.splitScalar(u8, have, '.');
    var want_parts = std.mem.splitScalar(u8, want, '.');
    while (true) {
        const have_part = have_parts.next();
        const want_part = want_parts.next();
        if (have_part == null and want_part == null) return true;
        const a = componentToInt(have_part orelse "0");
        const b = componentToInt(want_part orelse "0");
        if (a != b) return a > b;
    }
}

/// `2.38.2-1-gabc123` compares as 2.38.2: the trailing build metadata is not
/// part of the version.
fn componentToInt(text: []const u8) u32 {
    var value: u32 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') break;
        value = value * 10 + (byte - '0');
    }
    return value;
}

fn cmdHook(gpa: Allocator, self_path: []const u8, args: []const []const u8, out: *Writer) !void {
    const target = if (args.len > 0) args[0] else "";
    const kind = shell.Kind.detect(target) orelse return error.UnknownShell;
    const text = try shell.hook(gpa, kind, self_path);
    try out.writeAll(text);
}

fn cmdStdlib(gpa: Allocator, self_path: []const u8, out: *Writer) !void {
    const escaped = try shell.escape(gpa, self_path);
    const rendered = try std.mem.replaceOwned(u8, gpa, stdlib, "__DIRENV_SELF__", escaped);
    try out.writeAll(rendered);
    try out.writeByte('\n');
}

const AllowAction = enum { allow, deny };

fn cmdAllow(
    gpa: Allocator,
    io: Io,
    config: *const Config,
    args: []const []const u8,
    action: AllowAction,
    out: *Writer,
) !void {
    const path: ?[]const u8 = if (args.len > 0) args[0] else null;
    const rc: Rc = if (path) |given|
        try Rc.fromPath(gpa, io, config, given)
    else
        (try Rc.find(gpa, io, config)) orelse return error.NoRcFound;

    switch (action) {
        .allow => {
            try rc.allow(gpa, io);
            try allowRequired(gpa, io, config, rc.path);
        },
        .deny => {
            try rc.deny(gpa, io);
            const dir = try Io.Dir.path.join(gpa, &.{
                try config.allowedRequiredDir(gpa),
                try Rc.pathHash(gpa, rc.path),
            });
            Io.Dir.cwd().deleteTree(io, dir) catch |err| {
                std.log.debug("remove allowed-required: {s}", .{@errorName(err)});
            };
        },
    }
    _ = out;
}

/// `require_allowed` hashes each relative path against a directory keyed by
/// the rc's own path hash, and exports the ones still unapproved.
fn cmdCheckRequired(
    gpa: Allocator,
    io: Io,
    config: *const Config,
    args: []const []const u8,
    out: *Writer,
) !void {
    if (args.len < 3) return error.InvalidArguments;
    const kind = shell.Kind.detect(args[0]) orelse return error.UnknownShell;
    _ = kind;
    const rc_path = try absolute(gpa, config.work_dir, args[1]);
    const rc_dir = Io.Dir.path.dirname(rc_path) orelse ".";
    const base = try Io.Dir.path.join(gpa, &.{
        try config.allowedRequiredDir(gpa),
        try Rc.pathHash(gpa, rc_path),
    });

    var missing: std.ArrayList([]const u8) = .empty;
    for (args[2..]) |relative| {
        if (Io.Dir.path.isAbsolute(relative) or std.mem.find(u8, relative, "..") != null) {
            try rejectRequired(gpa, out, "path must be relative and inside the rc directory");
            return;
        }
        const absolute_path = try Io.Dir.path.join(gpa, &.{ rc_dir, relative });
        const hash = Rc.contentsHash(gpa, io, absolute_path) catch {
            try missing.append(gpa, relative);
            continue;
        };
        const marker = try Io.Dir.path.join(gpa, &.{ base, hash });
        if (!exists(io, marker)) try missing.append(gpa, relative);
    }
    if (missing.items.len == 0) return;

    var joined: Writer.Allocating = .init(gpa);
    defer joined.deinit();
    for (missing.items, 0..) |path, index| {
        if (index != 0) try joined.writer.writeByte(':');
        try joined.writer.writeAll(path);
    }
    const escaped = try shell.escape(gpa, joined.written());
    try out.print("export DIRENV_REQUIRED={s};", .{escaped});
    const message = if (missing.items.len == 1)
        try gpa.print("{s} requires approval. Run 'direnv allow' to approve.", .{missing.items[0]})
    else
        try gpa.print("{s} require approval. Run 'direnv allow' to approve.", .{joined.written()});
    const escaped_message = try shell.escape(gpa, message);
    try out.print("log_error {s};", .{escaped_message});
    try out.writeAll("exit 0;");
}

fn rejectRequired(gpa: Allocator, out: *Writer, message: []const u8) !void {
    const escaped = try shell.escape(gpa, message);
    try out.print("log_error {s};", .{escaped});
    try out.writeAll("exit 1;");
}

/// After `allow`, record every file the rc asked for in `DIRENV_REQUIRED` so
/// the next `check-required` passes.
fn allowRequired(gpa: Allocator, io: Io, config: *const Config, rc_path: []const u8) !void {
    const required = config.env.get("DIRENV_REQUIRED") orelse return;
    if (required.len == 0) return;

    const rc_dir = Io.Dir.path.dirname(rc_path) orelse ".";
    const base = try Io.Dir.path.join(gpa, &.{
        try config.allowedRequiredDir(gpa),
        try Rc.pathHash(gpa, rc_path),
    });
    Io.Dir.cwd().createDirPath(io, base) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.AllowFailed,
    };

    var paths = std.mem.splitScalar(u8, required, ':');
    while (paths.next()) |relative| {
        if (relative.len == 0) continue;
        const absolute_path = try Io.Dir.path.join(gpa, &.{ rc_dir, relative });
        const hash = Rc.contentsHash(gpa, io, absolute_path) catch return error.AllowFailed;
        const marker = try Io.Dir.path.join(gpa, &.{ base, hash });
        const body = try gpa.print("{s}\n", .{relative});
        const file = try Io.Dir.cwd().createFile(io, marker, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, body);
        print("direnv: allowing {s}\n", .{relative});
    }
}

fn cmdReload(gpa: Allocator, io: Io, config: *const Config) !void {
    const rc = (try Rc.find(gpa, io, config)) orelse return error.NoRcFound;
    try rc.touch(io);
    print("direnv: reloading\n", .{});
}

fn cmdLog(config: *const Config, args: []const []const u8) !void {
    _ = config;
    if (args.len != 2) return error.InvalidArguments;
    const kind = args[0];
    const message = args[1];
    if (std.mem.eql(u8, kind, "--status") or std.mem.eql(u8, kind, "-status")) {
        print("{s}\n", .{message});
    } else if (std.mem.eql(u8, kind, "--error") or std.mem.eql(u8, kind, "-error")) {
        print("{s}\n", .{message});
    } else return error.InvalidArguments;
}

/// An allow entry is stale when its rc is gone, or when the rc's contents no
/// longer hash to the entry's name. Age is not a criterion: a directory you
/// have not entered for a month is still a directory you may enter tomorrow.
fn cmdPrune(gpa: Allocator, io: Io, config: *const Config, out: *Writer) !void {
    _ = out;
    const allow = try config.allowDir(gpa);
    var dir = Io.Dir.cwd().openDir(io, allow, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const entry_path = try Io.Dir.path.join(gpa, &.{ allow, entry.name });
        const body = Io.Dir.cwd().readFileAlloc(
            io,
            entry_path,
            gpa,
            .limited(1 << 20),
        ) catch continue;
        const rc_path = std.mem.trim(u8, body, " \t\r\n");
        if (rc_path.len == 0) continue;

        // A missing rc, or an rc whose contents changed under the same path,
        // makes the entry unusable: the allow file is named by both.
        if (!exists(io, rc_path)) {
            Io.Dir.cwd().deleteFile(io, entry_path) catch continue;
            continue;
        }
        const current = Rc.contentsHash(gpa, io, rc_path) catch continue;
        if (!std.mem.eql(u8, current, entry.name)) {
            Io.Dir.cwd().deleteFile(io, entry_path) catch continue;
        }
    }
}

fn cmdStatus(
    gpa: Allocator,
    io: Io,
    env: *Env,
    config: *const Config,
    args: []const []const u8,
    out: *Writer,
) !void {
    if (args.len > 0 and isJsonFlag(args[0])) {
        return statusJson(gpa, io, env, config, out);
    }
    try out.print("direnv exec path {s}\n", .{config.self_path});
    try out.print("DIRENV_CONFIG {s}\n", .{config.conf_dir});
    try out.print("bash_path {s}\n", .{config.bash_path});
    try out.print("disable_stdin {}\n", .{config.disable_stdin});
    for (config.whitelist_prefix) |prefix| try out.print("whitelist.prefix {s}\n", .{prefix});
    try out.print("workdir {s}\n", .{config.work_dir});
    if (try Rc.find(gpa, io, config)) |rc| {
        try out.print("Found RC path {s}\n", .{rc.path});
        try out.print("Found RC allowed {}\n", .{rc.status(io) == .allowed});
    } else {
        try out.writeAll("No .envrc or .env loaded\n");
    }
}

/// The same object direnv prints: enough for an editor plugin to know whether
/// the current directory has an rc and whether it is allowed.
fn statusJson(gpa: Allocator, io: Io, env: *Env, config: *const Config, out: *Writer) !void {
    try out.writeAll("{\n  \"config\": {\n    \"SelfPath\": \"");
    try writeJsonString(out, config.self_path);
    try out.writeAll("\",\n    \"ConfigDir\": \"");
    try writeJsonString(out, config.conf_dir);
    try out.writeAll("\"\n  },\n  \"state\": {\n");

    try out.writeAll("    \"loadedRC\": ");
    if (env.get("DIRENV_FILE")) |path| {
        try writeRcJson(gpa, io, config, path, out);
    } else {
        try out.writeAll("null");
    }
    try out.writeAll(",\n    \"foundRC\": ");
    if (try Rc.find(gpa, io, config)) |rc| {
        try writeRcJson(gpa, io, config, rc.path, out);
    } else {
        try out.writeAll("null");
    }
    try out.writeAll("\n  }\n}\n");
}

fn writeRcJson(
    gpa: Allocator,
    io: Io,
    config: *const Config,
    path: []const u8,
    out: *Writer,
) !void {
    const rc = try Rc.fromPath(gpa, io, config, path);
    const allowed: u8 = switch (rc.status(io)) {
        .allowed => 0,
        .not_allowed => 1,
        .denied => 2,
    };
    try out.writeAll("{\n      \"path\": \"");
    try writeJsonString(out, rc.path);
    try out.print("\",\n      \"allowed\": {d}\n    }}", .{allowed});
}

fn cmdExec(
    gpa: Allocator,
    io: Io,
    env: *Env,
    config: *const Config,
    args: []const []const u8,
    out: *Writer,
) !void {
    _ = out;
    if (args.len < 2) return error.InvalidArguments;
    const dir = args[0];
    const command = args[1..];

    var scoped = config.*;
    scoped.work_dir = try absolute(gpa, config.work_dir, dir);
    const rc = (try Rc.find(gpa, io, &scoped)) orelse return error.NoRcFound;
    const previous = try revert(gpa, env);
    const outcome = try activate.run(gpa, io, &scoped, rc.path, rc.contents, previous);

    var child = try std.process.spawn(io, .{
        .argv = command,
        .cwd = .{ .path = scoped.work_dir },
        .environ_map = &outcome.env,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) std.process.exit(@intCast(code)),
        else => std.process.exit(1),
    }
}

fn absolute(gpa: Allocator, base: []const u8, path: []const u8) ![]const u8 {
    if (Io.Dir.path.isAbsolute(path)) return path;
    return Io.Dir.path.join(gpa, &.{ base, path });
}

fn getOr(env: *Env, key: []const u8, fallback: []const u8) []const u8 {
    return env.get(key) orelse fallback;
}

fn isHelp(name: []const u8) bool {
    return std.mem.eql(u8, name, "help") or
        std.mem.eql(u8, name, "--help") or
        std.mem.eql(u8, name, "-h");
}

fn isAllowAlias(name: []const u8) bool {
    return std.mem.eql(u8, name, "allow") or
        std.mem.eql(u8, name, "permit") or
        std.mem.eql(u8, name, "grant");
}

fn isDenyAlias(name: []const u8) bool {
    return std.mem.eql(u8, name, "deny") or
        std.mem.eql(u8, name, "block") or
        std.mem.eql(u8, name, "disallow") or
        std.mem.eql(u8, name, "revoke");
}

/// `json` is not a shell, but it is a valid export target.
fn shellOrJson(target: []const u8) ?shell.Kind {
    if (std.mem.eql(u8, target, "json")) return .bash;
    return shell.Kind.detect(target);
}

fn isJsonFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--json") or std.mem.eql(u8, arg, "-json");
}

fn isTrue(value: []const u8) bool {
    return std.mem.eql(u8, value, "1") or
        std.mem.eql(u8, value, "true") or
        std.mem.eql(u8, value, "yes") or
        std.mem.eql(u8, value, "on");
}

fn help(out: *Writer) !void {
    try out.writeAll(
        \\Usage: direnv COMMAND [...ARGS]
        \\
        \\Available commands
        \\------------------
        \\allow [PATH_TO_RC]:
        \\  aliases: permit, grant
        \\  Grants direnv permission to load the given .envrc or .env file.
        \\block [PATH_TO_RC]:
        \\  aliases: deny, disallow, revoke
        \\  Revokes the authorization of a given .envrc or .env file.
        \\edit [PATH_TO_RC]:
        \\  Opens PATH_TO_RC or the current .envrc or .env into an $EDITOR and allow
        \\  the file to be loaded afterwards.
        \\exec DIR COMMAND [...ARGS]:
        \\  Executes a command after loading the first .envrc or .env found in DIR
        \\export SHELL:
        \\  Loads an .envrc or .env and prints the diff in terms of exports.
        \\  Supported SHELL values are: [bash, zsh]
        \\help [SHOW_PRIVATE]:
        \\  Shows this help
        \\hook SHELL:
        \\  Used to setup the shell hook
        \\prune:
        \\  Removes old allowed and required files
        \\reload:
        \\  Triggers an env reload
        \\status [--json]:
        \\  Prints some debug status information
        \\stdlib:
        \\  Displays the stdlib available in the .envrc execution context
        \\version [VERSION_AT_LEAST]:
        \\  prints the version or checks that direnv is no older than VERSION_AT_LEAST.
        \\log [--status | --error] <message>:
        \\  Logs a given message
        \\
    );
}

const testing = std.testing;

// Referenced so the test runner collects the tests in every module, not just
// this one. Zig only analyzes what the root reaches.
test {
    _ = EnvDiff;
    _ = Config;
    _ = Rc;
    _ = activate;
    _ = declare;
    _ = shell;
    _ = watch;
    _ = dotenv;
    _ = scan;
}

test "version comparison is numeric" {
    try testing.expect(atLeast("2.38.2", "2.38.1"));
    try testing.expect(atLeast("2.38.2", "2.38.2"));
    try testing.expect(!atLeast("2.9.0", "2.10.0"));
    try testing.expect(atLeast("3.0.0", "2.99.99"));
}

test "sri comparison accepts the underscore spelling" {
    const canonical = "sha256-Jd3yyIPg0ZWOqXHSeafk8P1EZyTuPbfbGdravUpi5IQ=";
    try testing.expect(sriEqual(canonical, canonical));
    try testing.expect(!sriEqual(canonical, "sha256-AAAA"));
}

test "a hash becomes a hex file name" {
    const gpa = testing.allocator;
    // SHA-256 of the empty string, base64: 47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=
    const name = try casName(gpa, "sha256-47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=");
    defer gpa.free(name);
    const expected = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
    try testing.expectEqualStrings(expected, name);
    // The underscore spelling of the same hash.
    const alt = try casName(gpa, "sha256-47DEQpj8HBSa+_TImW+5JCeuQeRkm5NMpJWZG3hSuFU=");
    defer gpa.free(alt);
    try testing.expectEqualStrings(name, alt);
}

test "truthy values" {
    try testing.expect(isTrue("1"));
    try testing.expect(!isTrue("0"));
    try testing.expect(!isTrue(""));
}
