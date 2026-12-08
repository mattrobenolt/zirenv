#!/usr/bin/env bash
# Compares zirenv against direnv.
#
#   bench/bench.sh [--flake DIR] [--runs N]
#
# `--flake` points at a repo whose `.envrc` calls `use flake`. That row runs
# with the caller's environment, because nix has to be findable; the synthetic
# rows run under `env -i` so the only variables are the ones the fixture sets.
#
# All timings are milliseconds per operation, lower is better.

set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
ours=${ZIRENV:-$here/zig-out/bin/zirenv}
theirs=${DIRENV:-$(command -v direnv)}
flake=""
runs=50

while [[ $# -gt 0 ]]; do
  case $1 in
    --flake) flake=$2; shift 2 ;;
    --runs) runs=$2; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

[[ -x $ours ]] || { echo "build first: zig build -Doptimize=fast" >&2; exit 2; }
[[ -x $theirs ]] || { echo "direnv not found; set DIRENV=/path/to/direnv" >&2; exit 2; }
hyperfine_bin=$(command -v hyperfine) || { echo "hyperfine not found" >&2; exit 2; }

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
base_path=/run/current-system/sw/bin:/usr/bin:/bin
dirs_gone=(DIRENV_DIR DIRENV_DIFF DIRENV_WATCHES DIRENV_FILE DIRENV_STAMP)
unset_args=()
for name in "${dirs_gone[@]}"; do unset_args+=(-u "$name"); done

mkdir -p "$root/home/.config/direnv"
# Whitelist everything so both tools take the same code path: this measures
# work done, not the verdict of the allow check.
printf '[whitelist]\nprefix = ["/"]\n' >"$root/home/.config/direnv/direnv.toml"
clean_env=(env -i HOME="$root/home" PATH="$base_path" TERM=dumb)

printf '%-30s %11s %11s %8s\n' "operation" "direnv" "zirenv" "ratio"
printf '%-30s %11s %11s %8s\n' "------------------------------" "----------" "----------" "--------"

row() {
  local label=$1 a=$2 b=$3 ratio
  if [[ -z $a || -z $b ]]; then
    printf '%-30s %11s %11s %8s\n' "$label" "${a:-n/a}" "${b:-n/a}" "-"
    return
  fi
  ratio=$(awk -v a="$a" -v b="$b" 'BEGIN { printf "%.1fx", a / b }')
  printf '%-30s %9.2f ms %9.2f ms %8s\n' "$label" "$a" "$b" "$ratio"
}

# hyperfine 2.0 prints "  Wall Time   350.5 µs ± ..."; older prints
# "  Time (mean ± σ):  12.3 ms". Normalize both to milliseconds.
millis() {
  awk '
    /Wall Time/ {
      value = $3; unit = $4;
      if (unit == "µs") value /= 1000;
      else if (unit == "s") value *= 1000;
      print value; exit
    }
    /Time \(mean/ {
      split($0, parts, "[:±]");
      split(parts[2], value);
      if (index($0, " µs") > 0) value[1] /= 1000;
      else if (index($0, " s ") > 0) value[1] *= 1000;
      print value[1]; exit
    }'
}

hyperfine_of_clean() {
  "${clean_env[@]}" "$hyperfine_bin" --shell=none --ignore-failure \
    -w 10 -r "$runs" "$1" 2>/dev/null | millis
}

cold_clean() {
  local label=$1 dir=$2
  local a b
  a=$(cd "$dir" && "${clean_env[@]}" "$hyperfine_bin" --shell=none --ignore-failure \
    -w 5 -r "$runs" "$theirs export zsh" 2>/dev/null | millis)
  b=$(cd "$dir" && "${clean_env[@]}" "$hyperfine_bin" --shell=none --ignore-failure \
    -w 5 -r "$runs" "$ours export zsh" 2>/dev/null | millis)
  row "$label" "$a" "$b"
}

cold_real() {
  local label=$1 dir=$2
  local a b
  a=$(cd "$dir" && env "${unset_args[@]}" "$hyperfine_bin" --shell=none --ignore-failure \
    -w 5 -r "$runs" "$theirs export zsh" 2>/dev/null | millis)
  b=$(cd "$dir" && env "${unset_args[@]}" "$hyperfine_bin" --shell=none --ignore-failure \
    -w 5 -r "$runs" "$ours export zsh" 2>/dev/null | millis)
  row "$label" "$a" "$b"
}

row "process floor" \
  "$(hyperfine_of_clean "$theirs version")" \
  "$(hyperfine_of_clean "$ours version")"

mkdir -p "$root/plain" "$root/path"
printf 'export FOO=bar\n' >"$root/plain/.envrc"
printf 'PATH_add bin\nexport OTHER=1\n' >"$root/path/.envrc"
cold_clean "activation, plain rc" "$root/plain"
cold_clean "activation, PATH_add" "$root/path"
if [[ -n $flake ]]; then
  cold_real "activation, use flake" "$flake"
fi

# The warm path is a shell loop: the unit of work is one invocation from a
# shell that already has the environment, which hyperfine cannot express.
warm() {
  local binary=$1
  DIRENV_BIN=$binary zsh -f -c '
    zmodload zsh/datetime
    cd '"$root"'/plain
    eval "$(env -u DIRENV_DIR -u DIRENV_DIFF -u DIRENV_WATCHES -u DIRENV_FILE -u DIRENV_STAMP \
      "$DIRENV_BIN" export zsh 2>/dev/null)"
    s=$EPOCHREALTIME
    repeat 200 { "$DIRENV_BIN" export zsh >/dev/null 2>&1 }
    e=$EPOCHREALTIME
    printf "%s" $(( (e-s)*1000.0/200 ))'
}

# zirenv's guard, measured on its own. It answers with two stat calls.
guard() {
  local binary=$1
  DIRENV_BIN=$binary zsh -f -c '
    zmodload zsh/datetime
    cd '"$root"'/plain
    eval "$("$DIRENV_BIN" hook zsh)"
    eval "$(env -u DIRENV_DIR -u DIRENV_DIFF -u DIRENV_WATCHES -u DIRENV_FILE -u DIRENV_STAMP \
      "$DIRENV_BIN" export zsh 2>/dev/null)"
    s=$EPOCHREALTIME
    repeat 20000 { __direnv_stale }
    e=$EPOCHREALTIME
    printf "%s" $(( (e-s)*1000.0/20000 ))'
}

theirs_warm=$(warm "$theirs")
ours_warm=$(warm "$ours")
row "export, nothing changed" "$theirs_warm" "$ours_warm"

# direnv's hook forks that export on every prompt, so the warm number is its
# prompt cost. zirenv's prompt calls the guard instead.
ours_guard=$(guard "$ours")
row "prompt hook" "$theirs_warm" "$ours_guard"
printf '\n%s\n' "prompt hook: direnv's column is its warm export, which its hook runs on every prompt."
