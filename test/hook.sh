#!/usr/bin/env bash
# Checks the decisions the prompt hook makes, in both shells. The hook is the
# only part of the design that runs with no process, so it is also the part
# that a wrong `[[` can break without any other test noticing.
#
#   test/hook.sh [path-to-zirenv]

set -uo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
zirenv=${1:-$here/zig-out/fast/bin/zirenv}
[[ -x $zirenv ]] || { echo "no zirenv at $zirenv" >&2; exit 2; }

root=$(mktemp -d)
# A symlinked spelling of the same tree. zirenv sees the physical path from
# getcwd, so an allow through this link has to resolve to the same rc as the
# hook does; macOS gets the same test from /var being a link to /private/var.
link=$(mktemp -d)
rmdir "$link"
ln -s "$root" "$link"
trap 'rm -rf "$root" "$link"' EXIT
mkdir -p "$root/proj/sub" "$root/home" "$root/cfg" "$root/gated" "$root/noallow"
printf '[whitelist]\nprefix = ["/"]\n' >"$root/cfg/direnv.toml"
printf '[global]\n' >"$root/noallow/direnv.toml"
printf 'export GATED=1\n' >"$root/gated/.envrc"
printf 'watch_file extra.txt\nexport FOO=bar\n' >"$root/proj/.envrc"
touch "$root/proj/extra.txt"

cat >"$root/run" <<'SCRIPT'
set -u
Z=$1
root=$2
name=$3
link=$4
fails=0

check() { # <label> <expected exit> <command...>
  local label=$1 want=$2
  shift 2
  "$@"
  local got=$?
  if [[ $got == "$want" ]]; then
    echo "ok   $name $label"
  else
    echo "FAIL $name $label: want $want, got $got"
    fails=$((fails + 1))
  fi
}

# A HOME and config of its own: the developer's direnv.toml must not decide
# whether this fixture is allowed to load.
activate() {
  eval "$(env -i HOME="$root/home" PATH="$PATH" TERM=dumb DIRENV_CONFIG="$root/cfg" \
    "$Z" export "$name" 2>/dev/null)"
}

# The gated fixture has no whitelist, so its rc loads only after `allow`.
gated() {
  env -i HOME="$root/home" PATH="$PATH" TERM=dumb DIRENV_CONFIG="$root/noallow" "$Z" "$@"
}

eval "$("$Z" hook "$name")"
cd "$root/proj" || exit 1
activate
check "in the rc directory" 1 __direnv_stale
cd sub || exit 1
check "after cd, before verifying" 0 __direnv_stale
activate
check "after verifying a subdirectory" 1 __direnv_stale
# A real edit happens later than the activation. Without the gap the mtimes can
# land in the same granularity tick and `-nt` sees no change.
sleep 0.02
touch "$root/proj/extra.txt"
check "after a watched file changes" 0 __direnv_stale
activate
mkdir -p deep && cd deep || exit 1
activate
printf 'export NEARER=1\n' >.envrc
check "after a nearer .envrc appears" 0 __direnv_stale
rm .envrc
activate
rm "$root/proj/extra.txt"
check "after a watched file is deleted" 0 __direnv_stale

# Editing an rc blocks it until it is approved. The approval is a file, and
# creating it has to make the prompt stale with no process, the way direnv's
# own watch list covers its allow file. Everything here goes through the
# symlinked path, while the hook reaches the rc through getcwd.
gated allow "$link/gated/.envrc"
cd "$link/gated" || exit 1
activate_gated() {
  eval "$(gated export "$name" 2>/dev/null)"
}
activate_gated
check "gated, allowed" 1 __direnv_stale
sleep 0.02
printf 'export GATED=2\n' >"$link/gated/.envrc"
check "after editing the rc" 0 __direnv_stale
activate_gated
check "blocked rc stays quiet" 1 __direnv_stale
sleep 0.02
gated allow "$link/gated/.envrc"
check "after allow" 0 __direnv_stale
exit "$fails"
SCRIPT

status=0
for sh in bash zsh; do
  if ! command -v "$sh" >/dev/null; then
    echo "skip $sh: not installed"
    continue
  fi
  "$sh" "$root/run" "$zirenv" "$root" "$sh" "$link" || status=1
done
exit "$status"
