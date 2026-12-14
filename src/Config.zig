//! The directories, the shell to run, and the `direnv.toml` knobs.
//!
//! Every field has a default that works with no configuration at all. The file
//! only exists to change one of them, and a missing file is not an error.

const std = @import("std");
const assert = std.debug.assert;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;
const testing = std.testing;

const stdx = @import("stdx");
const Duration = stdx.time.Duration;
const toml = @import("toml");

const Config = @This();

const PrefixMap = stdx.prefix_map.Map(void);

env: *const process.Environ.Map,
work_dir: []const u8,
conf_dir: []const u8,
data_dir: []const u8,
cache_dir: []const u8,
self_path: []const u8,
bash_path: []const u8,
hide_env_diff: bool,
/// Zero disables the warning.
warn_timeout: Duration,
disable_stdin: bool,
strict_env: bool,
load_dotenv: bool,
log_format: []const u8,
log_filter: ?[]const u8,
log_color: bool,
whitelist_prefix: []const []const u8,
/// The same prefixes as a radix tree, for the one question the rc asks.
whitelist_prefixes: PrefixMap,
whitelist_exact: []const []const u8,

const default_log_format = "direnv: %s";

pub fn init(
    arena: Allocator,
    io: Io,
    env: *const process.Environ.Map,
    self_path: []const u8,
) (Allocator.Error || process.CurrentPathAllocError || error{DuplicateWhitelistPrefix})!Config {
    const work_dir = try process.currentPathAlloc(io, arena);
    const home = env.get("HOME") orelse "";
    const conf_dir = try configDir(arena, env, home);
    const data_dir = try dataDir(arena, env, home);
    const cache_dir = try cacheDir(arena, env, home);

    var config: Config = .{
        .env = env,
        .work_dir = work_dir,
        .conf_dir = conf_dir,
        .data_dir = data_dir,
        .cache_dir = cache_dir,
        .self_path = self_path,
        .bash_path = env.get("DIRENV_BASH") orelse "bash",
        .hide_env_diff = false,
        .warn_timeout = .fromSecondsComptime(5),
        .disable_stdin = false,
        .strict_env = false,
        .load_dotenv = false,
        .log_format = default_log_format,
        .log_filter = null,
        .log_color = !mem.eql(u8, env.get("TERM") orelse "", "dumb"),
        .whitelist_prefix = &.{},
        .whitelist_prefixes = emptyPrefixMap(arena),
        .whitelist_exact = &.{},
    };
    if (env.get("DIRENV_LOG_FORMAT")) |format| config.log_format = format;
    try config.readToml(arena, io, home);
    // The environment wins over the file, as it does in direnv.
    if (env.get("DIRENV_WARN_TIMEOUT")) |value| {
        if (Duration.parse(value)) |parsed| config.warn_timeout = parsed else |_| {}
    }
    config.whitelist_prefixes = try prefixMap(arena, config.whitelist_prefix);
    return config;
}

pub fn allowDir(self: *const Config, arena: Allocator) Allocator.Error![]const u8 {
    return Io.Dir.path.join(arena, &.{ self.data_dir, "allow" });
}

pub fn denyDir(self: *const Config, arena: Allocator) Allocator.Error![]const u8 {
    return Io.Dir.path.join(arena, &.{ self.data_dir, "deny" });
}

/// Where `require_allowed` approvals live, one directory per rc path.
pub fn allowedRequiredDir(self: *const Config, arena: Allocator) Allocator.Error![]const u8 {
    return Io.Dir.path.join(arena, &.{ self.data_dir, "allowed-required" });
}

/// The value the rc context prints through `log_status`. An empty format means
/// `log_status` returns before it builds its argument, which is the point: the
/// `log_status "loading $(...)"` in `source_env` forks two subshells to make a
/// message that a filter was going to throw away.
///
/// `^$` is the spelling everyone uses to silence direnv, so it is the one
/// filter that can be decided here without a regex engine.
pub fn effectiveLogFormat(self: *const Config) []const u8 {
    if (self.log_filter) |filter| {
        if (mem.eql(u8, filter, "^$")) return "";
    }
    return self.log_format;
}

fn readToml(self: *Config, arena: Allocator, io: Io, home: []const u8) !void {
    const primary = try Io.Dir.path.join(arena, &.{ self.conf_dir, "direnv.toml" });
    const source = blk: {
        if (readFile(arena, io, primary)) |text| break :blk text;
        const fallback = try Io.Dir.path.join(arena, &.{ self.conf_dir, "config.toml" });
        break :blk readFile(arena, io, fallback) orelse return;
    };

    var document = toml.parseFromSlice(arena, source, .{}) catch return;
    defer document.deinit();
    const root = switch (document.root) {
        .table => |table| table,
        else => return,
    };

    // `[global]` and the older top-level spelling both write the same fields.
    if (tableField(root.*, "global")) |global| {
        if (global == .table) try self.applyGlobal(arena, global.table.*, home);
    }
    try self.applyGlobal(arena, root.*, home);
    try self.applyWhitelist(arena, root.*, home);
}

fn applyGlobal(self: *Config, arena: Allocator, table: toml.Table, home: []const u8) !void {
    _ = home;
    if (stringField(table, "bash_path")) |value| self.bash_path = value;
    if (boolField(table, "disable_stdin")) |value| self.disable_stdin = value;
    if (boolField(table, "strict_env")) |value| self.strict_env = value;
    if (boolField(table, "load_dotenv")) |value| self.load_dotenv = value;
    if (boolField(table, "hide_env_diff")) |value| self.hide_env_diff = value;
    if (stringField(table, "warn_timeout")) |value| {
        if (Duration.parse(value)) |parsed| self.warn_timeout = parsed else |_| {}
    }
    if (self.env.get("DIRENV_LOG_FORMAT") == null) {
        if (stringField(table, "log_format")) |value| {
            self.log_format = if (mem.eql(u8, value, "-")) "" else value;
        }
    }
    if (stringField(table, "log_filter")) |value| self.log_filter = value;
    _ = arena;
}

