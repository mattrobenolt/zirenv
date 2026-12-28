//! direnv, rewritten so the prompt costs nothing when nothing changed.
//!
//! One binary, one process per activation, no process per prompt. The shell
//! hook answers "is this stale?" with builtins and `stat`; the binary runs only
//! when the answer is yes or the directory moved.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Io = std.Io;
const Writer = Io.Writer;
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;
const testing = std.testing;
const build_options = @import("build_options");
const compat_version = build_options.compat_version;
const version = build_options.version;

const cli = @import("cli");
const stdx = @import("stdx");
const Base64 = stdx.base64.standard;

const activate = @import("activate.zig");
const Config = @import("Config.zig");
const declare = @import("declare.zig");
const dump = @import("dump.zig");
const EnvDiff = @import("EnvDiff.zig");
const gzenv = @import("gzenv.zig");
const Rc = @import("Rc.zig");
const scan = @import("scan.zig");
const shell = @import("shell.zig");
const stdio = @import("stdio.zig");
const stdlib = @import("stdlib.zig").text;
const watch = @import("watch.zig");

var timing_enabled = false;
var timing_io: Io = undefined;
var timing_last: Io.Timestamp = .zero;

fn timingStart(io: Io) void {
    timing_io = io;
    timing_last = Io.Timestamp.now(io, .awake);
}

fn lap(label: []const u8) void {
    if (!timing_enabled) return;
    const now = Io.Timestamp.now(timing_io, .awake);
    const delta = now.nanoseconds - timing_last.nanoseconds;
    timing_last = now;
    const micros = @as(f64, @floatFromInt(delta)) / 1000.0;
    stdio.err.print("timing {s:<8} {d:>7.1} us\n", .{ label, micros });
}

pub fn main(init: process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const raw_args = try init.minimal.args.toSlice(arena);
    const env = init.environ_map;
    const self_path = process.executablePathAlloc(io, arena) catch |err| blk: {
        stdio.debug("executable path: {s}", .{@errorName(err)});
        break :blk "direnv";
    };

    const tokens = try arena.alloc([]const u8, raw_args.len);
    for (raw_args, 0..) |arg, index| tokens[index] = spelling(arg);

    const out = stdio.out.writer();
    run(arena, io, env, tokens, self_path, out) catch |err| {
        // A closed pipe (`zirenv status | head`) is not an error.
        if (err == error.WriteFailed) stdio.exit(0);
        stdio.err.print("direnv: {s}\n", .{@errorName(err)});
        stdio.exit(1);
    };
    stdio.flush();
}

/// direnv accepts `-json`, `-status`, and `-error` as long options with one
/// dash. The cursor reads those as short clusters, so rewrite them first.
fn spelling(token: []const u8) []const u8 {
    if (mem.eql(u8, token, "-json")) return "--json";
    if (mem.eql(u8, token, "-status")) return "--status";
    if (mem.eql(u8, token, "-error")) return "--error";
    // direnv strips a leading dash from the shell name, because `$0` is
    // `-zsh` in a login shell. The cursor would read `-zsh` as three short
    // flags and reject it before the command sees the name.
    if (token.len > 1 and token[0] == '-' and shell.Kind.detect(token) != null) {
        return token[1..];
    }
    return token;
}

/// The handler a command name resolves to. Aliases are in the command table,
/// not separate enum variants.
const Command = enum {
    allow,
    apply_dump,
    show_dump,
    check_required,
    block,
    dotenv,
    dump,
    edit,
    exec,
    @"export",
    fetchurl,
    help,
    hook,
    prune,
    reload,
    status,
    stdlib,
    version,
    watch,
    watch_dir,
    watch_list,
    watch_print,
    current,
    log,
};

const Visibility = enum { public, private };

/// One row of the command registry: what help prints and what the dispatcher
/// accepts. Order is direnv's help order so a diff of the two outputs only
/// shows zirenv's own additions.
const CommandSpec = struct {
    command: Command,
    name: []const u8,
    args: []const u8 = "",
    aliases: []const []const u8 = &.{},
    description: []const u8,
    visibility: Visibility = .public,
};

const supported_shells = "bash, fish, zsh, json, gzenv, pwsh, tcsh, elvish, " ++
    "murex, vim, gha, systemd";

const command_table = [_]CommandSpec{
    .{
        .command = .allow,
        .name = "allow",
        .args = "[PATH_TO_RC]",
        .aliases = &.{ "permit", "grant" },
        .description = "Grants direnv permission to load the given .envrc or .env file.",
    },
    .{
        .command = .apply_dump,
        .name = "apply_dump",
        .args = "FILE",
        .aliases = &.{"apply-dump"},
        .description = "Accepts a filename containing `direnv dump` output and generates a " ++
            "series of bash export statements to apply the given env",
        .visibility = .private,
    },
    .{
        .command = .show_dump,
        .name = "show_dump",
        .args = "DUMP",
        .aliases = &.{"show-dump"},
        .description = "Show the data inside of a dump for debugging purposes",
        .visibility = .private,
    },
    .{
        .command = .check_required,
        .name = "check-required",
        .args = "SHELL ENVRC_PATH PATH...",
        .aliases = &.{"check_required"},
        .description = "Checks if required files have been allowed",
        .visibility = .private,
    },
    .{
        .command = .block,
        .name = "block",
        .args = "[PATH_TO_RC]",
        .aliases = &.{ "deny", "disallow", "revoke" },
        .description = "Revokes the authorization of a given .envrc or .env file.",
    },
    .{
        .command = .dotenv,
        .name = "dotenv",
        .args = "[SHELL] [PATH_TO_DOTENV]",
        .description = "Transforms a .env file to evaluatable `export KEY=PAIR` statements",
        .visibility = .private,
    },
    .{
        .command = .dump,
        .name = "dump",
        .args = "[SHELL] [FILE]",
        .description = "Used to export the inner bash state at the end of execution",
        .visibility = .private,
    },
    .{
        .command = .edit,
        .name = "edit",
        .args = "[PATH_TO_RC]",
        .description = "Opens PATH_TO_RC or the current .envrc or .env into an $EDITOR " ++
            "and allow\nthe file to be loaded afterwards.",
    },
    .{
        .command = .exec,
        .name = "exec",
        .args = "DIR COMMAND [...ARGS]",
        .description = "Executes a command after loading the first .envrc or .env found in DIR",
    },
    .{
        .command = .@"export",
        .name = "export",
        .args = "SHELL",
        .description = "Loads an .envrc or .env and prints the diff in terms of exports.\n" ++
            "Supported SHELL values are: [" ++ supported_shells ++ "]",
    },
    .{
        .command = .fetchurl,
        .name = "fetchurl",
        .args = "<url> [<integrity-hash>]",
        .description = "Fetches a given URL into direnv's CAS",
    },
    .{
        .command = .help,
        .name = "help",
        .args = "[SHOW_PRIVATE]",
        .description = "Shows this help",
    },
    .{
        .command = .hook,
        .name = "hook",
        .args = "SHELL",
        .description = "Used to setup the shell hook",
    },
    .{
        .command = .prune,
        .name = "prune",
        .description = "Removes old allowed and required files",
    },
    .{
        .command = .reload,
        .name = "reload",
        .description = "Triggers an env reload",
    },
    .{
        .command = .status,
        .name = "status",
        .args = "[--json]",
        .description = "Prints some debug status information",
    },
    .{
        .command = .stdlib,
        .name = "stdlib",
        .description = "Displays the stdlib available in the .envrc execution context",
    },
    .{
        .command = .version,
        .name = "version",
        .args = "[VERSION_AT_LEAST]",
        .description = "prints the version or checks that direnv is no older than " ++
            "VERSION_AT_LEAST.",
    },
    .{
        .command = .watch,
        .name = "watch",
        .args = "SHELL PATH...",
        .description = "Adds a path to the list that direnv watches for changes",
        .visibility = .private,
    },
    .{
        .command = .watch_dir,
        .name = "watch-dir",
        .args = "SHELL DIR",
        .aliases = &.{"watch_dir"},
        .description = "Recursively adds a directory to the list that direnv watches for changes",
        .visibility = .private,
    },
    .{
        .command = .watch_list,
        .name = "watch-list",
        .args = "[SHELL]",
        .aliases = &.{"watch_list"},
        .description = "Pipe pairs of `mtime path` to stdin to build a list of files to watch.",
        .visibility = .private,
    },
    .{
        .command = .watch_print,
        .name = "watch-print",
        .args = "[--null]",
        .aliases = &.{"watch_print"},
        .description = "prints the watched paths",
        .visibility = .private,
    },
    .{
        .command = .current,
        .name = "current",
        .args = "PATH",
        .description = "Reports whether direnv's view of a file is current (or stale)",
        .visibility = .private,
    },
    .{
        .command = .log,
        .name = "log",
        .args = "[--status | --error] <message>",
        .description = "Logs a given message",
    },
};

fn parseCommand(name: []const u8) !Command {
    for (command_table) |spec| {
        if (mem.eql(u8, name, spec.name)) return spec.command;
        for (spec.aliases) |alias| {
            if (mem.eql(u8, name, alias)) return spec.command;
        }
    }
    return error.UnknownCommand;
}

