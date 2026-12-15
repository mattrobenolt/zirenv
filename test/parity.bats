#!/usr/bin/env bats
# Compares zirenv against the direnv it replaces. Each test builds a fixture,
# exports it with both binaries from the same clean environment, evaluates the
# output in a fresh zsh, and compares the environments after dropping the
# DIRENV_* bookkeeping, which is allowed to differ.

bats_require_minimum_version 1.5.0

load helper

setup() {
  home=$BATS_TEST_TMPDIR/home
  new_home "$home"
}

@test "plain export" {
  dir=$BATS_TEST_TMPDIR/plain
  mkdir -p "$dir"
  printf 'export FOO=bar\n' >"$dir/.envrc"
  compare_envs "$dir" "$home"
}

@test "PATH_add" {
  dir=$BATS_TEST_TMPDIR/path
  mkdir -p "$dir/bin"
  printf 'PATH_add bin\nexport OTHER=1\n' >"$dir/.envrc"
  compare_envs "$dir" "$home"
}

@test "quoting hazards" {
  dir=$BATS_TEST_TMPDIR/weird
  mkdir -p "$dir"
  cat >"$dir/.envrc" <<'ENVRC'
export SPACE='a b'
export QUOTE="it's \"quoted\""
export NEWLINE=$'one\ntwo'
export BACKSLASH='c:\path\to'
export DOLLAR='$HOME is not expanded'
export UTF8='héllo'
export EMPTY=
export TABS=$'a\tb'
ENVRC
  compare_envs "$dir" "$home"
}

@test "unset an inherited variable" {
  dir=$BATS_TEST_TMPDIR/remove
  mkdir -p "$dir"
  printf 'unset REMOVE_ME\n' >"$dir/.envrc"
  compare_envs "$dir" "$home" REMOVE_ME=here
}

@test "fifty variables" {
  dir=$BATS_TEST_TMPDIR/many
  mkdir -p "$dir"
  for i in $(seq 1 50); do printf 'export MANY_%d=value_%d\n' "$i" "$i"; done >"$dir/.envrc"
  compare_envs "$dir" "$home"
}

@test "source_env" {
  dir=$BATS_TEST_TMPDIR/nested/sub
  mkdir -p "$dir"
  printf 'export NESTED=1\nexport NESTED_PATH=$PWD\n' >"$BATS_TEST_TMPDIR/nested/common.envrc"
  printf 'source_env ../common.envrc\nexport SUB=2\n' >"$dir/.envrc"
  compare_envs "$dir" "$home"
}

@test "a blocked rc records the directory and unloads cleanly" {
  dir=$BATS_TEST_TMPDIR/blocked
  mkdir -p "$dir"
  printf 'export BLOCKED=1\n' >"$dir/.envrc"
  # No direnv.toml under this config directory, so nothing is allowed.
  compare_envs "$dir" "$home" DIRENV_CONFIG="$home/nocfg"
}

@test "leaving a directory restores the base environment" {
  dir=$BATS_TEST_TMPDIR/plain
  mkdir -p "$dir"
  printf 'export FOO=bar\n' >"$dir/.envrc"
  theirs=$(leaving_result "$DIRENV" "$dir" "$home")
  ours=$(leaving_result "$ZIRENV" "$dir" "$home")
  if [[ $theirs != "$ours" ]]; then
    printf '%s\n' "$theirs" >"$BATS_TEST_TMPDIR/direnv.env"
    printf '%s\n' "$ours" >"$BATS_TEST_TMPDIR/zirenv.env"
    diff -u "$BATS_TEST_TMPDIR/direnv.env" "$BATS_TEST_TMPDIR/zirenv.env" >&2
    return 1
  fi
}

# direnv accepts three long flags with one dash, and strips a leading dash from
# the shell name because `$0` is `-zsh` in a login shell. A parser that
# classifies tokens before the command reads them gets both wrong.
check_forms() {
  local dir=$BATS_TEST_TMPDIR/proj
  mkdir -p "$dir"
  printf 'export FOO=bar\n' >"$dir/.envrc"
  ( cd "$dir" && clean "$home" "$DIRENV" "$@" >/dev/null 2>&1 )
  theirs=$?
  ( cd "$dir" && clean "$home" "$ZIRENV" "$@" >/dev/null 2>&1 )
  ours=$?
  if [[ $theirs != "$ours" ]]; then
    echo "direnv exits $theirs, zirenv exits $ours" >&2
    return 1
  fi
}

@test "cli: status -json" {
  check_forms status -json
}

@test "cli: status --json" {
  check_forms status --json
}

@test "cli: log -status" {
  check_forms log -status message
}

@test "cli: log --error" {
  check_forms log --error message
}

@test "cli: watch-print --null" {
  check_forms watch-print --null
}

@test "cli: hook -zsh" {
  check_forms hook -zsh
}

@test "cli: export -zsh" {
  check_forms export -zsh
}

