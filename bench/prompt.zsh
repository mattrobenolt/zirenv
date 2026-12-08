#!/usr/bin/env zsh
# What one prompt costs in each tool, timed with the shell's own clock.
#
#   bench/prompt.zsh <binary> <label> <fixture-dir> [count]
#
# zirenv's hook calls `__direnv_stale`, which compares `$PWD` and a few mtimes
# with builtins. direnv's hook forks its export on every prompt, so the same
# work is `direnv export zsh`. Neither is a single process in both cases, which
# is why this is not a hyperfine case.

emulate -L zsh
zmodload zsh/datetime

binary=$1
label=$2
fixture=$3
count=${4:-20000}

cd -- "$fixture" || exit 1

if [[ $label == zirenv ]]; then
  eval "$("$binary" hook zsh)"
fi
eval "$(env -u DIRENV_DIR -u DIRENV_DIFF -u DIRENV_WATCHES \
  -u DIRENV_FILE -u DIRENV_STAMP "$binary" export zsh 2>/dev/null)"

start=$EPOCHREALTIME
if [[ $label == zirenv ]]; then
  repeat $count { __direnv_stale }
else
  repeat $count { "$binary" export zsh >/dev/null 2>&1 }
fi
elapsed=$(( (EPOCHREALTIME - start) * 1000.0 ))

printf '  %-8s %8.4f ms/prompt  (%d prompts)\n' "$label" $(( elapsed / count )) "$count"