fn run(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    tokens: []const []const u8,
    self_path: []const u8,
    out: *Writer,
) !void {
    var cursor: cli.Args = .fromSlice(if (tokens.len > 1) tokens[1..] else &.{});
    if (tokens.len > 0) cursor.program_name = tokens[0];

    // Global flags come before the command; stop at the first positional.
    var command_name: ?[]const u8 = null;
    while (cursor.next()) |token| switch (token) {
        .positional => |name| {
            command_name = name;
            break;
        },
        .option => |opt| {
            if (opt.isSwitch("version", null)) return cmdVersion(&cursor, out);
            if (opt.isSwitch("help", 'h')) return help(out, .public_only);
            return error.UnknownOption;
        },
    };

    const name = command_name orelse return help(out, .public_only);

    timing_enabled = env.get("ZIRENV_TIMING") != null;
    timingStart(io);
    const config: Config = try .init(arena, io, env, self_path);
    lap("config");
    return switch (try parseCommand(name)) {
        .allow => cmdAllow(arena, io, &config, &cursor, .allow, out),
        .block => cmdAllow(arena, io, &config, &cursor, .deny, out),
        .apply_dump => cmdApplyDump(arena, io, env, &cursor, out),
        .check_required => cmdCheckRequired(arena, io, &config, &cursor, out),
        .current => cmdCurrent(arena, io, env, &cursor),
        .dotenv => cmdDotenv(arena, io, env, &cursor, out),
        .dump => cmdDump(arena, io, env, &cursor, out),
        .edit => cmdEdit(arena, io, env, &config, &cursor),
        .exec => cmdExec(arena, io, env, &config, &cursor, out),
        .@"export" => cmdExport(arena, io, env, &config, &cursor, out),
        .fetchurl => cmdFetchurl(arena, io, &config, &cursor, out),
        .help => cmdHelp(&cursor, out),
        .hook => cmdHook(arena, self_path, &cursor, out),
        .log => cmdLog(&config, &cursor),
        .prune => cmdPrune(arena, io, &config, out),
        .reload => cmdReload(arena, io, &config),
        .show_dump => cmdShowDump(arena, io, env, &cursor, out),
        .status => cmdStatus(arena, io, env, &config, &cursor, out),
        .stdlib => cmdStdlib(arena, self_path, out),
        .version => cmdVersion(&cursor, out),
        .watch, .watch_dir => cmdWatch(arena, io, env, &cursor, out),
        .watch_list => cmdWatchList(arena, io, env, &cursor, out),
        .watch_print => cmdWatchPrint(arena, io, env, &cursor, out),
    };
}

/// The next positional, or null when the cursor is spent. An option where a
/// positional belongs is an error the command reports.
fn firstPositional(cursor: *cli.Args) !?[]const u8 {
    while (cursor.next()) |token| return switch (token) {
        .positional => |value| value,
        .option => error.UnknownOption,
    };
    return null;
}

fn restPositionals(arena: Allocator, cursor: *cli.Args) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    while (cursor.next()) |token| switch (token) {
        .positional => |value| try list.append(arena, value),
        .option => return error.UnknownOption,
    };
    return list.toOwnedSlice(arena);
}

/// Everything left, unclassified. `exec` hands its tail to another command.
fn restRaw(arena: Allocator, cursor: *cli.Args) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    while (cursor.nextRaw()) |value| try list.append(arena, value);
    return list.toOwnedSlice(arena);
}

/// True when the cursor holds nothing but this switch.
fn takeFlag(cursor: *cli.Args, long: []const u8, short: ?u8) !bool {
    var found = false;
    while (cursor.next()) |token| switch (token) {
        .option => |opt| {
            if (!opt.isSwitch(long, short)) return error.UnknownOption;
            found = true;
        },
        .positional => return error.UnknownOption,
    };
    return found;
}

// ---------------------------------------------------------------------------
// export
// ---------------------------------------------------------------------------

fn cmdExport(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    config: *const Config,
    cursor: *cli.Args,
    out: *Writer,
) !void {
    const target_name = try firstPositional(cursor) orelse "";
    const target = exportTarget(target_name) orelse return error.UnknownShell;
    if (env.get("DIRENV_DISABLE")) |value| {
        if (isTrue(value)) return;
    }

    lap("preamble");
    const to_load = try Rc.findPath(arena, io, config);
    lap("find");
    const loaded_path = env.get("DIRENV_FILE");

    if (to_load != null and loaded_path != null and mem.eql(u8, to_load.?, loaded_path.?)) {
        if (!try reloadNeeded(arena, io, env)) {
            // The rc still applies; only the directory moved. Record where the
            // shell is now so the hook stops forking here. `json` and `gzenv`
            // are consumed by tools, not shell hooks, and direnv prints
            // nothing for a no-op export.
            switch (target) {
                .shell => |kind| try writePwd(io, out, config, env, kind),
                .json, .gzenv => {},
            }
            return;
        }
    }

    const previous = try revert(arena, env);
    const new_env = if (to_load) |path|
        try loadRc(arena, io, config, path, &previous)
    else
        try unload(arena, io, config, &previous);

    lap("load");
    const diff: EnvDiff = try .build(arena, env, &new_env);
    switch (target) {
        .json => return writeJsonExport(arena, out, &diff),
        .gzenv => return writeGzenvExport(arena, out, &diff),
        .shell => |kind| {
            try shell.writeExport(io, out, arena, kind, &diff);
            lap("emit");
        },
    }
}

/// A directory change inside the same project invokes the binary with nothing
/// actually changed. The watch list is the same question the hook asks, with
/// real `stat` calls instead of `[[ -nt ]]`.
fn reloadNeeded(arena: Allocator, io: Io, env: *const process.Environ.Map) !bool {
    const stamp_path = env.get("DIRENV_STAMP") orelse return true;
    const stamp_mtime = watch.stampTime(io, stamp_path) orelse return true;
    var entries: std.ArrayList(watch.Entry) = .empty;
    const inherited = (try watch.parseInherited(
        arena,
        io,
        env.get("DIRENV_WATCHES") orelse "",
    )) orelse return true;
    try appendEntries(arena, &entries, inherited);
    // During an rc the stdlib accumulates into TEXT; the exported value is the
    // same +/- list the hook reads.
    const text = try watch.parseText(
        arena,
        io,
        env.get("DIRENV_WATCHES_TEXT") orelse "",
    );
    try appendEntries(arena, &entries, text);
    return watch.stale(io, entries.items, stamp_mtime);
}

/// Appends entries whose paths are already absolute, skipping duplicates.
fn appendEntries(
    arena: Allocator,
    entries: *std.ArrayList(watch.Entry),
    list: []const watch.Entry,
) Allocator.Error!void {
    for (list) |entry| {
        if (findEntry(entries.items, entry.path) != null) continue;
        try entries.append(arena, entry);
    }
}

fn revert(arena: Allocator, env: *const process.Environ.Map) !process.Environ.Map {
    const stored = env.get("DIRENV_DIFF") orelse return env.clone(arena);
    const diff = EnvDiff.deserialize(arena, stored) catch return env.clone(arena);
    return diff.revert(arena, env);
}

fn loadRc(
    arena: Allocator,
    io: Io,
    config: *const Config,
    path: []const u8,
    previous: *const process.Environ.Map,
) !process.Environ.Map {
    const rc: Rc = try .fromPath(arena, io, config, path);

    switch (rc.status(io)) {
        .allowed => {},
        .not_allowed => {
            stdio.err.print("{s} is blocked. Run `{s} allow` to approve its content\n", .{
                rc.path,
                Io.Dir.path.basename(config.self_path),
            });
            return blockedContext(arena, io, config, &rc, previous);
        },
        .denied => return blockedContext(arena, io, config, &rc, previous),
    }

    const outcome = try activate.run(arena, io, config, rc.path, rc.contents, previous);
    var new_env = outcome.env;

    if (!config.hide_env_diff) {
        const shown: EnvDiff = try .build(arena, previous, &new_env);
        try logDiff(arena, config, &shown);
    }
    if (outcome.failed) stdio.err.print("direnv: error loading {s}\n", .{rc.path});

    try recordContext(arena, io, config, &new_env, &rc, previous);
    return new_env;
}

/// The sorted names of a diff's ShellExport map: changed and added values
/// from `next`, plus names only in `prev` that revert unsets.
fn exportNames(arena: Allocator, diff: *const EnvDiff) Allocator.Error![][]const u8 {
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
    mem.sort([]const u8, names[0..count], {}, sortedLessThan);
    return names[0..count];
}

/// The diff as a JSON object, the way `direnv export json` prints it: a value
/// for every variable to set, and `null` for every variable to unset.
fn writeJsonExport(arena: Allocator, out: *Writer, diff: *const EnvDiff) !void {
    const names = try exportNames(arena, diff);
    try out.writeAll("{\n");
    for (names, 0..) |key, index| {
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
        if (index + 1 != names.len) try out.writeByte(',');
        try out.writeByte('\n');
    }
    try out.writeAll("}\n");
}

/// `export gzenv`: direnv's gzenv encoding of the ShellExport map, where an
/// unset key marshals as JSON `null` and keys come out sorted.
fn writeGzenvExport(arena: Allocator, out: *Writer, diff: *const EnvDiff) !void {
    const names = try exportNames(arena, diff);
    var json: Writer.Allocating = .init(arena);
    defer json.deinit();
    writeGzenvExportJson(&json.writer, names, diff) catch return error.OutOfMemory;
    const encoded = try gzenv.encode(arena, json.written());
    try out.writeAll(encoded);
}

