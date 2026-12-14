//! The `.envrc` file: finding it, hashing it, and deciding whether it is
//! allowed to run.
//!
//! The allow store is direnv's, byte for byte: a file named by the SHA-256 of
//! the absolute path and the file contents, under the data directory. A repo
//! the Go tool allowed stays allowed when this binary replaces it.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const assert = std.debug.assert;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const Config = @import("Config.zig");

const Rc = @This();

pub const AllowStatus = enum { allowed, not_allowed, denied };

path: []const u8,
/// The bytes of the rc, read once for the allow hash and reused by the
/// activation to decide which libraries it needs.
contents: []const u8,
allow_path: []const u8,
deny_path: []const u8,
config: *const Config,

/// Walks up from the working directory looking for `.envrc`, and `.env` when
/// the config asks for dotenv loading.
pub fn find(arena: Allocator, io: Io, config: *const Config) !?Rc {
    const found = try findPath(arena, io, config) orelse return null;
    const rc = try fromPath(arena, io, config, found);
    return rc;
}

/// The path alone, without hashing the file. The export path asks this
/// question before it knows whether it needs to read the rc at all.
pub fn findPath(arena: Allocator, io: Io, config: *const Config) !?[]const u8 {
    const names: []const []const u8 = if (config.load_dotenv)
        &.{ ".envrc", ".env" }
    else
        &.{".envrc"};
    return findUp(arena, io, config.work_dir, names);
}

pub fn fromPath(arena: Allocator, io: Io, config: *const Config, path: []const u8) !Rc {
    const absolute = try absolutePath(arena, path);
    const contents = try Io.Dir.cwd().readFileAlloc(io, absolute, arena, .limited(1 << 20));

    var hasher: Sha256 = .init(.{});
    hasher.update(absolute);
    hasher.update("\n");
    hasher.update(contents);
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    const contents_hash = std.fmt.bytesToHex(digest, .lower);

    return .{
        .path = absolute,
        .contents = contents,
        .allow_path = try Io.Dir.path.join(arena, &.{ try config.allowDir(arena), &contents_hash }),
        .deny_path = try Io.Dir.path.join(arena, &.{
            try config.denyDir(arena),
            &pathDigest(absolute),
        }),
        .config = config,
    };
}

/// SHA-256 of a path and a newline, as a hex string. The allow and deny stores
/// are named by this, and so is the `allowed-required` directory.
pub fn pathHash(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const digest = pathDigest(path);
    return arena.dupe(u8, &digest);
}

/// SHA-256 of the path, a newline, and the file contents. This is the name of
/// an allow entry, so editing a file revokes its approval.
pub fn contentsHash(arena: Allocator, io: Io, path: []const u8) ![]const u8 {
    const absolute = try absolutePath(arena, path);
    const contents = try Io.Dir.cwd().readFileAlloc(io, absolute, arena, .limited(1 << 20));
    var hasher: Sha256 = .init(.{});
    hasher.update(absolute);
    hasher.update("\n");
    hasher.update(contents);
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

/// The allow file is named by path and contents, so an edited `.envrc` needs a
/// fresh approval. The deny file is named by path alone: a repo is denied, not
/// a version of it.
fn pathDigest(path: []const u8) [Sha256.digest_length * 2]u8 {
    var hasher: Sha256 = .init(.{});
    hasher.update(path);
    hasher.update("\n");
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn status(self: *const Rc, io: Io) AllowStatus {
    if (exists(io, self.deny_path)) return .denied;
    if (exists(io, self.allow_path)) return .allowed;

    for (self.config.whitelist_exact) |exact| {
        if (mem.eql(u8, exact, self.path)) return .allowed;
    }
    if (self.config.whitelist_prefixes.getLongestPrefix(self.path) != null) return .allowed;
    return .not_allowed;
}

pub fn allow(self: *const Rc, arena: Allocator, io: Io) !void {
    if (Io.Dir.path.dirname(self.allow_path)) |dir| {
        Io.Dir.cwd().createDirPath(io, dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
    const body = try arena.print("{s}\n", .{self.path});
    try writeFile(io, self.allow_path, body);
    Io.Dir.cwd().deleteFile(io, self.deny_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

pub fn deny(self: *const Rc, arena: Allocator, io: Io) !void {
    if (Io.Dir.path.dirname(self.deny_path)) |dir| {
        Io.Dir.cwd().createDirPath(io, dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
    const body = try arena.print("{s}\n", .{self.path});
    try writeFile(io, self.deny_path, body);
    Io.Dir.cwd().deleteFile(io, self.allow_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Flips the rc's mtime so the next prompt reloads it.
pub fn touch(self: *const Rc, io: Io) !void {
    try Io.Dir.cwd().setTimestampsNow(io, self.path, .{});
}

fn findUp(
    arena: Allocator,
    io: Io,
    start: []const u8,
    names: []const []const u8,
) Allocator.Error!?[]const u8 {
    var dir = start;
    while (true) {
        for (names) |name| {
            const candidate = try Io.Dir.path.join(arena, &.{ dir, name });
            if (isFile(io, candidate)) return candidate;
        }
        const parent = Io.Dir.path.dirname(dir) orelse return null;
        if (mem.eql(u8, parent, dir)) return null;
        dir = parent;
    }
}

fn absolutePath(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    if (Io.Dir.path.isAbsolute(path)) return arena.dupe(u8, path);
    return Io.Dir.path.join(arena, &.{ Io.Dir.path.dirname(path) orelse ".", path });
}

fn isFile(io: Io, path: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn writeFile(io: Io, path: []const u8, body: []const u8) !void {
    const file = try Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, body);
}
