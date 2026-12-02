#!/bin/bash
# hive_orphans_stop stops hive daemons left running outside any screen (2026-12-01): on a Mac, leftovers from screens quit before
# hive_screen_stop held the supervisors' pid locks, so the watchdog's restarts (also onto new hive code) exited every minute and the
# beacon went silent; two automergers ran per repo. Only leftovers go: a daemon in its screen, or one with a live parent, stays.
# Scoped to a marker (HIVE_ORPHAN_PAT) so the real hive on a dev machine is never touched.   bash tools/agents/tests/orphans-stop.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-orphans.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
command -v screen >/dev/null 2>&1 || { echo "orphans-stop: skipped (no screen)"; exit 0; }
case $(uname -s) in MINGW*|MSYS*|CYGWIN*) echo "orphans-stop: skipped (Windows)"; exit 0;; esac
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
export HIVE_ACCOUNT=bob; . "$AG/hive-env.sh" >/dev/null 2>&1
M=hos-marker-$$; tag=hos$$
export HIVE_ORPHAN_PAT="$M"
alive() { pgrep -f "$1" >/dev/null 2>&1 && echo alive || echo gone; }
waitfor() { local i; for i in $(seq 1 40); do [ "$(alive "$1")" = alive ] && return 0; sleep 0.1; done; return 1; }
pidof_m() { pgrep -f "$1" 2>/dev/null | head -n 1; }
trap 'screen -S ${tag} -X quit >/dev/null 2>&1; pkill -f "$M" 2>/dev/null; hive_test_cleanup' EXIT

# a leftover: a daemon tree whose starter exited (reparented, as a screen's window command is when the screen goes)
( bash -c "exec -a $M-root bash -c 'exec -a $M-kid sleep 300 & wait'" & ) ; waitfor "$M-kid"
# a leftover that ignores TERM
( bash -c "exec -a $M-stubborn bash -c 'trap \"\" TERM HUP; while :; do sleep 1; done'" & ) ; waitfor "$M-stubborn"
# a daemon in its screen: stays
screen -dmS $tag bash -c "exec -a $M-screened sleep 300"; waitfor "$M-screened"
# a daemon whose parent is alive (this test): stays
bash -c "exec -a $M-owned sleep 300" & owned=$!; waitfor "$M-owned"

# a leftover in a process group led by a live bystander outside its tree (as when planted from a shell): the bystander stays
perl -e 'setpgrp(0,0); if (fork == 0) { if (fork == 0) { exec {"sleep"} "'"$M"'-grouped", 300 } exit 0 } exec {"sleep"} "'"$M"'-bystander", 300' &
bystander=$!; waitfor "$M-grouped"; waitfor "$M-bystander"

reaper=$(ps -o ppid= -p "$(pidof_m "$M-root")" | tr -d ' ')
# the grouped leftover is reparented only once its perl parent exits: wait for that, so the scan sees it as a leftover (CI flake)
for i in $(seq 1 40); do [ "$(ps -o ppid= -p "$(pidof_m "$M-grouped")" | tr -d ' ')" = "$reaper" ] && break; sleep 0.1; done
out=$(HIVE_ORPHAN_PPIDS="$reaper" HIVE_SCREEN_STOP_SECS=1 hive_orphans_stop)
sleep 0.5
check "the leftover is stopped" "$(alive "$M-root")" gone
check "its child is stopped too" "$(alive "$M-kid")" gone
check "a leftover ignoring TERM is killed" "$(alive "$M-stubborn")" gone
check "a daemon in its screen stays" "$(alive "$M-screened")" alive
check "a daemon with a live parent stays" "$(alive "$M-owned")" alive
check "a leftover in a bystander's group is stopped" "$(alive "$M-grouped")" gone
check "the bystander leading that group stays" "$(alive "$M-bystander")" alive
check "each leftover is reported" "$(printf '%s\n' "$out" | grep -c "$M")" 3
out=$(HIVE_ORPHAN_PPIDS="$reaper" hive_orphans_stop)
check "nothing left: reports nothing" "$out" ""
kill "$owned" "$bystander" 2>/dev/null; wait 2>/dev/null
echo "orphans-stop: $pass passed, $fail failed"; [ "$fail" = 0 ]
