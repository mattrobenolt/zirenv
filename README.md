# zirenv

direnv rewritten in Zig, for bash, zsh, fish, pwsh, tcsh, elvish, and murex.
It runs the same `.envrc` files and uses the same allow store, so a repository
direnv already allowed stays allowed. `vim`, `gha`, and `systemd` are supported
as export-only targets.

direnv's hook starts a Go binary before every prompt to find out whether
anything changed. zirenv answers that with shell builtins and `stat`, and runs
the binary only when the directory moved or a watched file changed. That holds
in bash, zsh, fish, pwsh, and tcsh: fish's `test`, `string`, and `set` are
builtins too, PowerShell compares `LastWriteTimeUtc` in-process, and tcsh's
`-M` file inquiry reads mtimes with its builtin `filetest`. Elvish and murex
expose no in-process mtime comparison, so their hooks run the export on every
prompt as direnv does. An activation is that binary plus one `bash` child.
direnv's is six processes, four of them direnv calling itself.

These direnv commands are implemented:

- Commands you type: `hook`, `allow`, `deny`, `edit`, `exec`, `reload`,
  `prune`, `status` (with `--json`), `version`.
- Commands shell code calls: `export` (with `json` and `gzenv`), `stdlib`,
  `dotenv`, `fetchurl`, `check-required`, `dump`, `show_dump`, `apply_dump`,
  `watch`, `watch-list`, `watch-print`, `current`, `log`.

## Numbers

direnv 2.38.2 against zirenv on an EC2 instance (Linux, aarch64), where a bare
process costs about 0.56 ms. `just bench` runs every row; both tools use the
same `.envrc`.

| operation | direnv | zirenv | |
| --- | --- | --- | --- |
| prompt, nothing changed | 1.69 ms | 0.013 ms | 132x |
| `export`, nothing changed | 1.7 ms | 0.5 ms | 3.4x |
| activation, one-line `.envrc` | 15.9 ms | 2.7 ms | 5.8x |
| activation, `use flake` repository | 29.8 ms | 13.2 ms | 2.3x |

The prompt row is the one that matters, because it happens on every Enter. The
rest only happens when you change directory.

On the `use flake` repository both tools export the same 96 variables; a `diff`
of the two exports is empty.

What one process costs dominates every row measured as one invocation, and that
number belongs to the machine, not to either tool. Run `just bench` on the
machine you care about.

Hyperfine times both binaries in one run for every row except the prompt.
zirenv's side of the prompt is a shell function, not a process, so
`bench/prompt.zsh` times what each hook does with zsh's clock.

```sh
just bench                               # all rows but the flake one
just bench --flake path/to/flake-repo    # adds the use flake row
```

## The prompt hook

The hook runs `zirenv export zsh` only when `__direnv_stale` returns 0. The
function uses builtins and `stat`, never a process.

```zsh
__direnv_stale() {
  [[ -n $DIRENV_STAMP && $PWD == "$DIRENV_PWD" ]] || return 0
  local entry
  for entry in ${(f)DIRENV_WATCHES_TEXT}; do
    [[ -n $entry ]] || continue
    case $entry in
      +*) [[ ! -e ${entry#+} || ${entry#+} -nt $DIRENV_STAMP ]] && return 0 ;;
      -*) [[ -e ${entry#-} ]] && return 0 ;;
    esac
  done
  return 1
}
```

`DIRENV_PWD` is the directory where the binary last checked the environment.
When the shell has moved, the hook runs the binary, which decides whether a
different `.envrc` applies and records the new directory. A `cd` costs one
run; every prompt after it costs the function above. The check is on the
directory itself, so a project subdirectory uses the loaded `.envrc` without
running anything.

`DIRENV_STAMP` is a file whose mtime is the end of the last activation.
`DIRENV_WATCHES_TEXT` lists each watched file with `+` when it existed then and
`-` when it did not. A `+` file is stale when it is missing or newer than the
stamp. A `-` file is stale when it appears. The list holds the `.envrc` itself
and an absent entry for every `.envrc` between the shell and the loaded one, so
a nearer `.envrc` created while the shell stands still triggers a reload.

