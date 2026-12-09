# zirenv

A `direnv` replacement that costs nothing when nothing changed. Zig, one
dependency, and a prompt path that does not fork.

The Go original forks a process on every prompt to discover that the directory
did not change. This one answers that question with shell builtins and `stat`,
and only runs when the answer is yes. An activation is one `bash` child instead
of six processes, because the stdlib is embedded and the environment comes back
through `export -p` rather than a JSON round trip.

Drop-in for the commands a zsh or bash user actually invokes: `hook`, `export`
(including `json`), `allow`, `deny`, `status` (including `--json`), `reload`,
`prune`, `edit`, `exec`, `stdlib`, `version`, `log`, `dump`, `show_dump`,
`apply_dump`, `dotenv`, `fetchurl`, `watch`, `watch-list`, `watch-print`,
`current`, `check-required`.

## Numbers

Against direnv 2.38.2, on the same `.envrc`. The two platforms differ mostly
in what one process costs, so both are listed.

Linux, aarch64 (an EC2 instance, where a bare process costs about 0.6 ms):

| operation | direnv | zirenv | |
| --- | --- | --- | --- |
| one process, `version` | 1.5 ms | 0.4 ms | 3.8x |
| activation, one-line `.envrc` | 15.7 ms | 2.6 ms | 5.9x |
| activation, `PATH_add` | 17.3 ms | 8.1 ms | 2.1x |
| activation, real `use flake` repo | 56.0 ms | 28.2 ms | 2.0x |
| `export` when it does run, nothing changed | 1.7 ms | 0.4 ms | 3.8x |
| prompt, nothing changed | 1.69 ms | 0.0134 ms | 126x |
| peak RSS, one process | 9.5 MiB | 4.8 MiB | |

macOS, arm64 (`just bench` on a laptop, where a process costs about 10 ms):

| operation | direnv | zirenv | |
| --- | --- | --- | --- |
| one process, `version` | 10.6 ms | 9.9 ms | 1.1x |
| activation, one-line `.envrc` | 85.0 ms | 20.6 ms | 4.1x |
| activation, `PATH_add` | 87.9 ms | 75.8 ms | 1.2x |
| `export` when it does run, nothing changed | 10.9 ms | 9.7 ms | 1.1x |
| prompt, nothing changed | 12.07 ms | 0.0172 ms | 702x |
| peak RSS, one process | 9.7 MiB | 1.7 MiB | |

On macOS a bare process costs about 10 ms, and both tools pay it, so every row
measured as "one invocation" collapses toward that number. What survives is
process count: an activation goes from six processes to two, which is the 4x on
a plain rc. `PATH_add` is the weak row on both platforms, because both tools
parse the same 44 KB of stdlib and that parse is not the part zirenv improved.

The prompt is where the design pays for itself. direnv's hook forks on every
Enter, so a prompt costs a whole process; zirenv's answers with `[[ -nt ]]`.
That gap grows with the cost of a process, which is why it is 126x here and
702x on a Mac.

On the flake repo (96 variables after activation) the resulting environment is
byte-identical to direnv's, checked by diffing the two exports.

Reproduce it:

```sh
just bench --flake ~/code/cpuid-zig   # or any repo that runs `use flake`
```

Hyperfine owns each comparison: both binaries are commands in one run, so the
table, the statistics, and the `Nx faster` line are hyperfine's, not a script's.
The prompt is the exception, because zirenv's hook is a shell function and
direnv's is a fork; `bench/prompt.zsh` times both with the shell's clock and
labels the result for what it is.

Run it on each machine. `fork` and process startup cost far more here than on
macOS, so the absolute numbers and some of the ratios move, even though the
design does not.

The prompt row is the one that matters. It runs on every Enter, and it is now
two `stat` calls in the shell instead of a Go binary.

## How the prompt gets cheap

`direnv hook zsh` emits a hook whose first act is a shell function:

```zsh
[[ -n $DIRENV_STAMP && $PWD -ef ${DIRENV_DIR#-} ]] || return 0
for entry in ${(f)DIRENV_WATCHES_TEXT}; do
  +*) [[ -e ${entry#+} && ${entry#+} -nt $DIRENV_STAMP ]] && return 0 ;;
  -*) [[ -e ${entry#-} ]] && return 0 ;;
esac
```

