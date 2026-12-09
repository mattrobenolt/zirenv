#!/usr/bin/env bash
# Compares this build against the direnv it replaces, directory by directory.
#
# Each fixture is exported by both binaries from the same clean environment,
# the output is evaluated in a fresh zsh, and the resulting environment is
# compared after dropping the DIRENV_* bookkeeping, which is allowed to differ.
#
#   test/parity.sh [path-to-zirenv] [path-to-direnv]

set -uo pipefail

ours=${1:-$(cd "$(dirname "$0")/.." && pwd)/zig-out/bin/zirenv}
theirs=${2:-$(command -v direnv)}

if [[ ! -x $ours ]]; then
  printf 'no zirenv at %s\n' "$ours" >&2
  exit 2
fi
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

# The fixtures run with an empty environment, so this is the PATH both tools
# see. NixOS keeps its system profile here; Ubuntu and macOS do not have it.
if [[ -d /run/current-system/sw/bin ]]; then
  base_path=/run/current-system/sw/bin:/usr/bin:/bin
else
  base_path=/usr/bin:/bin
fi
failures=0

clean() {
  env -i HOME="$root/home" PATH="$base_path" TERM=dumb "$@"
}

# The environment a shell ends up with after evaluating an export.
result() {
  local binary=$1 dir=$2
  ( cd "$dir" && clean zsh -f -c 'eval "$('"$binary"' export zsh 2>/dev/null)"; setopt nonomatch; unset -m 'DIRENV_*'; env' ) |
    grep -v -E '^(_=|SHLVL=|PWD=|OLDPWD=)' | sort
}

check() {
  local name=$1 dir=$2
  local a b
  a=$(result "$theirs" "$dir")
  b=$(result "$ours" "$dir")
  if [[ $a == "$b" ]]; then
    printf 'ok   %s\n' "$name"
  else
    printf 'FAIL %s\n' "$name"
    diff <(printf '%s\n' "$a") <(printf '%s\n' "$b") | sed 's/^/     /' | head -20
    failures=$((failures + 1))
  fi
}

mkdir -p "$root/home/.config/direnv"
# Without this both tools refuse to load the fixtures, and every comparison
# below would pass because neither side did anything.
printf '[whitelist]\nprefix = ["/"]\n' >"$root/home/.config/direnv/direnv.toml"

# 1. A plain export.
mkdir -p "$root/plain"
printf 'export FOO=bar\n' >"$root/plain/.envrc"
check "plain export" "$root/plain"

# 2. PATH_add prepends.
mkdir -p "$root/path/bin"
printf 'PATH_add bin\nexport OTHER=1\n' >"$root/path/.envrc"
check "PATH_add" "$root/path"

# 3. Long values and quoting hazards.
mkdir -p "$root/weird"
cat >"$root/weird/.envrc" <<'ENVRC'
export SPACE='a b'
export QUOTE="it's \"quoted\""
export NEWLINE=$'one\ntwo'
export BACKSLASH='c:\path\to'
export DOLLAR='$HOME is not expanded'
export UTF8='héllo'
export EMPTY=
export TABS=$'a\tb'
ENVRC
check "quoting hazards" "$root/weird"

# 4. Removing a variable the parent had.
mkdir -p "$root/remove"
printf 'unset REMOVE_ME\n' >"$root/remove/.envrc"
remove_result() {
  local binary=$1
  ( cd "$root/remove" && clean REMOVE_ME=here zsh -f -c 'eval "$('"$binary"' export zsh 2>/dev/null)"; setopt nonomatch; unset -m 'DIRENV_*'; env' ) |
    grep -v -E '^(_=|SHLVL=|PWD=|OLDPWD=)' | sort
}
a=$(remove_result "$theirs")
b=$(remove_result "$ours")
if [[ $a == "$b" ]]; then
  printf 'ok   unset inherited\n'
else
  printf 'FAIL unset inherited\n'
  diff <(printf '%s\n' "$a") <(printf '%s\n' "$b") | sed 's/^/     /' | head -20
  failures=$((failures + 1))
fi

# 5. Many variables at once.
mkdir -p "$root/many"
{
  for i in $(seq 1 50); do printf 'export MANY_%d=value_%d\n' "$i" "$i"; done
} >"$root/many/.envrc"
check "fifty variables" "$root/many"

# 6. source_env into a sibling.
mkdir -p "$root/nested/sub"
printf 'export NESTED=1\nexport NESTED_PATH=$PWD\n' >"$root/nested/common.envrc"
printf 'source_env ../common.envrc\nexport SUB=2\n' >"$root/nested/sub/.envrc"
check "source_env" "$root/nested/sub"

# 7. A blocked rc still records the directory, and unloads cleanly. This case
# gets its own empty config directory, because the shared one whitelists
# everything and nothing would block.
mkdir -p "$root/blocked"
printf 'export BLOCKED=1\n' >"$root/blocked/.envrc"
blocked_result() {
  local binary=$1
  ( cd "$root/blocked" && clean DIRENV_CONFIG="$root/nocfg" zsh -f -c '
      eval "$('"$binary"' export zsh 2>/dev/null)"
      setopt nonomatch
      unset -m "DIRENV_*"
      env' ) | grep -v -E '^(_=|SHLVL=|PWD=|OLDPWD=)' | sort
}
a=$(blocked_result "$theirs")
b=$(blocked_result "$ours")
if [[ $a == "$b" ]]; then
  printf 'ok   blocked rc\n'
else
  printf 'FAIL blocked rc\n'
  diff <(printf '%s\n' "$a") <(printf '%s\n' "$b") | sed 's/^/     /' | head -20
  failures=$((failures + 1))
fi

# 8. Leaving the directory restores the base environment.
leaving() {
  local binary=$1 dir=$2
  ( cd "$dir" && clean zsh -f -c 'eval "$('"$binary"' export zsh 2>/dev/null)"; cd '"$root"'; eval "$('"$binary"' export zsh 2>/dev/null)"; setopt nonomatch; unset -m 'DIRENV_*'; env' ) |
    grep -v -E '^(_=|SHLVL=|PWD=|OLDPWD=)' | sort
}
a=$(leaving "$theirs" "$root/plain")
b=$(leaving "$ours" "$root/plain")
if [[ $a == "$b" ]]; then
  printf 'ok   unload on leaving\n'
else
  printf 'FAIL unload on leaving\n'
  diff <(printf '%s\n' "$a") <(printf '%s\n' "$b") | sed 's/^/     /' | head -20
  failures=$((failures + 1))
fi

# 9. Option spellings. direnv accepts three long flags with a single dash, and
#    strips a leading dash from the shell name because `$0` is `-zsh` in a
#    login shell. A parser that classifies tokens before the command reads
#    them gets both wrong, so compare what each binary accepts.
forms=(
  "status -json"
  "status --json"
  "log -status message"
  "log --error message"
  "watch-print --null"
  "hook -zsh"
  "export -zsh"
  "version"
  "--version"
)
for form in "${forms[@]}"; do
  read -r -a argv <<<"$form"
  ( cd "$root/plain" && clean "$theirs" "${argv[@]}" >/dev/null 2>&1 ); a=$?
  ( cd "$root/plain" && clean "$ours" "${argv[@]}" >/dev/null 2>&1 ); b=$?
  if [[ $a != "$b" ]]; then
    printf 'FAIL cli %s: direnv=%d zirenv=%d\n' "$form" "$a" "$b"
    failures=$((failures + 1))
  else
    printf 'ok   cli %s\n' "$form"
  fi
done

printf '\n%d failure(s)\n' "$failures"
exit $((failures > 0))
