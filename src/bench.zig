//! The code-level bench suite. Process-level numbers (prompt, activation)
//! belong to `bench/bench.sh`, which hyperfine owns; nothing here forks.

const testingx = @import("testingx");

pub fn benchmarkMain(b: *testingx.B) !void {
    try b.addMod(@import("bench/codec.zig"));
}