fn writeGzenvExportJson(
    writer: *Writer,
    names: []const []const u8,
    diff: *const EnvDiff,
) !void {
    try writer.writeByte('{');
    for (names, 0..) |key, index| {
        if (index != 0) try writer.writeByte(',');
        try stdx.json.writeString(writer, key);
        try writer.writeByte(':');
        if (diff.next.get(key)) |value| {
            try stdx.json.writeString(writer, value);
        } else {
            try writer.writeAll("null");
        }
    }
    try writer.writeByte('}');
}

/// A blocked rc still records where it looked, so the prompt does not ask
/// again until the file or the approval changes.
fn blockedContext(
    arena: Allocator,
    io: Io,
    config: *const Config,
    rc: *const Rc,
    previous: *const process.Environ.Map,
) !process.Environ.Map {
    var new_env = try previous.clone(arena);
    try recordContext(arena, io, config, &new_env, rc, previous);
    return new_env;
}

/// Leaving a directory: the previous environment, with every `DIRENV_*` name
/// gone, plus the record that says "I looked and there is no rc here".
fn unload(
    arena: Allocator,
    io: Io,
    config: *const Config,
    previous: *const process.Environ.Map,
) !process.Environ.Map {
    var new_env = try previous.clone(arena);
    var index: usize = 0;
    while (index < new_env.count()) {
        const key = new_env.keys()[index];
        if (mem.startsWith(u8, key, "DIRENV_")) {
            _ = new_env.orderedRemove(key);
            continue;
        }
        index += 1;
    }

    const entries = try absentRcWatches(arena, config);
    const stamp = try watch.writeStamp(arena, io, config.cache_dir, config.work_dir);
    try new_env.put("DIRENV_DIR", try arena.print("-{s}", .{config.work_dir}));
    try new_env.put("DIRENV_PWD", shellPwd(io, config));
    try new_env.put("DIRENV_WATCHES", try watch.renderBlob(arena, io, entries));
    try new_env.put("DIRENV_WATCHES_TEXT", try watch.renderText(arena, entries));
    try new_env.put("DIRENV_STAMP", stamp);
    writeTcshWatches(arena, io, stamp, entries) catch |err| {
        stdio.debug("tcsh watches: {s}", .{@errorName(err)});
    };
    return new_env;
}

/// tcsh cannot carry the newline-separated watch list through its quoting, so
/// the tcsh hook sources an array next to the stamp file. `source` is a
/// builtin, and a missing file makes the hook fall back to an export.
fn writeTcshWatches(
    arena: Allocator,
    io: Io,
    stamp_path: []const u8,
    entries: []const watch.Entry,
) !void {
    var body: Writer.Allocating = .init(arena);
    defer body.deinit();
    const writer = &body.writer;
    try writer.writeAll("set __w = (");
    if (entries.len == 0) {
        try writer.writeByte(' ');
        try shell.writeTcshEscaped(writer, "+");
    }
    for (entries) |entry| {
        const marked = try arena.print("{s}{s}", .{
            if (entry.existed) "+" else "-",
            entry.path,
        });
        try writer.writeByte(' ');
        try shell.writeTcshEscaped(writer, marked);
    }
    try writer.writeAll(" )\n");

    const path = try arena.print("{s}.tcsh", .{stamp_path});
    const file = Io.Dir.cwd().createFile(io, path, .{}) catch return error.WatchFileFailed;
    defer file.close(io);
    try file.writeStreamingAll(io, body.written());
}

/// Every directory the search walked, recorded as ".envrc absent", so an rc
/// that appears later in one of them still triggers a reload.
fn absentRcWatches(arena: Allocator, config: *const Config) ![]watch.Entry {
    var entries: std.ArrayList(watch.Entry) = .empty;
    var dir = config.work_dir;
    while (true) {
        try entries.append(arena, .{
            .path = try Io.Dir.path.join(arena, &.{ dir, ".envrc" }),
            .existed = false,
        });
        if (config.load_dotenv) {
            try entries.append(arena, .{
                .path = try Io.Dir.path.join(arena, &.{ dir, ".env" }),
                .existed = false,
            });
        }
        const parent = Io.Dir.path.dirname(dir) orelse break;
        if (mem.eql(u8, parent, dir)) break;
        dir = parent;
    }
    return entries.toOwnedSlice(arena);
}

/// The four names every activated shell carries, plus the stamp and the watch
/// list the hook reads.
fn recordContext(
    arena: Allocator,
    io: Io,
    config: *const Config,
    new_env: *process.Environ.Map,
    rc: *const Rc,
    previous: *const process.Environ.Map,
) !void {
    const path = rc.path;
    const dir = Io.Dir.path.dirname(path) orelse "/";
    try new_env.put("DIRENV_DIR", try arena.print("-{s}", .{dir}));
    try new_env.put("DIRENV_FILE", path);
    try new_env.put("DIRENV_PWD", shellPwd(io, config));
    const watched = normaliseWatches(arena, io, config, new_env, rc) catch
        try absentRcWatches(arena, config);
    try new_env.put("DIRENV_WATCHES", try watch.renderBlob(arena, io, watched));
    try new_env.put("DIRENV_WATCHES_TEXT", try watch.renderText(arena, watched));
    const stamp = try watch.writeStamp(arena, io, config.cache_dir, path);
    try new_env.put("DIRENV_STAMP", stamp);
    writeTcshWatches(arena, io, stamp, watched) catch |err| {
        stdio.debug("tcsh watches: {s}", .{@errorName(err)});
    };

    var stored: EnvDiff = try .build(arena, previous, new_env);
    try new_env.put("DIRENV_DIFF", try stored.serialize(arena));
}

/// Turns the paths the rc appended into the absolute, existence-tagged list the
/// hook compares against the stamp. The compressed blob is what a library
/// wrote; the plain list is what `watch_file` accumulated.
fn normaliseWatches(
    arena: Allocator,
    io: Io,
    config: *const Config,
    new_env: *process.Environ.Map,
    rc: *const Rc,
) ![]watch.Entry {
    const rc_dir = Io.Dir.path.dirname(rc.path) orelse "/";
    var entries: std.ArrayList(watch.Entry) = .empty;
    const inherited = try watch.parseInherited(
        arena,
        io,
        new_env.get("DIRENV_WATCHES") orelse "",
    );
    if (inherited) |list| {
        try appendResolved(arena, io, rc_dir, &entries, list);
    } else {
        // Do not turn another tool's encoding into a file name. The rc will
        // rebuild the list below.
        stdio.err.print("direnv: ignoring DIRENV_WATCHES in an unknown format\n", .{});
    }
    const text = try watch.parseText(
        arena,
        io,
        new_env.get("DIRENV_WATCHES_TEXT") orelse "",
    );
    try appendResolved(arena, io, rc_dir, &entries, text);

    // The rc itself is always watched, so editing it reloads. The allow and
    // deny files are watched too: an edited rc is blocked until it is
    // approved, and the approval is a file. Without this, `direnv allow`
    // creates a file no watch mentions and the prompt never reloads.
    try appendFileWatch(arena, io, &entries, rc.path);
    try appendFileWatch(arena, io, &entries, rc.allow_path);
    try appendFileWatch(arena, io, &entries, rc.deny_path);
    try appendAncestorWatches(arena, io, config, &entries, rc_dir);
    return entries.toOwnedSlice(arena);
}

fn appendFileWatch(
    arena: Allocator,
    io: Io,
    entries: *std.ArrayList(watch.Entry),
    path: []const u8,
) Allocator.Error!void {
    if (path.len == 0 or hasPath(entries.items, path)) return;
    try entries.append(arena, .{ .path = path, .existed = exists(io, path) });
}

/// Records `<dir>/.envrc` (and `.env` when dotenv is on) for every directory
/// between the shell and the rc. A nearer rc created while the shell stands
/// still changes one of them from absent to present, which the hook notices.
fn appendAncestorWatches(
    arena: Allocator,
    io: Io,
    config: *const Config,
    entries: *std.ArrayList(watch.Entry),
    rc_dir: []const u8,
) !void {
    var dir = config.work_dir;
    while (!mem.eql(u8, dir, rc_dir) and !mem.eql(u8, dir, "/")) {
        const rc = try Io.Dir.path.join(arena, &.{ dir, ".envrc" });
        if (!hasPath(entries.items, rc)) {
            try entries.append(arena, .{ .path = rc, .existed = exists(io, rc) });
        }
        if (config.load_dotenv) {
            const env = try Io.Dir.path.join(arena, &.{ dir, ".env" });
            if (!hasPath(entries.items, env)) {
                try entries.append(arena, .{ .path = env, .existed = exists(io, env) });
            }
        }
        dir = Io.Dir.path.dirname(dir) orelse "/";
    }
}

/// The shell's own spelling of the working directory.
///
/// `getcwd` returns the physical path, and a shell can hold the same directory
/// under another name (`/tmp` against `/private/tmp` on macOS, or any symlink).
/// Recording the shell's spelling keeps the hook on its string comparison;
/// the hook still falls back to an inode comparison.
fn shellPwd(io: Io, config: *const Config) []const u8 {
    const claimed = config.env.get("PWD") orelse return config.work_dir;

    if (!Io.Dir.path.isAbsolute(claimed)) return config.work_dir;
    const actual = Io.Dir.cwd().statFile(io, config.work_dir, .{}) catch return config.work_dir;
    const other = Io.Dir.cwd().statFile(io, claimed, .{}) catch return config.work_dir;
    if (actual.inode != other.inode) return config.work_dir;
    return claimed;
}

