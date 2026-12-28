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
  local theirs ours
  theirs=0
  ( cd "$dir" && clean "$home" "$DIRENV" "$@" >/dev/null 2>&1 ) || theirs=$?
  ours=0
  ( cd "$dir" && clean "$home" "$ZIRENV" "$@" >/dev/null 2>&1 ) || ours=$?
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

@test "cli: leading-dash targets for the new shells" {
  for shell in pwsh tcsh elvish murex vim gha systemd; do
    check_forms export "-$shell"
  done
  for shell in pwsh tcsh elvish murex; do
    check_forms hook "-$shell"
  done
}

@test "cli: hook rejects export-only targets" {
  for shell in vim gha systemd; do
    check_forms hook "$shell"
  done
}

@test "cli: version" {
  check_forms version
}

@test "cli: --version" {
  check_forms --version
}

@test "cli: help SHOW_PRIVATE" {
  check_forms help SHOW_PRIVATE
}

@test "help matches direnv's command list" {
  normalize_help() {
    sed -E \
      -e '1s/^direnv v.*$/BANNER/' \
      -e 's/^(  Supported SHELL values are: \[).*(\])$/\1SHELLS\2/'
  }
  theirs=$( ( cd "$BATS_TEST_TMPDIR" && clean "$home" "$DIRENV" help ) | normalize_help )
  ours=$( ( cd "$BATS_TEST_TMPDIR" && clean "$home" "$ZIRENV" help ) | normalize_help )
  if [[ $theirs != "$ours" ]]; then
    printf 'direnv:\n%s\nzirenv:\n%s\n' "$theirs" "$ours" >&2
    return 1
  fi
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

@test "allow through a symlink names the same entry as direnv" {
  real=$BATS_TEST_TMPDIR/symlink-real
  link=$BATS_TEST_TMPDIR/symlink-link
  mkdir -p "$real"
  ln -s "$real" "$link"
  printf 'export SYMLINKED=1\n' >"$real/.envrc"

  direnv_home=$BATS_TEST_TMPDIR/symlink-direnv-home
  zirenv_home=$BATS_TEST_TMPDIR/symlink-zirenv-home
  new_home "$direnv_home"
  new_home "$zirenv_home"

  (cd "$link" && clean "$direnv_home" "$DIRENV" allow "$link/.envrc") >/dev/null 2>&1
  (cd "$link" && clean "$zirenv_home" "$ZIRENV" allow "$link/.envrc") >/dev/null 2>&1

  theirs=$(ls "$direnv_home/.local/share/direnv/allow")
  ours=$(ls "$zirenv_home/.local/share/direnv/allow")
  [ -n "$theirs" ]
  [ "$theirs" = "$ours" ]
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

@test "a zirenv-loaded shell unloads with direnv and vice versa" {
  dir=$BATS_TEST_TMPDIR/interop
  empty=$BATS_TEST_TMPDIR/empty
  mkdir -p "$dir" "$empty"
  printf 'export FOO=bar\n' >"$dir/.envrc"

  cat >"$BATS_TEST_TMPDIR/unload.sh" <<'EOF'
set -u
eval "$("$LOAD" export bash 2>/dev/null)"
printf 'loaded=%s\n' "$FOO"
cd "$EMPTY"
eval "$("$UNLOAD" export bash 2>/dev/null)"
printf 'unloaded=%s\n' "${FOO-unset}"
EOF

  # zirenv activates; upstream direnv has to decode zirenv's DIRENV_DIFF to
  # revert it when leaving.
  run bash -c "cd '$dir' && env -i HOME='$home' PATH='$base_path' TERM=dumb \
    LOAD='$ZIRENV' UNLOAD='$DIRENV' EMPTY='$empty' \
    bash '$BATS_TEST_TMPDIR/unload.sh'"
  [ "$status" -eq 0 ]
  [[ $output == *"loaded=bar"* ]]
  [[ $output == *"unloaded=unset"* ]]

  # The reverse: direnv activates, zirenv decodes direnv's DIRENV_DIFF.
  run bash -c "cd '$dir' && env -i HOME='$home' PATH='$base_path' TERM=dumb \
    LOAD='$DIRENV' UNLOAD='$ZIRENV' EMPTY='$empty' \
    bash '$BATS_TEST_TMPDIR/unload.sh'"
  [ "$status" -eq 0 ]
  [[ $output == *"loaded=bar"* ]]
  [[ $output == *"unloaded=unset"* ]]
}

@test "DIRENV_DIFF is padded gzenv and decodes direnv's" {
  dir=$BATS_TEST_TMPDIR/diff-format
  mkdir -p "$dir"
  printf 'export FOO=bar\n' >"$dir/.envrc"

  cat >"$BATS_TEST_TMPDIR/direnv-diff.sh" <<'EOF'
eval "$("$DIRENV" export bash 2>/dev/null)"
printf '%s' "$DIRENV_DIFF"
EOF
  run bash -c "cd '$dir' && env -i HOME='$home' PATH='$base_path' TERM=dumb \
    DIRENV='$DIRENV' bash '$BATS_TEST_TMPDIR/direnv-diff.sh'"
  [ "$status" -eq 0 ]
  diff=$output
  run "$ZIRENV" show-dump "$diff"
  [ "$status" -eq 0 ]
  [[ $output == *"FOO (added)"* ]]

  cat >"$BATS_TEST_TMPDIR/zirenv-diff.sh" <<'EOF'
eval "$("$ZIRENV" export bash 2>/dev/null)"
printf '%s' "$DIRENV_DIFF"
EOF
  diff=$(bash -c "cd '$dir' && env -i HOME='$home' PATH='$base_path' TERM=dumb \
    ZIRENV='$ZIRENV' bash '$BATS_TEST_TMPDIR/zirenv-diff.sh'")
  [[ $diff =~ ^[A-Za-z0-9_-]+=*$ ]]
  (( ${#diff} % 4 == 0 ))
}

@test "export gzenv matches direnv" {
  dir=$BATS_TEST_TMPDIR/gzenv-export
  mkdir -p "$dir"
  printf 'export FOO=bar\nunset GONE\n' >"$dir/.envrc"

  ( cd "$dir" && clean "$home" GONE=old "$ZIRENV" export gzenv 2>/dev/null ) \
    >"$BATS_TEST_TMPDIR/zirenv.gz"
  ( cd "$dir" && clean "$home" GONE=old "$DIRENV" export gzenv 2>/dev/null ) \
    >"$BATS_TEST_TMPDIR/direnv.gz"

  local ztext
  ztext=$(tr -d '\n' <"$BATS_TEST_TMPDIR/zirenv.gz")
  [[ $ztext =~ ^[A-Za-z0-9_-]+=*$ ]]
  (( ${#ztext} % 4 == 0 ))

  # direnv's own decoder reads both blobs. A JSON null decodes to an empty
  # value, the way Go's map[string]string unmarshal handles it.
  extract() {
    env -i HOME="$home" PATH="$base_path" TERM=dumb FOO=old GONE=old \
      "$DIRENV" apply_dump "$1" 2>/dev/null |
      grep -o -E 'export (FOO|GONE)=[^;]*;' | sort
  }
  theirs=$(extract "$BATS_TEST_TMPDIR/direnv.gz")
  ours=$(extract "$BATS_TEST_TMPDIR/zirenv.gz")
  if [[ $theirs != "$ours" ]]; then
    printf 'direnv:\n%s\nzirenv:\n%s\n' "$theirs" "$ours" >&2
    return 1
  fi
  [[ $theirs == *"export FOO=\$'bar';"* ]]
  [[ $theirs == *"export GONE='';"* ]]
}

@test "dump and apply_dump speak gzenv and shell formats" {
  dir=$BATS_TEST_TMPDIR/dumps
  mkdir -p "$dir"
  local expected="export DUMP_A=\$'one';export DUMP_B=\$'a b';"

  ( cd "$dir" && clean "$home" DUMP_A=one DUMP_B='a b' "$ZIRENV" dump ) \
    >"$BATS_TEST_TMPDIR/zirenv.gzenv"
  ( cd "$dir" && clean "$home" DUMP_A=one DUMP_B='a b' "$DIRENV" dump ) \
    >"$BATS_TEST_TMPDIR/direnv.gzenv"

  # zirenv's gzenv default is readable by direnv...
  out=$(env -i HOME="$home" PATH="$base_path" TERM=dumb \
    "$DIRENV" apply_dump "$BATS_TEST_TMPDIR/zirenv.gzenv" 2>/dev/null)
  [[ $out == *"export DUMP_A=\$'one';"* ]]
  [[ $out == *"export DUMP_B=\$'a b';"* ]]

  # ...and zirenv reads direnv's gzenv dump.
  out=$(env -i HOME="$home" PATH="$base_path" TERM=dumb \
    "$ZIRENV" apply_dump "$BATS_TEST_TMPDIR/direnv.gzenv")
  [[ $out == "$expected" ]]

  # zirenv writes direnv's shell dump formats; apply_dump reads each one back,
  # from either tool.
  for format in bash zsh fish json; do
    ( cd "$dir" && clean "$home" DUMP_A=one DUMP_B='a b' "$ZIRENV" dump "$format" ) \
      >"$BATS_TEST_TMPDIR/zirenv.$format"
    ( cd "$dir" && clean "$home" DUMP_A=one DUMP_B='a b' "$DIRENV" dump "$format" 2>/dev/null ) \
      >"$BATS_TEST_TMPDIR/direnv.$format"
    for file in "zirenv.$format" "direnv.$format"; do
      out=$(env -i HOME="$home" PATH="$base_path" TERM=dumb \
        "$ZIRENV" apply_dump "$BATS_TEST_TMPDIR/$file")
      [[ $out == "$expected" ]]
    done
  done
  diff -u "$BATS_TEST_TMPDIR/direnv.json" "$BATS_TEST_TMPDIR/zirenv.json"

  # The old zirenv declare -x dump still applies.
  cat >"$BATS_TEST_TMPDIR/legacy.dump" <<'EOF'
declare -x DUMP_A="one"
declare -x DUMP_B="a b"
EOF
  out=$(env -i HOME="$home" PATH="$base_path" TERM=dumb \
    "$ZIRENV" apply_dump "$BATS_TEST_TMPDIR/legacy.dump")
  [[ $out == *"export DUMP_A=\$'one';"* ]]
  [[ $out == *"export DUMP_B=\$'a b';"* ]]

  # FILE and DIRENV_DUMP_FILE_PATH choose where dump writes.
  ( cd "$dir" && clean "$home" DUMP_A=one \
    "$ZIRENV" dump gzenv "$BATS_TEST_TMPDIR/arg.dump" )
  out=$(env -i HOME="$home" PATH="$base_path" TERM=dumb \
    "$DIRENV" apply_dump "$BATS_TEST_TMPDIR/arg.dump" 2>/dev/null)
  [[ $out == *"export DUMP_A=\$'one';"* ]]

  ( cd "$dir" && clean "$home" DUMP_A=one \
    DIRENV_DUMP_FILE_PATH="$BATS_TEST_TMPDIR/env.dump" "$ZIRENV" dump )
  out=$(env -i HOME="$home" PATH="$base_path" TERM=dumb \
    "$DIRENV" apply_dump "$BATS_TEST_TMPDIR/env.dump" 2>/dev/null)
  [[ $out == *"export DUMP_A=\$'one';"* ]]

  # Garbage fails without touching the shell.
  printf 'not a dump' >"$BATS_TEST_TMPDIR/bad.dump"
  run env -i HOME="$home" PATH="$base_path" TERM=dumb \
    "$ZIRENV" apply_dump "$BATS_TEST_TMPDIR/bad.dump"
  [ "$status" -ne 0 ]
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

@test "pwsh keeps the same environment direnv gives it" {
  [[ -n $PWSH ]] || skip "pwsh is not installed"
  dir=$BATS_TEST_TMPDIR/pwsh
  write_shell_fixture "$dir"
  compare_env_output pwsh \
    "$(result_pwsh "$DIRENV" "$dir" "$home" GONE=x)" \
    "$(result_pwsh "$ZIRENV" "$dir" "$home" GONE=x)"
}

@test "tcsh keeps the same environment direnv gives it" {
  [[ -n $TCSH ]] || skip "tcsh is not installed"
  dir=$BATS_TEST_TMPDIR/tcsh
  write_shell_fixture "$dir"
  compare_env_output tcsh \
    "$(result_tcsh "$DIRENV" "$dir" "$home" GONE=x)" \
    "$(result_tcsh "$ZIRENV" "$dir" "$home" GONE=x)"
}

@test "elvish keeps the same environment direnv gives it" {
  [[ -n $ELVISH ]] || skip "elvish is not installed"
  dir=$BATS_TEST_TMPDIR/elvish
  write_shell_fixture "$dir"
  compare_env_output elvish \
    "$(result_elvish "$DIRENV" "$dir" "$home" GONE=x)" \
    "$(result_elvish "$ZIRENV" "$dir" "$home" GONE=x)"
}

@test "murex keeps the same environment direnv gives it" {
  [[ -n $MUREX ]] || skip "murex is not installed"
  dir=$BATS_TEST_TMPDIR/murex
  write_shell_fixture "$dir"
  compare_env_output murex \
    "$(result_murex "$DIRENV" "$dir" "$home" GONE=x)" \
    "$(result_murex "$ZIRENV" "$dir" "$home" GONE=x)"
}

@test "vim export matches direnv's rendered assignments" {
  dir=$BATS_TEST_TMPDIR/vim-render
  write_shell_fixture "$dir"
  compare_env_output vim \
    "$(rendered_vim "$DIRENV" "$dir" "$home" GONE=x)" \
    "$(rendered_vim "$ZIRENV" "$dir" "$home" GONE=x)"
}

@test "systemd export matches direnv's rendered environment" {
  dir=$BATS_TEST_TMPDIR/systemd-render
  write_shell_fixture "$dir"
  compare_env_output systemd \
    "$(rendered_systemd "$DIRENV" "$dir" "$home" GONE=x)" \
    "$(rendered_systemd "$ZIRENV" "$dir" "$home" GONE=x)"
}

@test "gha export parses to the variables direnv produces" {
  dir=$BATS_TEST_TMPDIR/gha-render
  write_shell_fixture "$dir"
  compare_env_output gha \
    "$(rendered_gha "$DIRENV" "$dir" "$home" GONE=x)" \
    "$(rendered_gha "$ZIRENV" "$dir" "$home" GONE=x)"
}

@test "the pwsh hook loads on cd, stays quiet, and notices a touch" {
  [[ -n $PWSH ]] || skip "pwsh is not installed"
  dir=$BATS_TEST_TMPDIR/pwsh-hook
  write_reloading_fixture "$dir"
  log=$BATS_TEST_TMPDIR/pwsh.log
  mkdir -p "$BATS_TEST_TMPDIR/pwsh-bin"
  cp "$ZIRENV" "$BATS_TEST_TMPDIR/pwsh-bin/zirenv"
  "$BATS_TEST_TMPDIR/pwsh-bin/zirenv" hook pwsh >"$BATS_TEST_TMPDIR/hook.ps1"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' \
    "$log" "$ZIRENV" >"$BATS_TEST_TMPDIR/pwsh-bin/zirenv"
  chmod +x "$BATS_TEST_TMPDIR/pwsh-bin/zirenv"
  cat >"$BATS_TEST_TMPDIR/drive.ps1" <<EOF
. '$BATS_TEST_TMPDIR/hook.ps1'
Set-Location '$dir'
\$null = prompt
Write-Output "loaded=\$env:COUNT foo=\$env:FOO"
\$null = prompt
Write-Output "repeat=\$env:COUNT"
Start-Sleep -Milliseconds 50
[System.IO.File]::SetLastWriteTimeUtc('$dir/extra.txt', [System.DateTime]::UtcNow)
\$null = prompt
Write-Output "touched=\$env:COUNT"
EOF
  run env -i HOME="$home" PATH="$base_path" TERM=dumb \
    "$PWSH" -NoProfile -NonInteractive -File "$BATS_TEST_TMPDIR/drive.ps1"
  [ "$status" -eq 0 ]
  [[ $output == *"loaded=1 foo=bar"* ]]
  [[ $output == *"repeat=1"* ]]
  [[ $output == *"touched=2"* ]]
  # Two prompt calls with nothing changed must not start zirenv.
  [ "$(wc -l <"$log")" -eq 2 ]
}

@test "the tcsh hook loads on cd, stays quiet, and notices a touch" {
  [[ -n $TCSH ]] || skip "tcsh is not installed"
  dir=$BATS_TEST_TMPDIR/tcsh-hook
  write_reloading_fixture "$dir"
  log=$BATS_TEST_TMPDIR/tcsh.log
  mkdir -p "$BATS_TEST_TMPDIR/tcsh-bin"
  cp "$ZIRENV" "$BATS_TEST_TMPDIR/tcsh-bin/zirenv"
  "$BATS_TEST_TMPDIR/tcsh-bin/zirenv" hook tcsh >"$BATS_TEST_TMPDIR/hook.tcsh"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' \
    "$log" "$ZIRENV" >"$BATS_TEST_TMPDIR/tcsh-bin/zirenv"
  chmod +x "$BATS_TEST_TMPDIR/tcsh-bin/zirenv"
  cat >"$BATS_TEST_TMPDIR/drive.tcsh" <<EOF
source '$BATS_TEST_TMPDIR/hook.tcsh'
cd '$dir'
eval precmd
echo "LOAD \$COUNT \$FOO"
eval precmd
echo "REPEAT \$COUNT"
# tcsh's -M inquiry has whole-second precision; wait for the next second.
sleep 1.1
touch '$dir/extra.txt'
eval precmd
echo "TOUCHED \$COUNT"
EOF
  run env -i HOME="$home" PATH="$base_path" TERM=dumb \
    "$TCSH" -f "$BATS_TEST_TMPDIR/drive.tcsh"
  [ "$status" -eq 0 ]
  [[ $output == *"LOAD 1 bar"* ]]
  [[ $output == *"REPEAT 1"* ]]
  [[ $output == *"TOUCHED 2"* ]]
  # Two prompt calls with nothing changed must not start zirenv.
  [ "$(wc -l <"$log")" -eq 2 ]
}

@test "the elvish hook loads on cd, stays quiet, and notices a touch" {
  [[ -n $ELVISH ]] || skip "elvish is not installed"
  dir=$BATS_TEST_TMPDIR/elvish-hook
  write_reloading_fixture "$dir"
  hook=$BATS_TEST_TMPDIR/hook.elv
  "$ZIRENV" hook elvish >"$hook"
  mkdir -p "$home/.local/share/elvish/lib"
  printf 'var before-readline = []\n' >"$home/.local/share/elvish/lib/edit.elv"
  cat >"$BATS_TEST_TMPDIR/drive.elv" <<EOF
use edit
eval (slurp < '$hook')
cd '$dir'
\$edit:before-readline[-1]
echo LOAD \$E:COUNT \$E:FOO
\$edit:before-readline[-1]
echo REPEAT \$E:COUNT
sleep 0.05
touch '$dir/extra.txt'
\$edit:before-readline[-1]
echo TOUCHED \$E:COUNT
EOF
  run env -i HOME="$home" PATH="$base_path" TERM=dumb \
    "$ELVISH" "$BATS_TEST_TMPDIR/drive.elv"
  [ "$status" -eq 0 ]
  [[ $output == *"LOAD 1 bar"* ]]
  [[ $output == *"REPEAT 1"* ]]
  [[ $output == *"TOUCHED 2"* ]]
}

@test "the murex hook loads on cd, stays quiet, and notices a touch" {
  [[ -n $MUREX ]] || skip "murex is not installed"
  dir=$BATS_TEST_TMPDIR/murex-hook
  write_reloading_fixture "$dir"
  hook=$BATS_TEST_TMPDIR/hook.mx
  drive=$BATS_TEST_TMPDIR/drive.mx
  "$ZIRENV" hook murex >"$hook"
  cp "$hook" "$drive"
  cat >>"$drive" <<EOF
cd '$dir'
__direnv_hook
out "LOAD \$COUNT \$FOO\n"
__direnv_hook
out "REPEAT \$COUNT\n"
sleep 0.05
touch '$dir/extra.txt'
__direnv_hook
out "TOUCHED \$COUNT\n"
EOF
  run env -i HOME="$home" PATH="$base_path" TERM=dumb \
    "$MUREX" "$drive"
  [ "$status" -eq 0 ]
  [[ $output == *"LOAD 1 bar"* ]]
  [[ $output == *"REPEAT 1"* ]]
  [[ $output == *"TOUCHED 2"* ]]
}