zirenv also writes `DIRENV_WATCHES`, the same list in direnv's format: JSON,
zlib, base64url. [flake-env](https://github.com/mattrobenolt/flake-env) and
nix-direnv read that variable. The hook reads the text form because a shell
cannot inflate zlib with builtins.

The fish, pwsh, and tcsh hooks carry the same guard. The PowerShell hook wraps
the interactive `prompt` function as well as direnv's `LocationChangedAction`.
The tcsh hook compares `cwd` and each watched file with `-M` and the stamp
through its `precmd` alias; because tcsh cannot carry the newline-separated watch
list through its quoting, zirenv writes a tcsh array next to `DIRENV_STAMP`
and the hook sources it with the builtin `source`.
The elvish and murex hooks keep direnv's registration points
(`edit:before-readline`, `onPrompt`) but call `zirenv export` on every prompt:
Elvish 0.21's `os:stat` does not expose timestamps, and murex has no `stat`
builtin. They trade the fork for correctness on touched watched files.
`zirenv export vim`, `gha`, and `systemd` are non-interactive formats; `hook`
rejects them with direnv's error messages.

## Activation

An activation runs the `.envrc` in one `bash -c` child. direnv calls back into
its own binary from inside bash for the stdlib, the watch list, the log line,
and the environment dump, and each of those is a process. zirenv puts the
stdlib in the script text, and `log_status` and `watch_file` are bash
functions. The environment comes back through bash's own `export -p` into a
temporary file, parsed by `src/declare.zig`.

`src/scan.zig` reads the rc before bash starts. A one-line `export FOO=bar`
names nothing the stdlib defines, so bash gets a short bootstrap instead of
44 KB of stdlib. An rc that calls `PATH_add` gets `PATH_add` and the functions
it calls, not all 66. `eval`, `source`, `use`, `layout`, and the helpers that
read another file (`source_env`, `dotenv`, `direnv_load`) force the full stdlib
and every `lib/*.sh`, because the file they read was never scanned.

The allow store is the same files direnv uses: the SHA-256 of the rc's absolute
path and contents, under `$XDG_DATA_HOME/direnv/allow`.

A load that runs past `warn_timeout` (five seconds by default, `[global]
warn_timeout` or `DIRENV_WARN_TIMEOUT` to change it) prints one line to stderr
and keeps going, the way direnv does.

## Install

```sh
brew install --cask mattrobenolt/stuff/zirenv    # macOS
nix profile add github:mattrobenolt/zirenv       # macOS or Linux
```

The cask exists from the first tagged release. The Nix package builds a static
binary from the dependency hashes in `build.zig.zon.nix`.

Build from source with Zig 0.17.1:

```sh
zig build -Doptimize=fast    # writes zig-out/bin/zirenv
```

The hook embeds the absolute path of the binary, so install zirenv where it
will stay before adding the hook to your shell config:

```sh
eval "$(zirenv hook zsh)"     # in ~/.zshrc
eval "$(zirenv hook bash)"    # in ~/.bashrc
zirenv hook fish | source     # in ~/.config/fish/config.fish
eval `zirenv hook tcsh`       # in ~/.tcshrc
eval (zirenv hook elvish)     # in ~/.config/elvish/rc.elv
```

In PowerShell's `$PROFILE`:

```powershell
Invoke-Expression (& zirenv hook pwsh | Out-String)
```

For murex, add the output of `zirenv hook murex` to `~/.murex_profile`.

To use it as a drop-in replacement for direnv, symlink it as `direnv`:
see [Replacing direnv](#replacing-direnv).

## Home Manager

The flake exports `homeManagerModules.default` (also as `homeModules`).
Add zirenv as an input and import the module:

```nix
{
  inputs.zirenv.url = "github:mattrobenolt/zirenv";

  # in the home-manager configuration
  imports = [ inputs.zirenv.homeManagerModules.default ];
  programs.zirenv.enable = true;
}
```

`programs.zirenv.enable` turns on home-manager's `programs.direnv` with
zirenv installed as `direnv`, so the generated hooks call `direnv` and
anything that shells out to it (`direnv exec`, editor plugins) keeps working.
If you also want the project's own name on `PATH`:

```nix
programs.zirenv.binaries = [ "direnv" "zirenv" ];
```

Everything under `programs.direnv` is still home-manager's: `config` writes
`direnv.toml`, the shell integration flags add the hooks, and
`nix-direnv.enable` behaves as it does for direnv. `programs.zirenv.package`
replaces the zirenv build that gets wrapped.

The flake carries flake-env as an input, so its `use_flake` is one option
away:

```nix
programs.zirenv.enable = true;
programs.zirenv.flake-env.enable = true;
```

flake-env and nix-direnv both define `use_flake`, so enabling flake-env sets
`programs.direnv.nix-direnv.enable = false` and an assertion rejects the
combination if both are turned on. The package is zirenv's pinned flake-env;
point `programs.zirenv.flake-env.package` at your own `inputs.flake-env` if
you track it yourself.

## Replacing direnv

Install the same binary as `direnv` with a symlink:

```sh
ln -s "$(command -v zirenv)" ~/.local/bin/direnv
```

If `~/.local/bin` comes before the real direnv in `PATH`, anything that calls
`direnv` gets zirenv. The hook line in your shell config still works, as do
`direnv allow` and editor plugins that read `direnv status --json`.

Both tools encode `DIRENV_DIFF` as direnv's gzenv: base64url(zlib(JSON)) over
the before-and-after maps, so a shell activated by one can be reverted or
re-entered by the other. `export gzenv`, `dump`, and `apply_dump` speak the
same format, and `apply_dump` still reads zirenv's older `declare -x` blocks.

## Version

`zirenv version` and `zirenv --version` print `2.38.2`, the direnv release
whose behavior zirenv implements. zirenv reports direnv's version because
nix-direnv refuses to run unless the binary reports 2.21.3 or later.

Bare `zirenv` and `zirenv help` print a banner that starts with
`direnv v2.38.2 (zirenv vX.Y.Z)`. `zirenv version --build` prints zirenv's own
version from `build.zig.zon`.

## What is not there

- `hook` and `export` support bash, zsh, fish, pwsh, tcsh, elvish, and murex,
  and `export` also supports `json`, `gzenv`, `vim`, `gha`, and `systemd`.
  `hook` rejects `gzenv`, `vim`, `gha`, and `systemd` with direnv's errors or
  `UnknownShell` for `gzenv`.
- The fork-free prompt guard lives in bash, zsh, fish, pwsh, and tcsh. The
  elvish and murex hooks run `zirenv export` every prompt because those shells
  cannot compare file mtimes with builtins; they are quiet on a fresh prompt
  but pay one process per prompt, like direnv.
- `dump` defaults to gzenv, like direnv; `dump FORMAT` also writes `bash`,
  `zsh`, `fish`, and pretty `json`. `apply_dump` reads gzenv, direnv's shell
  dumps (`export`/`unset` for bash and zsh, `set` for fish), and zirenv's older
  `declare -x` block.
- Fish's `direnv_fish_mode` is not implemented. direnv's opt-in modes move the
  export to `fish_preexec` so the prompt draws before the environment changes;
  zirenv always exports on `fish_prompt`, the default.

## Development

```sh
just check      # tests in debug and safe modes, then parity against the installed direnv
just zon2nix    # regenerate build.zig.zon.nix after a change to build.zig.zon
```

## License

MIT. `src/stdlib.sh` comes from direnv, also MIT, with patches.
`THIRD_PARTY.md` lists what changed and why.