@test "cli: version" {
  check_forms version
}

@test "cli: --version" {
  check_forms --version
}

@test "warn_timeout speaks while a slow envrc runs" {
  dir=$BATS_TEST_TMPDIR/slow
  mkdir -p "$dir"
  printf 'sleep 0.5\n' >"$dir/.envrc"
  ( cd "$dir" && clean "$home" "$ZIRENV" allow ) >/dev/null 2>&1
  run env -i HOME="$home" PATH="$base_path" TERM=dumb DIRENV_WARN_TIMEOUT=200ms \
    bash -c "cd '$dir' && '$ZIRENV' export bash 2>&1 >/dev/null"
  [ "$status" -eq 0 ]
  [[ $output == *"is taking a while to execute"* ]]
}

@test "the log lines match direnv's" {
  dir=$BATS_TEST_TMPDIR/logs
  mkdir -p "$dir"
  printf 'export ADDED=1\nunset GONE\n' >"$dir/.envrc"
  theirs=$( ( cd "$dir" && clean "$home" OLDVAR=x "$DIRENV" export bash 2>&1 >/dev/null ) )
  ours=$( ( cd "$dir" && clean "$home" OLDVAR=x "$ZIRENV" export bash 2>&1 >/dev/null ) )
  if [[ $theirs != "$ours" ]]; then
    printf 'direnv: %s\nzirenv: %s\n' "$theirs" "$ours" >&2
    return 1
  fi
}

@test "hide_env_diff keeps the loading line and drops the summary" {
  dir=$BATS_TEST_TMPDIR/quiet
  mkdir -p "$dir"
  printf 'export QUIET=1\n' >"$dir/.envrc"
  printf '[global]\nhide_env_diff = true\n[whitelist]\nprefix = ["/"]\n' \
    >"$home/.config/direnv/direnv.toml"
  run env -i HOME="$home" PATH="$base_path" TERM=dumb \
    bash -c "cd '$dir' && '$ZIRENV' export bash 2>&1 >/dev/null"
  [ "$status" -eq 0 ]
  [[ $output == *"loading"* ]]
  [[ $output != *"export +"* ]]
}

@test "fish keeps the same environment direnv gives it" {
  [[ -n $FISH ]] || skip "fish is not installed"
  dir=$BATS_TEST_TMPDIR/fish
  mkdir -p "$dir/bin"
  cat >"$dir/.envrc" <<'ENVRC'
export SPACE='a b'
export QUOTE="it's \"quoted\""
export NEWLINE=$'one\ntwo'
export TAB=$'a\tb'
export BACKSLASH='c:\path'
export UTF8='héllo'
export EMPTY=
PATH_add bin
ENVRC
  theirs=$(result_fish "$DIRENV" "$dir" "$home" GONE=x)
  ours=$(result_fish "$ZIRENV" "$dir" "$home" GONE=x)
  if [[ $theirs != "$ours" ]]; then
    printf '%s\n' "$theirs" >"$BATS_TEST_TMPDIR/direnv.fish.env"
    printf '%s\n' "$ours" >"$BATS_TEST_TMPDIR/zirenv.fish.env"
    printf 'fish environments differ\n' >&2
    diff -u "$BATS_TEST_TMPDIR/direnv.fish.env" "$BATS_TEST_TMPDIR/zirenv.fish.env" >&2 || true
    return 1
  fi
}

@test "the fish hook loads on cd, stays quiet, and notices a touch" {
  [[ -n $FISH ]] || skip "fish is not installed"
  dir=$BATS_TEST_TMPDIR/fish-hook
  mkdir -p "$dir"
  printf 'export FISHY=1\n' >"$dir/.envrc"
  "$ZIRENV" hook fish >"$BATS_TEST_TMPDIR/hook.fish"
  cat >"$BATS_TEST_TMPDIR/drive.fish" <<EOF
source '$BATS_TEST_TMPDIR/hook.fish'
__direnv_stale; echo "fresh=\$status"
cd '$dir'
__direnv_stale; echo "loaded=\$status"
echo "fishy=\$FISHY"
sleep 0.01
touch '$dir/.envrc'
__direnv_stale; echo "touched=\$status"
__direnv_hook
__direnv_stale; echo "again=\$status"
EOF
  run env -i HOME="$home" PATH="$base_path" TERM=dumb "$FISH" "$BATS_TEST_TMPDIR/drive.fish"
  [ "$status" -eq 0 ]
  [[ $output == *"fresh=0"* ]]
  [[ $output == *"loaded=1"* ]]
  [[ $output == *"fishy=1"* ]]
  [[ $output == *"touched=0"* ]]
  [[ $output == *"again=1"* ]]
}