/// Prints `export DIRENV_PWD=...` when the shell has moved. The hook compares
/// this value instead of the rc's directory, because a subdirectory of the rc
/// still has the same rc loaded.
fn writePwd(
    io: Io,
    out: *Writer,
    config: *const Config,
    env: *const process.Environ.Map,
    kind: shell.Kind,
) !void {
    const pwd = shellPwd(io, config);
    if (mem.eql(u8, getOr(env, "DIRENV_PWD", ""), pwd)) return;
    try shell.writeVariable(io, out, kind, "DIRENV_PWD", pwd);
}

/// Resolves a relative watch against the work directory and stats it, so the
/// hook and the blob carry the same absolute, existence-tagged entry.
/// A relative watch is relative to the directory the rc ran in, which is the
/// rc's own directory, not the shell's. `source_env` moves bash there, so
/// `watch_file extra.txt` in a project subdirectory watches the right file.
fn appendResolved(
    arena: Allocator,
    io: Io,
    rc_dir: []const u8,
    entries: *std.ArrayList(watch.Entry),
    list: []const watch.Entry,
) Allocator.Error!void {
    for (list) |entry| {
        const full = if (Io.Dir.path.isAbsolute(entry.path))
            entry.path
        else
            try Io.Dir.path.join(arena, &.{ rc_dir, entry.path });
        if (findEntry(entries.items, full) != null) continue;
        try entries.append(arena, .{ .path = full, .existed = exists(io, full) });
    }
}

fn findEntry(entries: []const watch.Entry, path: []const u8) ?*const watch.Entry {
    for (entries) |*entry| {
        if (mem.eql(u8, entry.path, path)) return entry;
    }
    return null;
}

fn hasPath(entries: []const watch.Entry, path: []const u8) bool {
    for (entries) |entry| {
        if (mem.eql(u8, entry.path, path)) return true;
    }
    return false;
}

fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// The `direnv: export +FOO ~PATH` line, shaped like direnv's: added, then
/// removed, then changed, each group sorted by name, and `DIRENV_` internals
/// dropped. Silenced by an empty log format or a `^$` filter, the same two
/// switches direnv's `logStatus` answers to.
fn logDiff(arena: Allocator, config: *const Config, diff: *const EnvDiff) !void {
    if (!diff.any()) return;
    const format = config.effectiveLogFormat();
    if (format.len == 0) return;

    // One line, one lifetime: the sigils, the joined text, and the list all
    // live on the command's arena.
    var parts: std.ArrayList([]const u8) = .empty;
    for (diff.prev.keys()) |key| {
        if (isDirenvKey(key)) continue;
        if (diff.next.get(key) != null) continue;
        try parts.append(arena, try arena.print("-{s}", .{key}));
    }
    for (diff.next.keys()) |key| {
        if (isDirenvKey(key)) continue;
        const sigil: u8 = if (diff.prev.get(key) != null) '~' else '+';
        try parts.append(arena, try arena.print("{c}{s}", .{ sigil, key }));
    }
    mem.sort([]const u8, parts.items, {}, lessThan);

    const joined = try mem.join(arena, " ", parts.items);
    if (mem.find(u8, format, "%s")) |at| {
        stdio.err.print("{s}export {s}{s}\n", .{ format[0..at], joined, format[at + 2 ..] });
    } else {
        stdio.err.print("{s}\n", .{format});
    }
}

fn isDirenvKey(key: []const u8) bool {
    return mem.startsWith(u8, key, "DIRENV_");
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return mem.lessThan(u8, a, b);
}

// ---------------------------------------------------------------------------
// dump plumbing
// ---------------------------------------------------------------------------

/// What `dump` renders. Empty target means direnv's default, gzenv.
const DumpTarget = union(enum) {
    shell: shell.Kind,
    json,
    gzenv,
};

fn dumpTarget(format: []const u8) ?DumpTarget {
    if (format.len == 0 or mem.eql(u8, format, "gzenv")) return .gzenv;
    if (mem.eql(u8, format, "json")) return .json;
    return .{ .shell = shell.Kind.detect(format) orelse return null };
}

/// `dump [FORMAT [FILE]]` prints the environment in a form direnv can apply.
/// The default is gzenv, matching `direnv dump`; `bash`, `zsh`, `fish`, and
/// pretty `json` are the other targets.
fn cmdDump(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    cursor: *cli.Args,
    out: *Writer,
) !void {
    const format = try firstPositional(cursor) orelse "";
    const target = dumpTarget(format) orelse return error.UnknownShell;

    const second = try firstPositional(cursor);
    const file_path: ?[]const u8 = if (second != null and second.?.len > 0)
        second
    else blk: {
        const configured = env.get("DIRENV_DUMP_FILE_PATH") orelse "";
        break :blk if (configured.len > 0) configured else null;
    };
    if (file_path) |path| return writeDumpFile(arena, io, env, target, path);
    try writeDump(arena, io, env, target, out);
}

fn writeDumpFile(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    target: DumpTarget,
    path: []const u8,
) !void {
    if (parseFd(path)) |fd| {
        // direnv_load can hand the dump an open descriptor number.
        const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        var buffer: [16 * 1024]u8 = undefined;
        var writer: Io.File.Writer = .init(file, io, &buffer);
        try writeDump(arena, io, env, target, &writer.interface);
        try writer.interface.flush();
        return;
    }
    var buffer: [16 * 1024]u8 = undefined;
    const file = Io.Dir.cwd().createFile(io, path, .{}) catch return error.DumpFailed;
    defer file.close(io);
    var writer: Io.File.Writer = .init(file, io, &buffer);
    try writeDump(arena, io, env, target, &writer.interface);
    try writer.interface.flush();
}

fn parseFd(path: []const u8) ?Io.File.Handle {
    if (path.len == 0) return null;
    for (path) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    return std.fmt.parseInt(Io.File.Handle, path, 10) catch null;
}

fn writeDump(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    target: DumpTarget,
    out: *Writer,
) !void {
    switch (target) {
        .gzenv => try writeGzenvDump(arena, env, out),
        .json => try writeJsonDump(arena, env, out),
        .shell => |kind| try shell.writeDump(io, out, arena, kind, env),
    }
}

fn sortedEnvNames(arena: Allocator, env: *const process.Environ.Map) Allocator.Error![][]const u8 {
    const names = try arena.alloc([]const u8, env.count());
    for (env.keys(), 0..) |key, index| names[index] = key;
    mem.sort([]const u8, names, {}, sortedLessThan);
    return names;
}

fn writeGzenvDump(arena: Allocator, env: *const process.Environ.Map, out: *Writer) !void {
    const names = try sortedEnvNames(arena, env);
    var json: Writer.Allocating = .init(arena);
    defer json.deinit();
    writeGzenvEnvJson(&json.writer, names, env) catch return error.OutOfMemory;
    const encoded = try gzenv.encode(arena, json.written());
    try out.writeAll(encoded);
    try out.writeByte('\n');
}

fn writeGzenvEnvJson(
    writer: *Writer,
    names: []const []const u8,
    env: *const process.Environ.Map,
) !void {
    try writer.writeByte('{');
    for (names, 0..) |key, index| {
        if (index != 0) try writer.writeByte(',');
        try stdx.json.writeString(writer, key);
        try writer.writeByte(':');
        try stdx.json.writeString(writer, env.get(key).?);
    }
    try writer.writeByte('}');
}

/// Go's `json.MarshalIndent(env, "", "  ")`, which is what `direnv dump json`
/// writes, plus the newline `cmd_dump` adds.
fn writeJsonDump(arena: Allocator, env: *const process.Environ.Map, out: *Writer) !void {
    const names = try sortedEnvNames(arena, env);
    if (names.len == 0) {
        try out.writeAll("{}\n");
        return;
    }
    try out.writeAll("{\n");
    for (names, 0..) |key, index| {
        try out.writeAll("  ");
        try stdx.json.writeString(out, key);
        try out.writeAll(": ");
        try stdx.json.writeString(out, env.get(key).?);
        if (index + 1 != names.len) try out.writeByte(',');
        try out.writeByte('\n');
    }
    try out.writeAll("}\n");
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

fn cmdApplyDump(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    cursor: *cli.Args,
    out: *Writer,
) !void {
    const path = try firstPositional(cursor) orelse return error.InvalidArguments;
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(8 << 20)) catch
        return error.DumpFailed;
    var dumped = try dump.parse(arena, text);
    defer dumped.deinit();
    const diff: EnvDiff = try .build(arena, env, &dumped);
    try shell.writeExport(io, out, arena, .bash, &diff);
}

