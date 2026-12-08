# zirenv

A `direnv` replacement that costs nothing when nothing changed. Zig, one
dependency, and a prompt path that does not fork.

The Go original forks a process on every prompt to discover that the directory
did not change. This one answers that question with shell builtins and `stat`,
and only runs when the answer is yes. An activation is one `bash` child instead
of six processes, because the stdlib is embedded and the environment comes back
through `export -p` rather than a JSON round trip.

Drop-in for the commands a zsh or bash user actually invokes: `hook`, `export`,
`allow`, `deny`, `status` (including `--json`), `reload`, `prune`, `edit`,
`exec`, `stdlib`, `version`, `log`, `dump`, `show_dump`, `apply_dump`,
`dotenv`, `fetchurl`, `watch`, `check-required`.

## Numbers

Measured on this machine (aarch64 Linux, bwrap-free EC2 instance), against
direnv 2.38.2, on the same `.envrc`:

| operation | direnv | zirenv | |
| --- | --- | --- | --- |
| process floor, nothing to do | 1.50 ms | 0.27 ms | 5.6x |
| activation, one-line `.envrc` | 13.7 ms | 1.7 ms | 8.1x |
| activation, `PATH_add` | 14.7 ms | 6.5 ms | 2.3x |
| activation, real `use flake` repo | 55 ms | 28 ms | 2.0x |
| `export` when it does run, nothing changed | 1.69 ms | 0.60 ms | 2.8x |
| prompt, nothing changed | 1.69 ms | 0.013 ms | 126x |
| processes per activation | 6 | 2 | |

The activation rows run under `env -i`, so the only variables are the fixture's
and the numbers are smaller than they are in a real session, where the
environment is large enough to make every `fork` copy it. Both tools are
measured the same way.

On the flake repo (96 variables after activation) the resulting environment is
byte-identical to direnv's, checked by diffing the two exports.

Reproduce it:

```sh
just bench --flake ~/code/cpuid-zig   # or any repo that runs `use flake`
```

The harness uses hyperfine where one process is the unit of work, and a shell
loop where the unit is a function call, because the prompt cannot be measured
as a single `exec`. Run it on each machine: `fork` costs an order of magnitude
more on Linux than on macOS, so the ratios are not portable even though the
design is.

The prompt row is the one that matters. It runs on every Enter, and it is now
two `stat` calls in the shell instead of a Go binary.

## How the prompt gets cheap

`direnv hook zsh` emits a hook whose first act is a shell function:

```zsh
[[ -n $DIRENV_STAMP && $PWD == ${DIRENV_DIR#-} ]] || return 0
for entry in ${(f)DIRENV_WATCHES}; do
  +*) [[ -e ${entry#+} && ${entry#+} -nt $DIRENV_STAMP ]] && return 0 ;;
  -*) [[ -e ${entry#-} ]] && return 0 ;;
esac
```

`DIRENV_WATCHES` records each watched file with a `+` when it existed at
activation and a `-` when it did not, so a deleted file, a created `.env`, and
an edited `.envrc` all trigger a reload exactly once. The stamp file's mtime is
the moment the activation finished. Nothing is forked to compare them.

The binary makes the same decision with `stat` when it does run, so a `cd`
inside a project that changes nothing produces no output and no exports.

## Activation

One `bash -c` child. The stdlib is spliced into the script text, not fetched by
`eval "$(direnv stdlib)"`; `log_status` and `watch_file` are shell builtins
rather than subprocesses; the environment comes back through bash's own
`export -p` into a file the parent reads. The parser for that output is
`src/declare.zig`, with tests for every quoting form bash emits.

Before that, `src/scan.zig` reads the rc and asks whether it names anything the
44 KB stdlib or any `lib/*.sh` defines. A one-line `export FOO=bar` names
nothing, so bash parses a ten-line bootstrap instead of two libraries; the
activation drops from 7.5 ms to 3.2 ms. An rc that calls `PATH_add` or
`use flake` gets the full stdlib, because the scan found the name. The scan is
conservative: `eval`, `source`, and the helpers that read another file
(`source_env`, `dotenv`, `direnv_load`) count as "load everything", since the
file they read was never scanned.

The allow store is byte-compatible with direnv: same SHA-256 of the path and
contents under `$XDG_DATA_HOME/direnv/allow`. A repository already allowed by
the Go tool stays allowed.

## Building

```sh
zig build -Doptimize=fast
just check
```

The hook embeds the absolute path of the binary, so install it where it will
live before adding `eval "$(zirenv hook zsh)"` to your shell config.

To replace direnv outright, install the same binary as `direnv`: the hook
already carries the resolved path, so the name it was installed under is the
name it reports and the name `allow` instructions mention.

## Version

`zirenv version` prints `2.38.2`: the direnv release whose behaviour this
implements. nix-direnv refuses to activate an rc unless the binary claims at
least 2.21.3, so reporting this project's own version would break every flake.
`zirenv version --build` prints the actual build.

## What is not there

Fish, pwsh, tcsh, elvish, murex, vim, gha, and systemd export formats. The
`json` and `gzenv` dump formats are replaced by bash's `declare -x` block, which
`dump` and `apply_dump` share. `DIRENV_DIFF` uses this project's encoding, not
direnv's gzenv, so the two cannot hand a loaded environment to each other.

## License

MIT. `src/stdlib.sh` is vendored from direnv (MIT) and patched; see
`THIRD_PARTY.md` for what changed and why.