@test "prune drops the approval for a required file that changed" {
  dir=$BATS_TEST_TMPDIR/required
  mkdir -p "$dir"
  printf 'require_allowed data.txt\n' >"$dir/.envrc"
  printf 'one\n' >"$dir/data.txt"
  base=$home/.local/share/direnv/allowed-required

  ( cd "$dir" && clean "$home" DIRENV_REQUIRED=data.txt "$ZIRENV" allow ) >/dev/null 2>&1
  [[ $(find "$base" -type f | wc -l) -eq 1 ]]

  printf 'two\n' >"$dir/data.txt"
  ( cd "$dir" && clean "$home" DIRENV_REQUIRED=data.txt "$ZIRENV" allow ) >/dev/null 2>&1
  [[ $(find "$base" -type f | wc -l) -eq 2 ]]

  ( cd "$dir" && clean "$home" "$ZIRENV" prune ) >/dev/null 2>&1
  [[ $(find "$base" -type f | wc -l) -eq 1 ]]
}

@test "status --json matches direnv's bytes" {
  dir=$BATS_TEST_TMPDIR/status
  mkdir -p "$dir"
  printf 'export STATUS=1\n' >"$dir/.envrc"

  status_json() {
    local binary=$1
    ( cd "$dir" && clean "$home" bash -c \
      "eval \"\$('$binary' export bash 2>/dev/null)\"; '$binary' status --json" ) |
      sed "s|$binary|SELF|g"
  }

  theirs=$(status_json "$DIRENV")
  ours=$(status_json "$ZIRENV")
  if [[ $theirs != "$ours" ]]; then
    printf 'direnv:\n%s\nzirenv:\n%s\n' "$theirs" "$ours" >&2
    return 1
  fi

  # A deleted rc is `null`, not an error: editors ask on every open.
  stale_json() {
    local binary=$1
    ( cd "$dir" && clean "$home" DIRENV_FILE=/nope/.envrc "$binary" status --json ) |
      sed "s|$binary|SELF|g"
  }
  theirs=$(stale_json "$DIRENV")
  ours=$(stale_json "$ZIRENV")
  if [[ $theirs != "$ours" ]]; then
    printf 'direnv:\n%s\nzirenv:\n%s\n' "$theirs" "$ours" >&2
    return 1
  fi
}

@test "DIRENV_DIFF interoperates with direnv" {
  dir=$BATS_TEST_TMPDIR/gzenv
  mkdir -p "$dir"
  printf 'export FOO=bar\n' >"$dir/.envrc"

  # zirenv activates the shell; upstream direnv has to decode zirenv's
  # DIRENV_DIFF before it can revert and run the command.
  cat >"$BATS_TEST_TMPDIR/run-direnv.sh" <<EOF
  eval "\$('$ZIRENV' export bash 2>/dev/null)"
  exec '$DIRENV' exec . sh -c 'printf "FOO=%s" "\$FOO"'
EOF
  run bash -c "cd '$dir' && env -i HOME='$home' PATH='$base_path' TERM=dumb bash '$BATS_TEST_TMPDIR/run-direnv.sh'"
  [ "$status" -eq 0 ]
  [[ $output == *"FOO=bar"* ]]

  # zirenv has to decode direnv's DIRENV_DIFF the same way.
  cat >"$BATS_TEST_TMPDIR/run-direnv-export.sh" <<EOF
  eval "\$('$DIRENV' export bash 2>/dev/null)"
  printf '%s' "\$DIRENV_DIFF"
EOF
  diff=$(
    cd "$dir" && env -i HOME="$home" PATH="$base_path" TERM=dumb \
      bash "$BATS_TEST_TMPDIR/run-direnv-export.sh"
  )
  run "$ZIRENV" show-dump "$diff"
  [ "$status" -eq 0 ]
  [[ $output == *"FOO (added)"* ]]
}

@test "dotenv parses the way direnv does" {
  dir=$BATS_TEST_TMPDIR/dotenv
  mkdir -p "$dir"
  cat >"$dir/.env" <<'ENV'
# comment
export PLAIN=value
SPACED = value
SINGLE='a b # c'
DOUBLE="line\nbreak and \"quotes\""
EXPANDED=$PLAIN-${PLAIN}
FALLBACK=${MISSING:-fallback}
PWD_FILE=${PWD}/x
ESCAPED="cost \$5"
DUP=one
DUP=two
DOTTED.KEY=v
HASH=b#c
COMMENTED=value # trailing
MULTI="one
two"
ENV

  dotenv_env() {
    local binary=$1
    ( cd "$dir" && clean "$home" bash -c \
      "eval \"\$('$binary' dotenv bash .env)\"; env" ) |
      grep -v -E '^(_=|SHLVL=|PWD=|OLDPWD=|DIRENV_)=' | grep -v '^$' | sort
  }

  theirs=$(dotenv_env "$DIRENV")
  ours=$(dotenv_env "$ZIRENV")
  if [[ $theirs != "$ours" ]]; then
    diff -u <(printf '%s\n' "$theirs") <(printf '%s\n' "$ours") >&2 || true
    return 1
  fi
}