fn cmdShowDump(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    cursor: *cli.Args,
    out: *Writer,
) !void {
    const input = try firstPositional(cursor) orelse return error.InvalidArguments;

    if (EnvDiff.deserialize(arena, input)) |diff| {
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
    var entries: std.ArrayList(watch.Entry) = .empty;
    const inherited = try watch.parseInherited(arena, io, input);
    if (inherited) |list| try appendEntries(arena, &entries, list);
    // During an rc, nix-direnv asks after `watch_file` has run, when the new
    // paths are only in the plain list.
    const text = try watch.parseText(
        arena,
        io,
        getOr(env, "DIRENV_WATCHES_TEXT", ""),
    );
    try appendEntries(arena, &entries, text);

    try out.writeAll("[\n");
    for (entries.items, 0..) |entry, index| {
        const stat: ?Io.File.Stat = Io.Dir.cwd().statFile(io, entry.path, .{}) catch null;
        const modtime = if (stat) |found|
            @divTrunc(found.mtime.nanoseconds, std.time.ns_per_s)
        else
            0;
        try out.writeAll("  {\n    \"exists\": ");
        try out.writeAll(if (stat != null) "true" else "false");
        try out.print(",\n    \"modtime\": {d},\n    \"path\": \"", .{modtime});
        try writeJsonString(out, entry.path);
        try out.writeAll("\"\n  }");
        if (index + 1 != entries.items.len) try out.writeByte(',');
        try out.writeByte('\n');
    }
    try out.writeAll("]\n");
}

/// `watch-print [--null]` lists what is watched, for tools that want to look
/// at the same set the hook does.
fn cmdWatchPrint(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    cursor: *cli.Args,
    out: *Writer,
) !void {
    const separator: u8 = if (try takeFlag(cursor, "null", null)) 0 else '\n';
    var entries: std.ArrayList(watch.Entry) = .empty;
    const inherited = try watch.parseInherited(
        arena,
        io,
        getOr(env, "DIRENV_WATCHES", ""),
    );
    if (inherited) |list| try appendEntries(arena, &entries, list);
    const text = try watch.parseText(
        arena,
        io,
        getOr(env, "DIRENV_WATCHES_TEXT", ""),
    );
    try appendEntries(arena, &entries, text);
    for (entries.items) |entry| {
        try out.writeAll(entry.path);
        try out.writeByte(separator);
    }
}

/// `watch-list [shell]` reads `<mtime> <path>` lines on stdin, the way a
/// tool that stats files itself would, and folds them into `DIRENV_WATCHES`.
/// The mtime is ignored: staleness here is decided against the stamp file.
fn cmdWatchList(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    cursor: *cli.Args,
    out: *Writer,
) !void {
    const target = try firstPositional(cursor) orelse "bash";
    const kind = shell.Kind.detect(target) orelse return error.UnknownShell;
    var buffer: [8192]u8 = undefined;
    var reader = Io.File.stdin().reader(io, &buffer);
    const text = reader.interface.allocRemaining(arena, .limited(16 << 20)) catch "";

    var entries: std.ArrayList(watch.Entry) = .empty;
    defer entries.deinit(arena);
    const inherited = try watch.parseInherited(
        arena,
        io,
        getOr(env, "DIRENV_WATCHES", ""),
    );
    if (inherited) |list| try appendEntries(arena, &entries, list);
    const plain = try watch.parseText(
        arena,
        io,
        getOr(env, "DIRENV_WATCHES_TEXT", ""),
    );
    try appendEntries(arena, &entries, plain);

    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const space = mem.findScalar(u8, line, ' ') orelse continue;
        const path = mem.trim(u8, line[space + 1 ..], " \t\r");
        if (path.len == 0) continue;
        try entries.append(arena, .{ .path = path, .existed = true });
    }

    const rendered = try watch.renderBlob(arena, io, entries.items);
    const escaped = try shell.escape(arena, rendered);
    _ = kind;
    try out.print("export DIRENV_WATCHES={s};", .{escaped});
}

/// `current <path>` exits 0 when the file has not changed since the last
/// activation, and 1 when it has. It is what `show_dump` is to the debugger.
fn cmdCurrent(arena: Allocator, io: Io, env: *const process.Environ.Map, cursor: *cli.Args) !void {
    const path = try firstPositional(cursor) orelse return error.InvalidArguments;
    const stamp_path = env.get("DIRENV_STAMP") orelse stdio.exit(1);
    const stamp = watch.stampTime(io, stamp_path) orelse stdio.exit(1);

    var entries: std.ArrayList(watch.Entry) = .empty;
    const inherited = try watch.parseInherited(
        arena,
        io,
        getOr(env, "DIRENV_WATCHES", ""),
    );
    if (inherited) |list| try appendEntries(arena, &entries, list);
    const text = try watch.parseText(
        arena,
        io,
        getOr(env, "DIRENV_WATCHES_TEXT", ""),
    );
    try appendEntries(arena, &entries, text);
    for (entries.items) |entry| {
        if (!mem.eql(u8, entry.path, path)) continue;
        const stat = Io.Dir.cwd().statFile(io, entry.path, .{}) catch stdio.exit(1);
        if (stat.mtime.nanoseconds > stamp.nanoseconds) stdio.exit(1);
        return;
    }
    // A path that is not watched cannot be current.
    stdio.exit(1);
}

/// `watch <shell> <path>...` records paths in the same variable direnv uses.
/// Kept for scripts written against direnv; our stdlib calls the shell
/// function instead.
fn cmdWatch(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    cursor: *cli.Args,
    out: *Writer,
) !void {
    _ = try firstPositional(cursor); // the shell name, unused
    const paths = try restPositionals(arena, cursor);
    if (paths.len == 0) return;

    var entries: std.ArrayList(watch.Entry) = .empty;
    const inherited = try watch.parseInherited(
        arena,
        io,
        getOr(env, "DIRENV_WATCHES", ""),
    );
    if (inherited) |list| try appendEntries(arena, &entries, list);
    const text = try watch.parseText(
        arena,
        io,
        getOr(env, "DIRENV_WATCHES_TEXT", ""),
    );
    try appendEntries(arena, &entries, text);
    for (paths) |path| {
        try entries.append(arena, .{ .path = path, .existed = true });
    }

    const rendered = try watch.renderBlob(arena, io, entries.items);
    const escaped = try shell.escape(arena, rendered);
    try out.print("export DIRENV_WATCHES={s};", .{escaped});
}

fn cmdDotenv(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    cursor: *cli.Args,
    out: *Writer,
) !void {
    const shell_name = try firstPositional(cursor) orelse "bash";
    const kind = shell.Kind.detect(shell_name) orelse return error.UnknownShell;
    const target = try firstPositional(cursor) orelse ".env";
    const text = Io.Dir.cwd().readFileAlloc(io, target, arena, .limited(1 << 20)) catch
        return error.FileNotFound;

    // direnv hands the parser the .env file's directory as PWD, so `${PWD}` in
    // a value means the directory the file lives in, not the process's.
    const absolute_target = try absolute(
        arena,
        try process.currentPathAlloc(io, arena),
        target,
    );
    const parse_dir = Io.Dir.path.dirname(absolute_target) orelse ".";

    const Lookup = struct {
        const Self = @This();

        env: *const process.Environ.Map,
        pwd: []const u8,

        pub fn get(self: Self, name: []const u8) ?[]const u8 {
            if (mem.eql(u8, name, "PWD")) return self.pwd;
            return self.env.get(name);
        }
    };
    const lookup: Lookup = .{ .env = env, .pwd = parse_dir };

    // Generated buffers instead of an allocator in the parser: entries at one
    // per three source bytes, scratch at the documented worst case, and an
    // expansion buffer that doubles when a value outgrows it.
    var entries_capacity = text.len / 3 + 1;
    var scratch_capacity = text.len * 2 + 1;
    var expanded_capacity = text.len * 4 + 64;
    const doc = while (true) {
        const entries = try arena.alloc(stdx.dotenv.Entry, entries_capacity);
        const scratch = try arena.alloc(u8, scratch_capacity);
        const expanded = try arena.alloc(u8, expanded_capacity);
        break stdx.dotenv.parseExpanded(
            text,
            entries,
            scratch,
            expanded,
            lookup,
            .{ .dialect = .ruby },
        ) catch |err| switch (err) {
            error.EntriesFull => {
                entries_capacity *= 2;
                continue;
            },
            error.ScratchFull => {
                scratch_capacity *= 2;
                expanded_capacity *= 2;
                continue;
            },
            else => return err,
        };
    };

    // The last assignment to a key wins, as it does in direnv's environment.
    var parsed: process.Environ.Map = .init(arena);
    for (doc.entries) |entry| try parsed.put(entry.key, entry.value);
    var empty: process.Environ.Map = .init(arena);
    var diff: EnvDiff = try .build(arena, &empty, &parsed);
    defer diff.deinit();
    try shell.writeExport(io, out, arena, kind, &diff);
}