`DIRENV_WATCHES_TEXT` records each watched file with a `+` when it existed at
activation and a `-` when it did not, so a deleted file, a created `.env`, and
an edited `.envrc` all trigger a reload exactly once. The stamp file's mtime is
the moment the activation finished. Nothing is forked to compare them. `-ef`
compares the directory by inode, so a shell whose `PWD` is a symlink does not
look stale on every prompt.

`DIRENV_WATCHES` carries the same list in direnv's own encoding,
base64(zlib(JSON)), because `lib/*.sh` decoders such as flake-env and
nix-direnv read it. Both encodings are written on every activation, and both
are accepted on input.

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

## Install

```sh
brew install --cask mattrobenolt/stuff/zirenv     # macOS, from a tagged release
nix profile install github:mattrobenolt/zirenv    # macOS or Linux
```

Or build it:

```sh
zig build -Doptimize=fast
```

The Nix package builds a static binary from the dependency hashes in
`build.zig.zon.nix`, so it needs no network. Run `just zon2nix` after changing
`build.zig.zon`.

The hook embeds the absolute path of the binary, so install it where it will
live before adding `eval "$(zirenv hook zsh)"` to your shell config.

## Replacing direnv

Install the same binary under the name `direnv`:

```sh
ln -s "$(command -v zirenv)" ~/.local/bin/direnv
```

Everything that shells out to `direnv` keeps working: the hook line in your
rc file, `direnv allow`, `direnv status --json`, and the allow store, which is
the same set of files under `$XDG_DATA_HOME/direnv/allow`. A repository that
direnv already allowed stays allowed.

Two things change, both internal. `DIRENV_DIFF` is this project's encoding, so
a shell activated by direnv cannot hand its loaded environment to zirenv or the
reverse; run one tool per session. And `direnv version` reports `2.38.2` either
way, which is deliberate: `nix-direnv` refuses to run below `2.21.3`.

## Development

```sh
just check          # tests in two modes, parity against the installed direnv
just bench          # the numbers above
```

## Version

`zirenv version` and `zirenv --version` print `2.38.2`: the direnv release
whose behaviour this implements. nix-direnv refuses to activate an rc unless
the binary claims at least 2.21.3, so reporting this project's own version
would break every flake. Bare `zirenv` and `zirenv help` start with
`direnv v2.38.2 (zirenv vX.Y.Z)`, and `zirenv version --build` prints `X.Y.Z`
from `build.zig.zon`.

## What is not there

The command surface is smaller than direnv's, and some wire formats are this
project's own.

Shell formats: `hook` and `export` implement `bash` and `zsh`. `export json`
writes the JSON object of names and values. `fish`, `pwsh`, `tcsh`, `elvish`,
`murex`, `vim`, `gha`, `systemd`, and `gzenv` are absent, so `hook fish` and
`export fish` fail with `UnknownShell`.

Encoding and schema:

- `DIRENV_DIFF` is a versioned base64 blob of this project's before/after maps
  (`src/EnvDiff.zig`). It is not direnv's gzenv, so a shell activated by direnv
  cannot hand its loaded environment to zirenv, or the reverse. The allow
  store is compatible, so an already-allowed repository stays allowed.
- `dump` writes bash's `declare -x` block by default, and a flat JSON object
  for `dump json`. `apply_dump` reads that block. direnv's `export` statements
  and gzenv blobs do not apply.
- `status --json` is generated from this project's structs. The current field
  names match direnv's `config` and `state` objects, but key order and future
  fields are not a compatibility promise.
- `help 1` accepts `SHOW_PRIVATE` and ignores it. The private commands
  (`apply_dump`, `show_dump`, `watch`, ...) still run when named, but the usage
  text never lists them.
- `warn_timeout` is accepted in `direnv.toml` because unknown keys do not fail
  the parse. It is not acted on, and `status` does not print it.

## License

MIT. `src/stdlib.sh` is vendored from direnv (MIT) and patched; see
`THIRD_PARTY.md` for what changed and why.
