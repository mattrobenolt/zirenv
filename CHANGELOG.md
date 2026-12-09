# Changelog

## 0.1.0

- First working replacement: `hook`, `export`, `allow`/`deny`, `status`,
  `reload`, `prune`, `edit`, `exec`, `stdlib`, `version`, `log`, `dump`,
  `show_dump`, `apply_dump`, `dotenv`, `watch`, `check-required`.
- The prompt path answers from the shell with `stat`, not a process.
- An activation runs one `bash` child and returns the environment through
  `export -p`.
- `status --json`, `require_allowed` approvals, and `fetchurl` over HTTPS.
- The stdlib and `lib/*.sh` load only when the rc names something they define:
  a plain activation went from 7.5 ms to 3.2 ms. `use` and `layout` are
  dynamic dispatch, so an rc that mentions either loads both in full.
- `DIRENV_WATCHES` is direnv's base64(zlib(JSON)) blob, so flake-env and
  nix-direnv decode it without a `direnv watch` fallback. The fork-free hook
  reads `DIRENV_WATCHES_TEXT` instead, and a foreign encoding is ignored
  rather than recorded as a file name.
- `export -p` parsing accepts the multi-line double-quoted values bash 3.2
  emits for a variable that contains a newline.
- `bench/bench.sh` compares both tools with hyperfine.
- `show_dump` prints a watch list the way nix-direnv reads it, so `use flake`
  invalidates its cached profile when a watched file changes.
- `current`, `watch-list`, `watch-print`, and `export json`.
- On a real `use flake` repo the activated environment matches direnv's, and
  activation is about 1.8x faster.
- `version` reports 2.38.2 for compatibility; `version --build` reports this
  project's version from `build.zig.zon`. The usage banner identifies the
  build as `direnv v2.38.2 (zirenv vX.Y.Z)`.