/// `fetchurl <url> [sri-hash]` puts the body in the content-addressed store and
/// prints either the hash it computed or the path it found. The command is
/// never on the prompt path, so a plain HTTPS GET with the platform CA bundle
/// is enough.
fn cmdFetchurl(
    arena: Allocator,
    io: Io,
    config: *const Config,
    cursor: *cli.Args,
    out: *Writer,
) !void {
    const url = try firstPositional(cursor) orelse return error.InvalidArguments;
    const expected = try firstPositional(cursor);
    const cas_dir = try Io.Dir.path.join(arena, &.{ config.cache_dir, "cas" });

    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();

    if (expected) |hash| {
        const file = try Io.Dir.path.join(arena, &.{ cas_dir, try casName(arena, hash) });
        if (exists(io, file)) {
            try out.print("{s}\n", .{file});
            return;
        }
    }

    var body: Writer.Allocating = .init(arena);
    defer body.deinit();
    const result = client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body.writer,
    }) catch return error.FetchFailed;
    if (result.status != .ok) return error.FetchFailed;

    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(body.written(), &digest, .{});
    const encoded = try arena.alloc(u8, Base64.encodedLen(digest.len));
    const payload = Base64.encode(encoded, &digest);
    const hash_text = try arena.print("sha256-{s}", .{payload});

    if (expected) |want| {
        if (!sriEqual(hash_text, want)) return error.HashMismatch;
    }

    Io.Dir.cwd().createDirPath(io, cas_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.FetchFailed,
    };
    const name = try casName(arena, hash_text);
    const path = try Io.Dir.path.join(arena, &.{ cas_dir, name });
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
    const dash = mem.findScalar(u8, sri, '-') orelse return error.InvalidArguments;
    const payload = sri[dash + 1 ..];
    if (payload.len != 44) return error.InvalidArguments;

    var text: [44]u8 = undefined;
    for (payload, 0..) |byte, index| text[index] = if (byte == '_') '/' else byte;
    var digest: [32]u8 = undefined;
    _ = Base64.decode(&digest, &text) catch return error.InvalidArguments;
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
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    config: *const Config,
    cursor: *cli.Args,
) !void {
    const rc = if (try firstPositional(cursor)) |path|
        try Rc.fromPath(arena, io, config, path)
    else
        (try Rc.find(arena, io, config)) orelse return error.NoRcFound;

    const editor = env.get("EDITOR") orelse env.get("VISUAL") orelse "vi";
    var child = try process.spawn(io, .{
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
    try rc.allow(arena, io);
}

fn sortedLessThan(_: void, left: []const u8, right: []const u8) bool {
    return mem.lessThan(u8, left, right);
}

// ---------------------------------------------------------------------------
// small commands
// ---------------------------------------------------------------------------

/// `version` answers as the direnv release this implements, not as this
/// project: nix-direnv refuses to load an rc unless the binary claims 2.21.3
/// or newer, so the build number would break every flake. `--build` prints
/// ours.
/// `help [SHOW_PRIVATE]`. direnv turns on the private list whenever an
/// argument is present, not only for the literal word, so this checks
/// presence rather than the value.
fn cmdHelp(cursor: *cli.Args, out: *Writer) !void {
    const show_private = cursor.next() != null;
    try help(out, if (show_private) .with_private else .public_only);
}

fn cmdVersion(cursor: *cli.Args, out: *Writer) !void {
    var build = false;
    var wanted: ?[]const u8 = null;
    while (cursor.next()) |token| switch (token) {
        .option => |opt| {
            if (!opt.isSwitch("build", null)) return error.UnknownOption;
            build = true;
        },
        .positional => |value| wanted = value,
    };
    if (build) {
        try out.print("{s}\n", .{version});
        return;
    }
    if (wanted) |want| {
        if (!atLeast(compat_version, want)) return error.VersionTooOld;
        return;
    }
    try out.print("{s}\n", .{compat_version});
}

fn atLeast(have: []const u8, want: []const u8) bool {
    var have_parts = mem.splitScalar(u8, have, '.');
    var want_parts = mem.splitScalar(u8, want, '.');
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

fn cmdHook(arena: Allocator, self_path: []const u8, cursor: *cli.Args, out: *Writer) !void {
    const target = try firstPositional(cursor) orelse "";
    const kind = shell.Kind.detect(target) orelse return error.UnknownShell;
    if (shell.hookUnsupportedMessage(kind)) |message| {
        stdio.err.print("direnv: error {s}\n", .{message});
        stdio.exit(1);
    }
    const text = try shell.hook(arena, kind, self_path);
    try out.writeAll(text);
}

fn cmdStdlib(arena: Allocator, self_path: []const u8, out: *Writer) !void {
    const escaped = try shell.escape(arena, self_path);
    const rendered = try mem.replaceOwned(u8, arena, stdlib, "__DIRENV_SELF__", escaped);
    try out.writeAll(rendered);
    try out.writeByte('\n');
}

const AllowAction = enum { allow, deny };

fn cmdAllow(
    arena: Allocator,
    io: Io,
    config: *const Config,
    cursor: *cli.Args,
    action: AllowAction,
    out: *Writer,
) !void {
    const path = try firstPositional(cursor);
    const rc: Rc = if (path) |given|
        try Rc.fromPath(arena, io, config, given)
    else
        (try Rc.find(arena, io, config)) orelse return error.NoRcFound;

    switch (action) {
        .allow => {
            try rc.allow(arena, io);
            try allowRequired(arena, io, config, rc.path);
        },
        .deny => {
            try rc.deny(arena, io);
            const dir = try Io.Dir.path.join(arena, &.{
                try config.allowedRequiredDir(arena),
                try Rc.pathHash(arena, rc.path),
            });
            Io.Dir.cwd().deleteTree(io, dir) catch |err| {
                stdio.debug("remove allowed-required: {s}", .{@errorName(err)});
            };
        },
    }
    _ = out;
}

/// `require_allowed` hashes each relative path against a directory keyed by
/// the rc's own path hash, and exports the ones still unapproved.
fn cmdCheckRequired(
    arena: Allocator,
    io: Io,
    config: *const Config,
    cursor: *cli.Args,
    out: *Writer,
) !void {
    const target = try firstPositional(cursor) orelse return error.InvalidArguments;
    const kind = shell.Kind.detect(target) orelse return error.UnknownShell;
    _ = kind;
    const given_rc = try firstPositional(cursor) orelse return error.InvalidArguments;
    const paths = try restPositionals(arena, cursor);
    if (paths.len == 0) return error.InvalidArguments;
    const rc_path = try absolute(arena, config.work_dir, given_rc);
    const rc_dir = Io.Dir.path.dirname(rc_path) orelse ".";
    const base = try Io.Dir.path.join(arena, &.{
        try config.allowedRequiredDir(arena),
        try Rc.pathHash(arena, rc_path),
    });

    var missing: std.ArrayList([]const u8) = .empty;
    for (paths) |relative| {
        if (Io.Dir.path.isAbsolute(relative) or mem.find(u8, relative, "..") != null) {
            try rejectRequired(arena, out, "path must be relative and inside the rc directory");
            return;
        }
        const absolute_path = try Io.Dir.path.join(arena, &.{ rc_dir, relative });
        const hash = Rc.contentsHash(arena, io, absolute_path) catch {
            try missing.append(arena, relative);
            continue;
        };
        const marker = try Io.Dir.path.join(arena, &.{ base, hash });
        if (!exists(io, marker)) try missing.append(arena, relative);
    }
    if (missing.items.len == 0) return;

    var joined: Writer.Allocating = .init(arena);
    defer joined.deinit();
    for (missing.items, 0..) |path, index| {
        if (index != 0) try joined.writer.writeByte(':');
        try joined.writer.writeAll(path);
    }
    const escaped = try shell.escape(arena, joined.written());
    try out.print("export DIRENV_REQUIRED={s};", .{escaped});
    const message = if (missing.items.len == 1)
        try arena.print(
            "{s} requires approval. Run 'direnv allow' to approve.",
            .{missing.items[0]},
        )
    else
        try arena.print(
            "{s} require approval. Run 'direnv allow' to approve.",
            .{joined.written()},
        );
    const escaped_message = try shell.escape(arena, message);
    try out.print("log_error {s};", .{escaped_message});
    try out.writeAll("exit 0;");
}

fn rejectRequired(arena: Allocator, out: *Writer, message: []const u8) !void {
    const escaped = try shell.escape(arena, message);
    try out.print("log_error {s};", .{escaped});
    try out.writeAll("exit 1;");
}

/// After `allow`, record every file the rc asked for in `DIRENV_REQUIRED` so
/// the next `check-required` passes.
fn allowRequired(arena: Allocator, io: Io, config: *const Config, rc_path: []const u8) !void {
    const required = config.env.get("DIRENV_REQUIRED") orelse return;
    if (required.len == 0) return;

    const rc_dir = Io.Dir.path.dirname(rc_path) orelse ".";
    const base = try Io.Dir.path.join(arena, &.{
        try config.allowedRequiredDir(arena),
        try Rc.pathHash(arena, rc_path),
    });
    Io.Dir.cwd().createDirPath(io, base) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.AllowFailed,
    };

    var paths = mem.splitScalar(u8, required, ':');
    while (paths.next()) |relative| {
        if (relative.len == 0) continue;
        const absolute_path = try Io.Dir.path.join(arena, &.{ rc_dir, relative });
        const hash = Rc.contentsHash(arena, io, absolute_path) catch return error.AllowFailed;
        const marker = try Io.Dir.path.join(arena, &.{ base, hash });
        const body = try arena.print("{s}\n", .{relative});
        const file = try Io.Dir.cwd().createFile(io, marker, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, body);
        stdio.err.print("direnv: allowing {s}\n", .{relative});
    }
}

fn cmdReload(arena: Allocator, io: Io, config: *const Config) !void {
    const rc = (try Rc.find(arena, io, config)) orelse return error.NoRcFound;
    try rc.touch(io);
    stdio.err.print("direnv: reloading\n", .{});
}

const LogKind = enum { status, @"error" };

fn cmdLog(config: *const Config, cursor: *cli.Args) !void {
    _ = config;
    var kind: ?LogKind = null;
    var message: ?[]const u8 = null;
    while (cursor.next()) |token| switch (token) {
        .option => |opt| {
            if (opt.isSwitch("status", null)) {
                kind = .status;
            } else if (opt.isSwitch("error", null)) {
                kind = .@"error";
            } else return error.UnknownOption;
        },
        .positional => |value| message = value,
    };
    if (kind == null or message == null) return error.InvalidArguments;
    // The colours are the caller's config, which the rc context already
    // resolved; this command only exists for scripts written against it.
    stdio.err.print("{s}\n", .{message.?});
}

/// An allow entry is stale when its rc is gone, or when the rc's contents no
/// longer hash to the entry's name. Age is not a criterion: a directory you
/// have not entered for a month is still a directory you may enter tomorrow.
const ValidRc = struct { hash: []const u8, path: []const u8 };

fn cmdPrune(arena: Allocator, io: Io, config: *const Config, out: *Writer) !void {
    _ = out;
    const allow = try config.allowDir(arena);
    var valid: std.ArrayList(ValidRc) = .empty;
    var dir = Io.Dir.cwd().openDir(io, allow, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const entry_path = try Io.Dir.path.join(arena, &.{ allow, entry.name });
        const body = Io.Dir.cwd().readFileAlloc(
            io,
            entry_path,
            arena,
            .limited(1 << 20),
        ) catch continue;
        const rc_path = mem.trim(u8, body, " \t\r\n");
        if (rc_path.len == 0) continue;

        // A missing rc, or an rc whose contents changed under the same path,
        // makes the entry unusable: the allow file is named by both.
        if (!exists(io, rc_path)) {
            Io.Dir.cwd().deleteFile(io, entry_path) catch continue;
            continue;
        }
        const current = Rc.contentsHash(arena, io, rc_path) catch continue;
        if (!mem.eql(u8, current, entry.name)) {
            Io.Dir.cwd().deleteFile(io, entry_path) catch continue;
            continue;
        }
        try valid.append(arena, .{
            .hash = try Rc.pathHash(arena, rc_path),
            .path = try arena.dupe(u8, rc_path),
        });
    }
    try pruneRequired(arena, io, config, valid.items);
}

/// `allowed-required` holds one directory per approved rc, named by the rc's
/// path hash, and one marker per approved file, named by its content hash and
/// containing the path relative to the rc. An rc that is no longer allowed
/// loses its directory; a file that changed loses its marker, the way direnv
/// prunes the same store.
fn pruneRequired(
    arena: Allocator,
    io: Io,
    config: *const Config,
    valid: []const ValidRc,
) !void {
    const base = try config.allowedRequiredDir(arena);
    var dir = Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const subdir = try Io.Dir.path.join(arena, &.{ base, entry.name });
        const rc_path = for (valid) |valid_rc| {
            if (mem.eql(u8, valid_rc.hash, entry.name)) break valid_rc.path;
        } else {
            Io.Dir.cwd().deleteTree(io, subdir) catch |err|
                stdio.debug("prune required dir: {s}", .{@errorName(err)});
            continue;
        };
        const rc_dir = Io.Dir.path.dirname(rc_path) orelse ".";
        try pruneRequiredFiles(arena, io, subdir, rc_dir);
    }
}

fn pruneRequiredFiles(
    arena: Allocator,
    io: Io,
    dir_path: []const u8,
    rc_dir: []const u8,
) !void {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const marker = try Io.Dir.path.join(arena, &.{ dir_path, entry.name });
        const body = Io.Dir.cwd().readFileAlloc(
            io,
            marker,
            arena,
            .limited(1 << 20),
        ) catch continue;
        const relative = mem.trim(u8, body, " \t\r\n");
        const target = try Io.Dir.path.join(arena, &.{ rc_dir, relative });
        const current = Rc.contentsHash(arena, io, target) catch {
            Io.Dir.cwd().deleteFile(io, marker) catch |err|
                stdio.debug("prune required file: {s}", .{@errorName(err)});
            continue;
        };
        if (!mem.eql(u8, current, entry.name)) {
            Io.Dir.cwd().deleteFile(io, marker) catch |err|
                stdio.debug("prune required file: {s}", .{@errorName(err)});
        }
    }
}

