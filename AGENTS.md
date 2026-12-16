# AGENTS.md

## Zig

Zig 0.17. Check an API against the pinned toolchain, never memory:

```sh
zig env                                   # .std_dir is the source for THIS zig
```

`std.fs` is gone; the filesystem is `std.Io.Dir` and `std.Io.File`, and every
method takes `io`. `std.fs.path` still exists as `std.Io.Dir.path`. A cast takes
one argument and takes the destination from context.

## Layout

- `src/main.zig` — dispatch and the commands. Control flow lives here.
- `src/Config.zig` — directories, bash path, `direnv.toml`.
- `src/Rc.zig` — finding, hashing, allowing an rc.
- `src/EnvDiff.zig` — the value stored in `DIRENV_DIFF`.
- `src/declare.zig` — parsing bash's `export -p`.
- `src/watch.zig` — the stamp and the watch list the hook reads.
- `src/shell.zig` — escaping, export formatters, and the hooks.
- `src/stdio.zig` — the buffered stdout and stderr streams.
- `src/stdlib.sh` — the bash functions an `.envrc` can call. Patched from
  direnv's, MIT, and embedded into the binary at build time.
- `.env` parsing is `stdx.dotenv` with the ruby dialect, the grammar direnv's
  parser accepts.

## Two rules that are load-bearing

1. **The prompt path must not fork.** `_direnv_hook` returns from
   `__direnv_stale` using shell builtins only. A change there is a performance
   regression even if every test passes; measure with `just parity` and the
   numbers in the README.
2. **An activation is one child.** Do not add a subprocess to the rc path:
   not for logging, not for watching, not for dumping the environment. The
   stdlib functions that used to call the binary are shell builtins now, and
   `test/parity.bats` exists to catch a behaviour change when you touch them.

`DIRENV_STAMP`, `DIRENV_WATCHES`, `DIRENV_WATCHES_TEXT`, `DIRENV_EXPORT_FILE`,
`DIRENV_LOG_FORMAT`, and `DIRENV_LOG_FILTER` are internal. Everything except
`DIRENV_EXPORT_FILE` may reach the user's shell; `DIRENV_EXPORT_FILE` is in the
diff ignore list.

## Releases

Tagging is the release: `v*` runs GoReleaser in `.github/workflows/release.yml`,
publishes the archives, and commits the cask to `mattrobenolt/homebrew-stuff`.
Do not create or push a `v*` tag without Matt's explicit approval. The checklist
is `RELEASING.md`.

## Verification

- `zig build test` runs tests, `ziglint fmt --check` (import layout plus
  `zig fmt`), `ziglint`, and compiles the executable (the only pass that
  analyzes every command).
- `just parity` compares the evaluated environment against the installed
  direnv in `test/parity.bats`, including the fish exports evaluated by fish.
  A change to escaping, diffing, or the stdlib must keep it green.
- `zig build --cache-poison=disallowed` must pass.
- `ZIRENV_TIMING=1 zirenv export zsh` prints per-phase microseconds to stderr
  (config, find, load, emit). `load` is the bash child; the rest is zirenv.
- `just package` builds the Nix derivation. `nix/package.nix` reads the
  version from `build.zig.zon` and takes its dependencies from
  `build.zig.zon.nix`, which is generated: run `just zon2nix` after touching
  `build.zig.zon`.

## Style

- Write through `src/stdio.zig`: `stdio.out`, `stdio.err`, `stdio.debug`, and
  `stdio.exit`. A raw `process.exit` drops buffered output.

House style is the baskingspot `zig-017` skill, plus Tiger Style where they
disagree: functions under 70 lines, explicit widths over `usize`, an enum over
a bool, no hand-rolled container that `std` already ships, and comments that
say why. Name an allocator parameter `arena` when every caller passes an arena
(the command layer does), and `gpa` only when the function can take either.
