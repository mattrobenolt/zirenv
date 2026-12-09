# Shared setup for the bats files. `load helper` puts these in the test.

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
: "${ZIRENV:=$repo/zig-out/fast/bin/zirenv}"
: "${DIRENV:=$(command -v direnv)}"

# The fixtures run with an empty environment, so this is the PATH both tools
# see. NixOS keeps its system profile here; Ubuntu and macOS do not have it.
if [[ -d /run/current-system/sw/bin ]]; then
  base_path=/run/current-system/sw/bin:/usr/bin:/bin
else
  base_path=/usr/bin:/bin
fi

# A HOME whose direnv.toml whitelists everything, so a fixture actually loads.
new_home() {
  local home=$1
  mkdir -p "$home/.config/direnv"
  printf '[whitelist]\nprefix = ["/"]\n' >"$home/.config/direnv/direnv.toml"
}

clean() {
  local home=$1
  shift
  env -i HOME="$home" PATH="$base_path" TERM=dumb "$@"
}

# Fish lives in the devshell, not in the clean PATH the fixtures use, so the
# tests resolve it here and pass the absolute path through `env -i`.
FISH=$(command -v fish || true)

# The environment a shell ends up with after evaluating an export.
result() {
  local binary=$1 dir=$2 home=$3
  shift 3
  ( cd "$dir" && clean "$home" "$@" zsh -f -c '
      eval "$('"$binary"' export zsh 2>/dev/null)"
      setopt nonomatch
      unset -m "DIRENV_*"
      env' ) | grep -v -E '^(_=|SHLVL=|PWD=|OLDPWD=)' | sort
}

# The fish version of `result`: fish evaluates the export, then `env` prints
# what the shell kept.
result_fish() {
  local binary=$1 dir=$2 home=$3
  shift 3
  ( cd "$dir" && clean "$home" "$@" "$FISH" -c '
      '"$binary"' export fish 2>/dev/null | source
      env' ) | grep -v -E '^(_=|SHLVL=|PWD=|OLDPWD=|DIRENV_[A-Za-z_]*=)' | grep -v '^$' | sort
}

# Leaving a directory restores the environment the shell had before.
leaving_result() {
  local binary=$1 dir=$2 home=$3
  ( cd "$dir" && clean "$home" zsh -f -c '
      eval "$('"$binary"' export zsh 2>/dev/null)"
      cd '"$BATS_TEST_TMPDIR"'
      eval "$('"$binary"' export zsh 2>/dev/null)"
      setopt nonomatch
      unset -m "DIRENV_*"
      env' ) | grep -v -E '^(_=|SHLVL=|PWD=|OLDPWD=)' | sort
}

# Fails with a diff when the two tools disagree about what a fixture produces.
compare_envs() {
  local dir=$1 home=$2
  shift 2
  local theirs ours
  theirs=$(result "$DIRENV" "$dir" "$home" "$@")
  ours=$(result "$ZIRENV" "$dir" "$home" "$@")
  if [[ $theirs != "$ours" ]]; then
    printf '%s\n' "$theirs" >"$BATS_TEST_TMPDIR/direnv.env"
    printf '%s\n' "$ours" >"$BATS_TEST_TMPDIR/zirenv.env"
    diff -u "$BATS_TEST_TMPDIR/direnv.env" "$BATS_TEST_TMPDIR/zirenv.env" >&2
    return 1
  fi
}