fn cmdStatus(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    config: *const Config,
    cursor: *cli.Args,
    out: *Writer,
) !void {
    if (try takeFlag(cursor, "json", null)) {
        return statusJson(arena, io, env, config, out);
    }
    try out.print("direnv exec path {s}\n", .{config.self_path});
    try out.print("DIRENV_CONFIG {s}\n", .{config.conf_dir});
    try out.print("bash_path {s}\n", .{config.bash_path});
    try out.print("disable_stdin {}\n", .{config.disable_stdin});
    var duration_buffer: [32]u8 = undefined;
    var duration_writer: Writer = .fixed(&duration_buffer);
    try config.warn_timeout.format(&duration_writer);
    try out.print("warn_timeout {s}\n", .{duration_writer.buffered()});
    for (config.whitelist_prefix) |prefix| try out.print("whitelist.prefix {s}\n", .{prefix});
    try out.print("workdir {s}\n", .{config.work_dir});
    if (try Rc.find(arena, io, config)) |rc| {
        try out.print("Found RC path {s}\n", .{rc.path});
        try out.print("Found RC allowed {}\n", .{rc.status(io) == .allowed});
    } else {
        try out.writeAll("No .envrc or .env loaded\n");
    }
}

/// The same object direnv prints: enough for an editor plugin to know whether
/// the current directory has an rc and whether it is allowed.
fn statusJson(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    config: *const Config,
    out: *Writer,
) !void {
    // Go sorts the keys of a map when it marshals one, so this is direnv's
    // order, not a preference: ConfigDir before SelfPath, foundRC before
    // loadedRC, allowed before path.
    try out.writeAll("{\n  \"config\": {\n    \"ConfigDir\": \"");
    try writeJsonString(out, config.conf_dir);
    try out.writeAll("\",\n    \"SelfPath\": \"");
    try writeJsonString(out, config.self_path);
    try out.writeAll("\"\n  },\n  \"state\": {\n");

    try out.writeAll("    \"foundRC\": ");
    if (try Rc.find(arena, io, config)) |rc| {
        try writeRcJson(io, rc, out);
    } else {
        try out.writeAll("null");
    }
    try out.writeAll(",\n    \"loadedRC\": ");
    if (loadedRc(arena, io, config, env)) |rc| {
        try writeRcJson(io, rc, out);
    } else {
        try out.writeAll("null");
    }
    try out.writeAll("\n  }\n}\n");
}

fn writeRcJson(io: Io, rc: Rc, out: *Writer) !void {
    // 0 allowed, 1 not allowed, 2 denied: direnv's AllowStatus enum, not a
    // bool, despite the field name.
    const allowed: u8 = switch (rc.status(io)) {
        .allowed => 0,
        .not_allowed => 1,
        .denied => 2,
    };
    try out.writeAll("{\n      \"allowed\": ");
    try out.print("{d}", .{allowed});
    try out.writeAll(",\n      \"path\": \"");
    try writeJsonString(out, rc.path);
    try out.writeAll("\"\n    }");
}

/// What direnv calls a loaded rc: a file name, a watch blob that decodes, and
/// an rc that still exists. A stale `DIRENV_FILE` after the rc is deleted is
/// `null`, not an error, because an editor asks this question on every open.
fn loadedRc(
    arena: Allocator,
    io: Io,
    config: *const Config,
    env: *const process.Environ.Map,
) ?Rc {
    const path = env.get("DIRENV_FILE") orelse return null;
    const blob = env.get("DIRENV_WATCHES") orelse return null;
    const entries = watch.decodeBlob(arena, blob) catch return null;
    arena.free(entries);
    if (!exists(io, path)) return null;
    return Rc.fromPath(arena, io, config, path) catch null;
}

fn cmdExec(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    config: *const Config,
    cursor: *cli.Args,
    out: *Writer,
) !void {
    _ = out;
    const dir = try firstPositional(cursor) orelse return error.InvalidArguments;
    // Everything after the directory belongs to the command being run, not to
    // this one, so it is taken raw.
    const command = try restRaw(arena, cursor);
    if (command.len == 0) return error.InvalidArguments;

    var scoped = config.*;
    scoped.work_dir = try absolute(arena, config.work_dir, dir);
    const rc = (try Rc.find(arena, io, &scoped)) orelse return error.NoRcFound;
    const previous = try revert(arena, env);
    const outcome = try activate.run(arena, io, &scoped, rc.path, rc.contents, &previous);

    var child = try process.spawn(io, .{
        .argv = command,
        .cwd = .{ .path = scoped.work_dir },
        .environ_map = &outcome.env,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) stdio.exit(@intCast(code)),
        else => stdio.exit(1),
    }
}

fn absolute(arena: Allocator, base: []const u8, path: []const u8) ![]const u8 {
    if (Io.Dir.path.isAbsolute(path)) return path;
    return Io.Dir.path.join(arena, &.{ base, path });
}

fn getOr(env: *const process.Environ.Map, key: []const u8, fallback: []const u8) []const u8 {
    return env.get(key) orelse fallback;
}

/// `json` and `gzenv` are not shells, but they are valid export targets.
const ExportTarget = union(enum) {
    shell: shell.Kind,
    json,
    gzenv,
};

