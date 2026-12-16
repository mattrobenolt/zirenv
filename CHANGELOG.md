# Changelog

## Unreleased

- Shell support beyond bash, zsh, and fish. `export` speaks direnv's pwsh,
  tcsh, elvish, murex, vim, gha, and systemd formats, ported from its
  `shell_*.go` escaping and encoders. `hook` covers pwsh, tcsh, elvish, and
  murex while vim, gha, and systemd reject it with direnv's error messages.
  The PowerShell hook keeps the fork-free mtime guard with in-process
  `LastWriteTimeUtc` and `Test-Path`; tcsh uses its `-M` file inquiry and
  sources a watch array written next to the stamp; Elvish 0.21 and murex lack
  an in-process mtime comparison, so their hooks fall back to running the export
  each prompt. The parity suite evaluates the four interactive shells and
  normalizes the three rendered formats against direnv, and the devShell gained
  powershell, tcsh, elvish, murex, and vim.
- `help` is rendered from the command table, and `help SHOW_PRIVATE` lists
  private commands with direnv's `*` prefix and `* = private commands` footer.
  The usage text includes `fetchurl` and the full shell list.
- `DIRENV_DIFF` is direnv's gzenv format: padded base64url(zlib(JSON)) over the
  before-and-after maps. A shell activated by zirenv can now be reverted by
  direnv (for example, an upstream `direnv exec` inside a devshell that puts
  its own `direnv` first on PATH), and zirenv decodes direnv's diffs. The old
  zirenv binary layout still decodes.
- `export gzenv` matches direnv's compressed ShellExport map, with unset keys
  as JSON `null`. `dump` defaults to gzenv like direnv and writes bash, zsh,
  fish, or pretty JSON on request; `apply_dump` reads gzenv, direnv's shell
  dumps, and the old `declare -x` block.
- Shell quoting is `stdx.shell`. zirenv keeps the dialect dispatch and streams
  `export` words instead of allocating an escaped copy of every value; the
  escape tables and their shape tests are gone. The byte tests that remain
  check the wrapper picks the right dialect, and they still pass unchanged.
- stdx is pinned to the v0.9.0 release instead of a main-branch commit.

- `dotenv` parses with `stdx.dotenv`'s ruby dialect, the grammar direnv
  ports: dotted keys, `KEY: value`, CR line endings, and greedy multiline
  quotes. The command honors its shell argument and expands `${PWD}` against
  the file's directory, as direnv does. The local parser and its tests are
  gone; a parity fixture runs both tools and compares the environments.

## 0.3.0

- A home-manager module (`homeManagerModules.default`, also `homeModules`)
  installs zirenv as `direnv` and enables `programs.direnv` with it, so
  home-manager's hooks, `direnv.toml`, and `nix-direnv` option keep working.
  `programs.zirenv.binaries` adds the `zirenv` name as well.
- `programs.zirenv.flake-env.enable` installs flake-env's direnvrc the way
  home-manager installs nix-direnv's, from a flake-env input pinned by this
  flake. Enabling it turns off nix-direnv, since both define `use_flake`.
- `warn_timeout` parsing is `stdx.time.Duration.parse`, with stdx pinned to a
  main-branch commit until it tags that work. The local parser is gone, and
  `status` spells the duration with stdx's formatter (`1m`, not direnv's
  `1m0s`).
- The warning no longer uses a signal handler. The child wait is watchable:
  `pidfd_open` plus `poll` on Linux, `kqueue` with `EVFILT_PROC` on macOS.
  When the deadline passes, the waiting thread prints the line and waits
  again without one. No static message, no thread, and macOS is millisecond
  instead of whole-second.

## 0.2.0

- `warn_timeout` works. `[global] warn_timeout` and `DIRENV_WARN_TIMEOUT` take
  Go durations, a slow activation prints one line while it runs, and `status`
  prints the value.
- A load prints direnv's `direnv: export +FOO -BAR ~PATH` summary, and the
  bootstrap behind a plain rc prints `direnv: loading <rc>`. `hide_env_diff`,
  `log_format`, and a `^$` `log_filter` silence the summary the way direnv
  does.
- `require_allowed` works again on the subset path. It runs `eval` on text from
  the binary, and that text calls `log_error`; the scan now keeps the whole
  stdlib when a reachable function evaluates anything, so the approval line
  prints instead of `log_error: command not found`.
- `status --json` is byte-identical to direnv's for a loaded shell and for a
  stale `DIRENV_FILE`: keys in Go's order, `allowed` as direnv's 0/1/2 status,
  and `null` instead of an error when the rc is gone.
- `prune` also prunes `allowed-required`, as its help text and direnv promise:
  approvals for a changed file or a no-longer-allowed rc are removed.
- fish: `export fish` and `hook fish`, lazy like the other two shells. The
  parity suite evaluates both tools' fish exports in fish and compares the
  environments.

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
