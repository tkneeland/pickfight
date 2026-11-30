#!/bin/bash
# Offline test for #229: hive_pidlock records "<pid> <start stamp>", so a lock whose pid was recycled by an unrelated live
# process (a reboot restarts msys pids low) is stale, while a lock held by the real, same-start process still blocks. No network.
#   bash tools/agents/tests/pidlock.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-pidlock-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
mkdir -p "$T/state" "$T/home"
export HIVE_STATE_DIR=$T/state HOME=$T/home
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
L=$T/state/x.pid
# run <body>: a fresh bash with the lib loaded; prints the body's output
run() { HIVE_ACCOUNT=alice bash -c ". '$AG/hive-env.sh' >/dev/null 2>&1; $1"; }

sleep 60 & holder=$!; HIVE_TEST_PIDS="$HIVE_TEST_PIDS $holder"
stamp=$(run "hive_pid_stamp $holder")
check "stamp readable for a live pid" "$([ -n "$stamp" ] && echo yes || echo no)" yes

# a lock written by hive_pidlock names its pid and start stamp
rm -f "$L"; run "hive_pidlock '$L'; read -r p s < '$L'; [ -n \"\$p\" ] && echo ok \$([ \"\$s\" = \"\$(hive_pid_stamp \$\$)\" ] && echo stamped)" >"$T/o"
check "lock records pid and stamp" "$(cat "$T/o")" "ok stamped"

# the real holder (same pid, same start stamp) still blocks a second taker
echo "$holder $stamp" > "$L"
run "hive_pidlock '$L' && echo took || echo held" >"$T/o"
check "live holder with matching stamp blocks" "$(cat "$T/o")" held

# the recycled pid: a live process, but not the one that wrote the lock
echo "$holder Thu_Jan__1_00:00:00_1970" > "$L"
run "hive_pidlock '$L' && echo took || echo held" >"$T/o"
check "recycled pid (stamp mismatch) is taken over" "$(cat "$T/o")" took

# older format (pid alone) is still judged by the pid
echo "$holder" > "$L"
run "hive_pidlock '$L' && echo took || echo held" >"$T/o"
check "pid-only lock with a live pid blocks" "$(cat "$T/o")" held

# a dead pid is stale
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
echo "$holder $stamp" > "$L"
run "hive_pidlock '$L' && echo took || echo held" >"$T/o"
check "dead pid is taken over" "$(cat "$T/o")" took

# unlock removes only our own lock (stamped file)
run "hive_pidlock '$L'; hive_pidunlock '$L'; [ -e '$L' ] && echo kept || echo gone" >"$T/o"
check "unlock removes own stamped lock" "$(cat "$T/o")" gone
echo "1 xyz" > "$L"
run "hive_pidunlock '$L'; [ -e '$L' ] && echo kept || echo gone" >"$T/o"
check "unlock leaves another's lock" "$(cat "$T/o")" kept

# public helpers for the Windows keepalive (#228): one verified-owner check, and a batch form
mkdir -p "$T/locks"; sleep 60 & h2=$!; HIVE_TEST_PIDS="$HIVE_TEST_PIDS $h2"; st2=$(run "hive_pid_stamp $h2")
echo "$h2 $st2" > "$T/locks/supervise-a.pid"; echo "$h2" > "$T/locks/supervise-b.pid"
echo "$h2 Thu_Jan__1_00:00:00_1970" > "$T/locks/supervise-c.pid"; echo "99999999 x" > "$T/locks/supervise-d.pid"
echo junk > "$T/locks/supervise-e.pid"; echo "$h2" > "$T/locks/other.pid"
run "hive_pidlock_held '$T/locks/supervise-a.pid' && echo y || echo n" >"$T/o"; check "held: stamped live owner" "$(cat "$T/o")" y
run "hive_pidlock_held '$T/locks/supervise-b.pid' && echo y || echo n" >"$T/o"; check "held: bare-pid live (upgrade path)" "$(cat "$T/o")" y
run "hive_pidlock_held '$T/locks/supervise-c.pid' && echo y || echo n" >"$T/o"; check "held: recycled pid is not held" "$(cat "$T/o")" n
run "hive_pidlock_held '$T/locks/supervise-d.pid' && echo y || echo n" >"$T/o"; check "held: dead pid is not held" "$(cat "$T/o")" n
run "hive_pidlock_held '$T/locks/nope.pid' && echo y || echo n" >"$T/o"; check "held: missing file is not held" "$(cat "$T/o")" n
run "hive_pidlocks_held '$T/locks' 'supervise-*.pid' | tr '\\n' ' '" >"$T/o"; check "batch: lists only held supervise locks" "$(cat "$T/o")" "supervise-a.pid supervise-b.pid "
kill "$h2" 2>/dev/null

echo "pidlock: $pass passed, $fail failed"
rm -rf "$T"
[ "$fail" -eq 0 ]
