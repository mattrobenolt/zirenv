#!/usr/bin/env bash
# Compare zirenv against direnv.
#
#   bench/bench.sh [--flake DIR] [--runs N] [--warmup N]
#
# Every case is one hyperfine run with both binaries as commands, named
# "<case> / direnv" and "<case> / zirenv", so hyperfine owns the labels, the
# comparison, the statistics, and the exports. direnv is always the first
# command, so its result reads "N times faster than direnv".
#
# The fixture cases give each binary its own direnv.toml, with the same
# settings, through DIRENV_CONFIG. The flake case keeps the caller's config,
# because that is where nix-direnv's lib/*.sh lives and `use flake` needs it.
#
# The prompt is not a process, so it cannot be a hyperfine command: zirenv's
# hook answers from the shell with `[[ -nt ]]` and direnv's forks its export.
# bench/prompt.zsh times both with the shell's clock and prints one line each.

set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ours=${ZIRENV:-$here/zig-out/bin/zirenv}
theirs=${DIRENV:-$(command -v direnv)}
flake=""
runs=${RUNS:-50}
warmup=${WARMUP:-5}

while [[ $# -gt 0 ]]; do
  case $1 in
    --flake) flake=$2; shift 2 ;;
    --runs) runs=$2; shift 2 ;;
    --warmup) warmup=$2; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

hyperfine=$(command -v hyperfine)

# This script is usually started from a shell direnv already activated. That
# state would leak into both commands and hide the work being measured.
unset DIRENV_DIR DIRENV_DIFF DIRENV_WATCHES DIRENV_WATCHES_TEXT DIRENV_FILE DIRENV_STAMP
unset_args=()
for name in DIRENV_DIR DIRENV_DIFF DIRENV_WATCHES DIRENV_WATCHES_TEXT DIRENV_FILE DIRENV_STAMP; do
  unset_args+=(-u "$name")
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
results=$here/bench/results
mkdir -p "$results"

mkdir -p "$work/plain" "$work/path"
printf 'export FOO=bar\n' >"$work/plain/.envrc"
printf 'PATH_add bin\nexport OTHER=1\n' >"$work/path/.envrc"

# The same settings for both binaries, so the fixture cases measure the tools
# and not a difference in configuration.
for impl in direnv zirenv; do
  mkdir -p "$work/config-$impl"
  cat >"$work/config-$impl/direnv.toml" <<EOF
[global]
bash_path = "$(command -v bash)"
hide_env_diff = true
log_filter = "^\$"
strict_env = true

[whitelist]
prefix = ["/"]
EOF
done

# run_case <label> <dir> <direnv env> <zirenv env> <command>
run_case() {
  local label=$1 dir=$2 direnv_env=$3 zirenv_env=$4 command=$5
  ( cd "$dir" && "$hyperfine" -N -w "$warmup" -r "$runs" \
      --export-json "$results/$label.json" \
      --export-markdown "$results/$label.md" \
      --env "$direnv_env" -n "$label / direnv" "$theirs $command" \
      --env "$zirenv_env" -n "$label / zirenv" "$ours $command" )
}

printf 'direnv    %s\nzirenv    %s\nhyperfine %s\nhost      %s %s\n\n' \
  "$("$theirs" --version)" "$("$ours" version)" "$("$hyperfine" --version)" \
  "$(uname -s)" "$(uname -m)"

# A neutral control: what one process costs on this host, with no runtime and
# no work behind it. When this is high, process count, not code, is what the
# other rows are measuring.
"$hyperfine" -N -w "$warmup" -r "$runs" \
  --export-json "$results/control.json" \
  --export-markdown "$results/control.md" \
  -n "control / true" "$(type -P true)"

run_case version "$work/plain" "" "" version
run_case plain "$work/plain" "DIRENV_CONFIG=$work/config-direnv" "DIRENV_CONFIG=$work/config-zirenv" "export zsh"
run_case path_add "$work/path" "DIRENV_CONFIG=$work/config-direnv" "DIRENV_CONFIG=$work/config-zirenv" "export zsh"
if [[ -n $flake ]]; then
  run_case flake "$flake" "" "" "export zsh"
fi

# The warm case needs the state a previous activation left behind, passed with
# `--env` per command. The two binaries encode DIRENV_DIFF differently, so each
# gets its own capture.
capture() {
  local binary=$1 config=$2
  ( cd "$work/plain" && env "${unset_args[@]}" DIRENV_CONFIG="$config" zsh -f -c '
      eval "$('"$binary"' export zsh 2>/dev/null)"
      print -r -- "DIRENV_DIR=$DIRENV_DIR DIRENV_DIFF=$DIRENV_DIFF DIRENV_FILE=$DIRENV_FILE DIRENV_STAMP=$DIRENV_STAMP DIRENV_WATCHES=$DIRENV_WATCHES"'
  )
}

printf '\n'
( cd "$work/plain" && "$hyperfine" -N -w "$warmup" -r "$runs" \
    --export-json "$results/warm.json" --export-markdown "$results/warm.md" \
    --env "DIRENV_CONFIG=$work/config-direnv $(capture "$theirs" "$work/config-direnv")" \
    -n "warm / direnv" "$theirs export zsh" \
    --env "DIRENV_CONFIG=$work/config-zirenv $(capture "$ours" "$work/config-zirenv")" \
    -n "warm / zirenv" "$ours export zsh" )

printf '\nprompt (not a process; shell clock, not hyperfine)\n'
zsh -f "$here/bench/prompt.zsh" "$theirs" direnv "$work/plain"
zsh -f "$here/bench/prompt.zsh" "$ours" zirenv "$work/plain"

printf '\nexports: %s\n' "$results"