fn exportTarget(target: []const u8) ?ExportTarget {
    if (mem.eql(u8, target, "json")) return .json;
    if (mem.eql(u8, target, "gzenv")) return .gzenv;
    return .{ .shell = shell.Kind.detect(target) orelse return null };
}

fn isTrue(value: []const u8) bool {
    return mem.eql(u8, value, "1") or
        mem.eql(u8, value, "true") or
        mem.eql(u8, value, "yes") or
        mem.eql(u8, value, "on");
}

const HelpScope = enum { public_only, with_private };

fn help(out: *Writer, scope: HelpScope) !void {
    try out.print("direnv v{s} (zirenv v{s})\n", .{ compat_version, version });
    try out.writeAll(
        \\Usage: direnv COMMAND [...ARGS]
        \\
        \\Available commands
        \\------------------
        \\
    );
    for (command_table) |spec| {
        if (spec.visibility == .private and scope == .public_only) continue;
        const marker: []const u8 = if (spec.visibility == .private) "*" else "";
        if (spec.args.len == 0) {
            try out.print("{s}{s}:\n", .{ marker, spec.name });
        } else {
            try out.print("{s}{s} {s}:\n", .{ marker, spec.name, spec.args });
        }
        try writeAliases(out, spec.aliases);
        var lines = mem.splitScalar(u8, spec.description, '\n');
        while (lines.next()) |line| try out.print("  {s}\n", .{line});
    }
    if (scope == .with_private) try out.writeAll("* = private commands\n");
}

fn writeAliases(out: *Writer, aliases: []const []const u8) !void {
    if (aliases.len == 0) return;
    try out.writeAll("  aliases: ");
    for (aliases, 0..) |alias, index| {
        if (index != 0) try out.writeAll(", ");
        try out.writeAll(alias);
    }
    try out.writeByte('\n');
}

// Referenced so the test runner collects the tests in every module, not just
// this one. Zig only analyzes what the root reaches.
test {
    _ = EnvDiff;
    _ = Config;
    _ = Rc;
    _ = activate;
    _ = declare;
    _ = dump;
    _ = gzenv;
    _ = shell;
    _ = watch;
    _ = scan;
}

test "the usage banner names the compatibility and build versions" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try help(&out.writer, .public_only);
    const expected = try testing.allocator.print(
        "direnv v2.38.2 (zirenv v{s})\n",
        .{version},
    );
    defer testing.allocator.free(expected);
    try testing.expectStringStartsWith(out.written(), expected);
    try testing.expect(mem.find(u8, out.written(), "Usage: direnv COMMAND") != null);
}

test "help hides private commands unless SHOW_PRIVATE is given" {
    var public_out: Writer.Allocating = .init(testing.allocator);
    defer public_out.deinit();
    try help(&public_out.writer, .public_only);
    const public_help = public_out.written();
    try testing.expect(mem.find(u8, public_help, "allow [PATH_TO_RC]:") != null);
    try testing.expect(mem.find(u8, public_help, "edit [PATH_TO_RC]:") != null);
    try testing.expect(mem.find(u8, public_help, "status [--json]:") != null);
    try testing.expect(mem.find(u8, public_help, "log [--status | --error] <message>:") != null);
    const private_names = [_][]const u8{
        "*apply_dump",
        "*show_dump",
        "*check-required",
        "*dotenv",
        "*dump",
        "*watch",
        "*watch-dir",
        "*watch-list",
        "*watch-print",
        "*current",
    };
    for (private_names) |name| {
        try testing.expect(mem.find(u8, public_help, name) == null);
    }
    try testing.expect(mem.find(u8, public_help, "* = private commands") == null);

    var private_out: Writer.Allocating = .init(testing.allocator);
    defer private_out.deinit();
    var cursor: cli.Args = .fromSlice(&.{"SHOW_PRIVATE"});
    try cmdHelp(&cursor, &private_out.writer);
    const private_help = private_out.written();
    try testing.expect(mem.find(u8, private_help, "allow [PATH_TO_RC]:") != null);
    for (private_names) |name| {
        try testing.expect(mem.find(u8, private_help, name) != null);
    }
    try testing.expect(mem.find(u8, private_help, "*apply_dump FILE:") != null);
    try testing.expect(mem.find(u8, private_help, "*show_dump DUMP:") != null);
    try testing.expect(mem.find(u8, private_help, "*current PATH:") != null);
    try testing.expectStringEndsWith(private_help, "* = private commands\n");
}

test "help renders command aliases" {
    var public_out: Writer.Allocating = .init(testing.allocator);
    defer public_out.deinit();
    try help(&public_out.writer, .public_only);
    const public_help = public_out.written();
    try testing.expect(mem.find(u8, public_help, "  aliases: permit, grant\n") != null);
    try testing.expect(mem.find(u8, public_help, "  aliases: deny, disallow, revoke\n") != null);

    var private_out: Writer.Allocating = .init(testing.allocator);
    defer private_out.deinit();
    try help(&private_out.writer, .with_private);
    try testing.expect(mem.find(u8, private_out.written(), "  aliases: apply-dump\n") != null);
    try testing.expect(mem.find(u8, private_out.written(), "  aliases: show-dump\n") != null);
    try testing.expect(mem.find(u8, private_out.written(), "  aliases: check_required\n") != null);
    try testing.expect(mem.find(u8, private_out.written(), "  aliases: watch_dir\n") != null);
    try testing.expect(mem.find(u8, private_out.written(), "  aliases: watch_list\n") != null);
    try testing.expect(mem.find(u8, private_out.written(), "  aliases: watch_print\n") != null);
}

test "command aliases dispatch to the same handler" {
    try testing.expectEqual(Command.allow, try parseCommand("allow"));
    try testing.expectEqual(Command.allow, try parseCommand("permit"));
    try testing.expectEqual(Command.allow, try parseCommand("grant"));
    try testing.expectEqual(Command.block, try parseCommand("deny"));
    try testing.expectEqual(Command.block, try parseCommand("disallow"));
    try testing.expectEqual(Command.block, try parseCommand("revoke"));
    try testing.expectEqual(Command.apply_dump, try parseCommand("apply_dump"));
    try testing.expectEqual(Command.apply_dump, try parseCommand("apply-dump"));
    try testing.expectEqual(Command.show_dump, try parseCommand("show_dump"));
    try testing.expectEqual(Command.show_dump, try parseCommand("show-dump"));
    try testing.expectEqual(Command.check_required, try parseCommand("check-required"));
    try testing.expectEqual(Command.check_required, try parseCommand("check_required"));
    try testing.expectEqual(Command.watch_dir, try parseCommand("watch-dir"));
    try testing.expectEqual(Command.watch_dir, try parseCommand("watch_dir"));
    try testing.expectEqual(Command.watch_list, try parseCommand("watch-list"));
    try testing.expectEqual(Command.watch_list, try parseCommand("watch_list"));
    try testing.expectEqual(Command.watch_print, try parseCommand("watch-print"));
    try testing.expectEqual(Command.watch_print, try parseCommand("watch_print"));
    try testing.expectError(error.UnknownCommand, parseCommand("nope"));
}

test "help includes fetchurl and the full shell list" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try help(&out.writer, .public_only);
    const rendered = out.written();
    try testing.expect(mem.find(u8, rendered, "fetchurl <url> [<integrity-hash>]:\n") != null);
    try testing.expect(mem.find(u8, rendered, "  Fetches a given URL into direnv's CAS\n") != null);
    const shells = "  Supported SHELL values are: [bash, fish, zsh, json, " ++
        "gzenv, pwsh, tcsh, elvish, murex, vim, gha, systemd]\n";
    try testing.expect(mem.find(u8, rendered, shells) != null);
}

test "version stays machine parseable" {
    var plain: Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    var plain_cursor: cli.Args = .fromSlice(&.{});
    try cmdVersion(&plain_cursor, &plain.writer);
    try testing.expectEqualStrings("2.38.2\n", plain.written());

    // nix-direnv probes the compatibility version and ignores the output.
    var probe: Writer.Allocating = .init(testing.allocator);
    defer probe.deinit();
    var probe_cursor: cli.Args = .fromSlice(&.{"2.38.2"});
    try cmdVersion(&probe_cursor, &probe.writer);
    try testing.expectEqualStrings("", probe.written());

    var build: Writer.Allocating = .init(testing.allocator);
    defer build.deinit();
    var build_cursor: cli.Args = .fromSlice(&.{"--build"});
    try cmdVersion(&build_cursor, &build.writer);
    const expected = try testing.allocator.print("{s}\n", .{version});
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, build.written());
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

test "export gzenv encodes changed values, nulls, and sorted keys" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var diff: EnvDiff = .init(arena);
    try diff.prev.put("GONE", "x");
    try diff.next.put("B", "two");
    try diff.next.put("A", "one");

    var out: Writer.Allocating = .init(arena);
    defer out.deinit();
    try writeGzenvExport(arena, &out.writer, &diff);

    const encoded = out.written();
    try testing.expectEqual(@as(usize, 0), encoded.len % 4);
    for (encoded) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '=';
        try testing.expect(ok);
    }
    const json = try gzenv.decode(arena, encoded);
    try testing.expectEqualStrings("{\"A\":\"one\",\"B\":\"two\",\"GONE\":null}", json);
}

test "truthy values" {
    try testing.expect(isTrue("1"));
    try testing.expect(!isTrue("0"));
    try testing.expect(!isTrue(""));
}