fn applyWhitelist(self: *Config, arena: Allocator, root: toml.Table, home: []const u8) !void {
    const whitelist = tableField(root, "whitelist") orelse return;
    if (whitelist != .table) return;

    if (arrayField(whitelist.table.*, "prefix")) |items| {
        var prefixes: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            const text = switch (item) {
                .string => |text| text,
                else => continue,
            };
            try prefixes.append(arena, try expandTilde(arena, text, home));
        }
        self.whitelist_prefix = try prefixes.toOwnedSlice(arena);
    }

    if (arrayField(whitelist.table.*, "exact")) |items| {
        var paths: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            const text = switch (item) {
                .string => |text| text,
                else => continue,
            };
            const expanded = try expandTilde(arena, text, home);
            const with_rc = if (mem.endsWith(u8, expanded, "/.envrc") or
                mem.endsWith(u8, expanded, "/.env"))
                expanded
            else
                try Io.Dir.path.join(arena, &.{ expanded, ".envrc" });
            try paths.append(arena, with_rc);
        }
        self.whitelist_exact = try paths.toOwnedSlice(arena);
    }
}

/// The whitelist as a radix tree: `getLongestPrefix` answers the check.
fn prefixMap(arena: Allocator, prefixes: []const []const u8) !PrefixMap {
    const Entry = struct { []const u8, void };
    const entries = try arena.alloc(Entry, prefixes.len);
    for (prefixes, 0..) |prefix, index| entries[index] = .{ prefix, {} };
    return PrefixMap.init(entries, arena) catch |err| switch (err) {
        error.DuplicateKey => error.DuplicateWhitelistPrefix,
        else => error.OutOfMemory,
    };
}

/// A map with nothing in it, for a config that never sets a prefix.
fn emptyPrefixMap(arena: Allocator) PrefixMap {
    return PrefixMap.init(&.{}, arena) catch unreachable;
}

fn expandTilde(arena: Allocator, path: []const u8, home: []const u8) Allocator.Error![]const u8 {
    if (!mem.startsWith(u8, path, "~/")) return path;
    return Io.Dir.path.join(arena, &.{ home, path[2..] });
}

fn readFile(arena: Allocator, io: Io, path: []const u8) ?[]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch null;
}

fn tableField(table: toml.Table, key: []const u8) ?toml.Value {
    return table.get(key);
}

fn stringField(table: toml.Table, key: []const u8) ?[]const u8 {
    const value = table.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn boolField(table: toml.Table, key: []const u8) ?bool {
    const value = table.get(key) orelse return null;
    return switch (value) {
        .boolean => |flag| flag,
        else => null,
    };
}

fn arrayField(table: toml.Table, key: []const u8) ?[]toml.Value {
    const value = table.get(key) orelse return null;
    return switch (value) {
        .array => |array| array.items.items,
        else => null,
    };
}

fn configDir(
    arena: Allocator,
    env: *const process.Environ.Map,
    home: []const u8,
) Allocator.Error![]const u8 {
    if (env.get("DIRENV_CONFIG")) |dir| return dir;
    if (env.get("XDG_CONFIG_HOME")) |base| return Io.Dir.path.join(arena, &.{ base, "direnv" });
    return Io.Dir.path.join(arena, &.{ home, ".config", "direnv" });
}

fn dataDir(
    arena: Allocator,
    env: *const process.Environ.Map,
    home: []const u8,
) Allocator.Error![]const u8 {
    if (env.get("XDG_DATA_HOME")) |base| return Io.Dir.path.join(arena, &.{ base, "direnv" });
    return Io.Dir.path.join(arena, &.{ home, ".local", "share", "direnv" });
}

fn cacheDir(
    arena: Allocator,
    env: *const process.Environ.Map,
    home: []const u8,
) Allocator.Error![]const u8 {
    if (env.get("XDG_CACHE_HOME")) |base| return Io.Dir.path.join(arena, &.{ base, "direnv" });
    return Io.Dir.path.join(arena, &.{ home, ".cache", "direnv" });
}

test "xdg directories follow the environment" {
    var arena_allocator: ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    var env: process.Environ.Map = .init(arena);
    defer env.deinit();
    try env.put("HOME", "/home/tester");
    try env.put("XDG_CONFIG_HOME", "/home/tester/.cfg");
    const conf = try configDir(arena, &env, "/home/tester");
    const data = try dataDir(arena, &env, "/home/tester");
    const cache = try cacheDir(arena, &env, "/home/tester");
    try testing.expectEqualStrings("/home/tester/.cfg/direnv", conf);
    try testing.expectEqualStrings("/home/tester/.local/share/direnv", data);
    try testing.expectEqualStrings("/home/tester/.cache/direnv", cache);
}

test "DIRENV_CONFIG wins over xdg" {
    var arena_allocator: ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    var env: process.Environ.Map = .init(arena);
    defer env.deinit();
    try env.put("HOME", "/home/tester");
    try env.put("DIRENV_CONFIG", "/elsewhere");
    try testing.expectEqualStrings("/elsewhere", try configDir(arena, &env, "/home/tester"));
}
