const std = @import("std");
const assert = std.debug.assert;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Release builds drop DWARF; `-Dstrip=false` keeps it for a profile.
    const strip = b.option(bool, "strip", "Omit debug info") orelse (optimize != .debug);

    const version = getVersion(b);

    const toml = b.dependency("toml", .{ .target = target, .optimize = optimize });
    const cli = b.dependency("cli", .{ .target = target, .optimize = optimize });
    const stdx = b.dependency("stdx", .{ .target = target, .optimize = optimize });
    const compress = b.dependency("compress", .{ .target = target, .optimize = optimize });

    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "toml", .module = toml.module("toml") },
        .{ .name = "cli", .module = cli.module("cli") },
        .{ .name = "stdx", .module = stdx.module("stdx") },
        .{ .name = "compress", .module = compress.module("compress") },
    };

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        // A release binary carries no DWARF: nobody debugs the shipped copy,
        // and it halves the file.
        .strip = strip,
        .imports = imports,
    });

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);
    // The direnv release whose behaviour this implements. Tools probe it to
    // decide whether `use flake` may call them at all.
    options.addOption([]const u8, "compat_version", "2.38.2");
    exe_mod.addOptions("build_options", options);

    const exe = b.addExecutable(.{
        .name = "zirenv",
        .root_module = exe_mod,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the application");
    run_step.dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });
    test_mod.addOptions("build_options", options);
    const testingx_dep = b.dependencyLazy("testingx", .{ .target = target }) catch null;
    const exe_tests = b.addTest(.{
        .root_module = test_mod,
        .test_runner = if (testingx_dep) |dep|
            .{ .path = dep.path("src/runner.zig"), .mode = .simple }
        else
            null,
    });
    const run_tests = b.addRunArtifact(exe_tests);
    run_tests.addPassthruArgs();
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
    // Tests do not instantiate every command; compiling the executable does.
    // Without this, a type error in, say, `dotenv` only shows up in the
    // `hook` recipe's build.
    test_step.dependOn(&exe.step);

    if (b.lazyImport(@This(), "testingx")) |testingx| {
        const bench_dep = b.dependencyLazy("testingx", .{ .target = target }) catch unreachable;
        const run_bench = testingx.addBench(b, .{
            .module = bench_dep.module("testingx"),
            .root_source_file = b.path("src/bench.zig"),
            .imports = &.{
                .{ .name = "compress", .module = compress.module("compress") },
            },
            .target = target,
        });
        run_bench.addPassthruArgs();
        const bench_step = b.step("bench-code", "Run the code-level benchmarks");
        bench_step.dependOn(&run_bench.step);
    }

    // ziglint's formatter is `zig fmt` plus the import block layout (Z039),
    // so it replaces the direct formatter. The paths are explicit: the lint
    // set is `.ziglint.zon`'s, and a `.zon` may be formatted but not linted.
    const fmt_check = b.addSystemCommand(&.{
        "ziglint", "fmt", "--check", "src", "build.zig", "build.zig.zon",
    });
    fmt_check.setCwd(b.path("."));
    test_step.dependOn(&fmt_check.step);

    // The devshell puts ziglint on PATH; a checkout without one fails the
    // lint step rather than skipping it, the same as a missing compiler.
    const lint = b.addSystemCommand(&.{"ziglint"});
    lint.setCwd(b.path("."));
    test_step.dependOn(&lint.step);
}

fn getVersion(b: *std.Build) []const u8 {
    if (b.option([]const u8, "version", "The version to report")) |version| {
        return version;
    }
    return manifestVersion();
}

/// `build.zig.zon` is the one place the version is written down. The Nix build
/// passes `-Dversion`, and a checkout with no matching tag must still report
/// the same number as the package manifest rather than a git describe string.
fn manifestVersion() []const u8 {
    const manifest = @embedFile("build.zig.zon");
    const key = ".version = \"";
    const at = std.mem.find(u8, manifest, key) orelse return "0.0.0";
    const start = at + key.len;
    const end = std.mem.findScalarPos(u8, manifest, start, '"') orelse return "0.0.0";
    return manifest[start..end];
}
