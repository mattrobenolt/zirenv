# zirenv: the environment follows the directory, and the prompt pays nothing.

# Run just --list for the recipes. AGENTS.md holds the working conventions.

[private]
default:
    @just --list

[doc("Unit tests. `zig build test` also runs ziglint's formatter and linter. Arguments pass to the runner: `just test --filter=dotenv`")]
[group("test")]
test *ARGS:
    zig build test --summary all -- {{ ARGS }}

[doc("Unit tests in safe mode, where the optimizer cannot hide an overflow")]
[group("test")]
test-release-safe:
    zig build test -Doptimize=safe --summary all

[doc("Compare against direnv: `just bench`, or `just bench --flake ~/code/project`")]
[group("test")]
bench *ARGS:
    # A separate prefix per optimize mode: the install step will not rewrite a
    # binary it believes it already installed, so sharing zig-out with a debug
    # build leaves a slow binary in place.
    zig build -Doptimize=fast -p zig-out/fast
    ZIRENV=$PWD/zig-out/fast/bin/zirenv ./bench/bench.sh {{ ARGS }}

[doc("Code-level benchmarks: the watch blob codec, std flate against baskingspot/compress")]
[group("test")]
bench-micro *ARGS:
    zig build bench-code -- {{ ARGS }}

[doc("Check the prompt hook's decisions in bash and zsh")]
[group("test")]
hook:
    zig build -Doptimize=fast -p zig-out/fast
    ./test/hook.sh $PWD/zig-out/fast/bin/zirenv

[doc("Compare this build against the installed direnv, directory by directory")]
[group("test")]
parity *ARGS:
    zig build -Doptimize=fast -p zig-out/fast
    ZIRENV=$PWD/zig-out/fast/bin/zirenv bats {{ ARGS }} test/parity.bats

[doc("The gate: tests in both modes, and parity")]
[group("ci")]
check: test test-release-safe hook parity

[doc("Run this tree's binary. Arguments pass through: `just run hook zsh`")]
[group("dev")]
run *ARGS:
    zig build run -- {{ ARGS }}

[doc("Build the Nix package, static, with dependencies from the store")]
[group("test")]
package:
    nix build .#zirenv --print-build-logs
    ./result/bin/zirenv version --build

[doc("Regenerate build.zig.zon.nix after changing build.zig.zon")]
[group("dev")]
zon2nix:
    nix run github:jcollie/zon2nix#zon2nix -- --17 --nix=build.zig.zon.nix build.zig.zon

[doc("Lint this tree with the ziglint on PATH")]
[group("dev")]
ziglint *ARGS:
    ziglint {{ ARGS }}

[doc("Format the tree: imports first, then zig fmt, both through ziglint")]
[group("dev")]
fmt:
    ziglint fmt src build.zig build.zig.zon

