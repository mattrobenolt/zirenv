#!/usr/bin/env zsh
# What one prompt costs in each tool, timed with the shell's own clock.
#
#   bench/prompt.zsh <binary> <label> <fixture-dir> [target-ms]
#
# zirenv's hook calls `__direnv_stale`, which compares `$PWD` and a few mtimes
# with builtins. direnv's hook forks its export on every prompt, so the same
# work is `direnv export zsh`. Neither is a single process in both cases, which
# is why this is not a hyperfine case.
#
# The iteration count is chosen from a short probe so the loop costs the same
# wall time on every machine. A fixed count made the direnv side take half a
# minute on a laptop.

emulate -L zsh
zmodload zsh/datetime

binary=${1:A}
label=$2
fixture=${3:A}

# A missing binary would otherwise measure a failed exec and print a plausible
# number. This checks our own argument, not the environment.
[[ -x $binary ]] || { print -u2 "not executable: $binary"; exit 2; }
target_ms=$(( ${4:-200} ))

cd -- "$fixture" || exit 1

if [[ $label == zirenv ]]; then
  eval "$("$binary" hook zsh)"
fi
eval "$(env -u DIRENV_DIR -u DIRENV_DIFF -u DIRENV_WATCHES \
  -u DIRENV_FILE -u DIRENV_STAMP "$binary" export zsh 2>/dev/null)"

# The loop body is the work itself, not a call to a dispatcher: at 19 µs per
# iteration a function call and a branch are a measurable share of the answer.
if [[ $label == zirenv ]]; then
  measure() {
    local n=$1 start=$EPOCHREALTIME
    repeat $n { __direnv_stale }
    REPLY=$(( (EPOCHREALTIME - start) * 1000.0 ))
  }
else
  measure() {
    local n=$1 start=$EPOCHREALTIME
    repeat $n { "$binary" export zsh >/dev/null 2>&1 }
    REPLY=$(( (EPOCHREALTIME - start) * 1000.0 ))
  }
fi

# A probe that grows until it is long enough to trust, then a count that spends
# the time budget. The first probe is short so a slow tool does not pay much for
# it; a tool measured in microseconds needs a few rounds before the estimate is
# worth anything.
probe=25
while true; do
  measure $probe
  probe_ms=$REPLY
  (( probe_ms >= 5.0 || probe >= 200000 )) && break
  probe=$(( probe * 10 ))
done
per=$(( probe_ms / probe ))
(( per < 0.0001 )) && per=0.0001

count=$(( target_ms / per ))
(( count < 100 )) && count=100
(( count > 200000 )) && count=200000

measure $count
elapsed=$REPLY

printf '  %-8s %8.4f ms/prompt  (%d prompts)\n' "$label" $(( elapsed / count )) "$count"
