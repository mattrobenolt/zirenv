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

# The shells live in the devshell, not in the clean PATH the fixtures use, so
# the tests resolve them here and pass the absolute path through `env -i`.
FISH=$(command -v fish || true)
PWSH=$(command -v pwsh || true)
TCSH=$(command -v tcsh || true)
ELVISH=$(command -v elvish || true)
MUREX=$(command -v murex || true)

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
      env' ) | filter_env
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

# Drops the shell and zirenv bookkeeping `env` adds, and sorts what remains.
# A value with newlines in it prints as continuation lines, so a dropped name
# takes its value with it until the next `NAME=` line.
filter_env() {
  awk '
    /^[A-Za-z_][A-Za-z0-9_]*=/ {
      skip = ($0 ~ /^(_=|SHLVL=|PWD=|OLDPWD=|MUREX_PID=|DIRENV_[A-Za-z_]*=)/)
    }
    !skip && $0 != ""
  ' | LC_ALL=C sort
}

# The pwsh version of `result_fish`: apply the export the way the hook does
# and print the environment the shell gives its children.
result_pwsh() {
  local binary=$1 dir=$2 home=$3
  shift 3
  local script=$BATS_TEST_TMPDIR/eval.ps1
  cat >"$script" <<EOF
\$export = (& '$binary' export pwsh) -join [Environment]::NewLine
if (\$export) { Invoke-Expression -Command \$export }
env
EOF
  ( cd "$dir" && clean "$home" "$@" "$PWSH" -NoProfile -NonInteractive -File "$script" 2>/dev/null ) | filter_env
}

# The tcsh version of `result_fish`. The export is evaluated through a
# backtick substitution, exactly as the precmd alias does.
result_tcsh() {
  local binary=$1 dir=$2 home=$3
  shift 3
  local script=$BATS_TEST_TMPDIR/eval.tcsh
  printf 'eval `%s export tcsh`\nenv\n' "$binary" >"$script"
  ( cd "$dir" && clean "$home" "$@" "$TCSH" -f "$script" 2>/dev/null ) | filter_env
}

# The elvish version of `result_fish`: the same JSON map loop the hook runs.
result_elvish() {
  local binary=$1 dir=$2 home=$3
  shift 3
  local script=$BATS_TEST_TMPDIR/eval.elv
  cat >"$script" <<EOF
var m = [('$binary' export elvish | from-json)]
if (> (count \$m) 0) {
  set m = (all \$m)
  keys \$m | each { |k|
    if \$m[\$k] {
      set-env \$k \$m[\$k]
    } else {
      unset-env \$k
    }
  }
}
env
EOF
  ( cd "$dir" && clean "$home" "$@" "$ELVISH" "$script" 2>/dev/null ) | filter_env
}

# The murex version of `result_fish`.
result_murex() {
  local binary=$1 dir=$2 home=$3
  shift 3
  local script=$BATS_TEST_TMPDIR/eval.mx
  cat >"$script" <<EOF
'$binary' export murex -> set exports
if { \$exports != "" } {
  \$exports -> :json: formap key value {
    if { is-null value } then {
      !export "\$key"
    } else {
      \$value -> export "\$key"
    }
  }
}
env
EOF
  ( cd "$dir" && clean "$home" "$@" "$MUREX" "$script" 2>/dev/null ) | filter_env
}

# Non-interactive formats agree with direnv per entry. direnv emits its map in
# random order, so each formatter is parsed into one sorted line per variable.
rendered_vim() {
  local binary=$1 dir=$2 home=$3
  shift 3
  ( cd "$dir" && clean "$home" "$@" "$binary" export vim 2>/dev/null ) |
    grep -v "^call setenv('DIRENV_" | LC_ALL=C sort
}

rendered_systemd() {
  local binary=$1 dir=$2 home=$3
  shift 3
  ( cd "$dir" && clean "$home" "$@" "$binary" export systemd 2>/dev/null ) | awk '
    function emit() {
      if (key == "") return
      if (key ~ /^DIRENV_/) { key = ""; val = ""; return }
      s = val
      gsub(/\\/, "\\\\", s)
      gsub(/\n/, "\\n", s)
      print key "=" s
      key = ""; val = ""
    }
    /^[A-Za-z_][A-Za-z0-9_]*=/ {
      emit()
      p = index($0, "=")
      key = substr($0, 1, p - 1)
      val = substr($0, p + 1)
      next
    }
    { val = val "\n" $0 }
    END { emit() }
  ' | LC_ALL=C sort
}

rendered_gha() {
  local binary=$1 dir=$2 home=$3
  shift 3
  ( cd "$dir" && clean "$home" "$@" "$binary" export gha 2>/dev/null ) | awk '
    function emit() {
      if (key == "") return
      if (key ~ /^DIRENV_/) { key = ""; val = ""; inblock = 0; return }
      s = val
      gsub(/\\/, "\\\\", s)
      gsub(/\n/, "\\n", s)
      print key "=" s
      key = ""; val = ""; inblock = 0
    }
    !inblock && /^[A-Za-z_][A-Za-z0-9_]*<<ghadelimiter_[0-9a-f]+$/ {
      p = index($0, "<<")
      key = substr($0, 1, p - 1)
      delim = substr($0, p + 2)
      val = ""
      inblock = 1
      next
    }
    inblock {
      if ($0 == delim) { emit(); next }
      val = (val == "" ? "" : val "\n") $0
      next
    }
    END { emit() }
  ' | LC_ALL=C sort
}

compare_env_output() {
  local tag=$1 theirs=$2 ours=$3
  [[ $theirs == "$ours" ]] && return 0
  printf '%s\n' "$theirs" >"$BATS_TEST_TMPDIR/direnv.$tag.env"
  printf '%s\n' "$ours" >"$BATS_TEST_TMPDIR/zirenv.$tag.env"
  printf '%s output differs\n' "$tag" >&2
  diff -u "$BATS_TEST_TMPDIR/direnv.$tag.env" "$BATS_TEST_TMPDIR/zirenv.$tag.env" >&2 || true
  return 1
}

# Values exercising the quoting and escaping rules of every formatter.
write_shell_fixture() {
  local dir=$1
  mkdir -p "$dir"
  cat >"$dir/.envrc" <<'ENVRC'
export SPACE='a b'
export QUOTE="it's \"quoted\""
export NEWLINE=$'one\ntwo'
export TAB=$'a\tb'
export BACKSLASH='c:\path'
export UTF8='héllo'
export HTML='<tag>&"'
export EMPTY=
export ENC_SQ="'quoted'"
export ENC_DQ='"quoted"'
unset GONE
ENVRC
}

# The rc increments a counter so a reload is observable even when the
# environment it exports does not change.
write_reloading_fixture() {
  local dir=$1
  mkdir -p "$dir"
  cat >"$dir/.envrc" <<'ENVRC'
watch_file extra.txt
c=$(cat count 2>/dev/null || echo 0)
c=$((c+1))
echo "$c" > count
export COUNT=$c
export FOO=bar
ENVRC
  touch "$dir/extra.txt"
}
