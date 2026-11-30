#!/bin/bash
# Regression test for claude-hive #216 (red-team #191): the pace floor reads ready-stack.txt, which only an interactive status line
# refreshed, so a headless-only machine (no statusline.sh ever) saw ready = 0 and `hive-pace.sh need 0` started no worker even with
# ready tickets in the stack. Now hive-ready-refresh.sh refreshes it, run by `need` itself (when stale) and by the beacon tick,
# bounded by a TTL and a try stamp. hive-stack.sh is a stub (no network); no statusline.sh and no status-cache.txt anywhere.
#   bash tools/agents/tests/pace-ready-headless.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-readyhl-test.XXXXXX") || exit 1; trap 'rm -rf "$T"' EXIT
hive_fixture "$T" || exit 1
mkdir -p "$T/bin" "$T/state"
hive_noop_stub "$T/bin" gh curl
# the stack stub: counts its calls, prints HIVE_TEST_READY ("<repo> <n>"), nothing when unset (a GitHub blip)
printf '%s\n' '#!/bin/bash' 'echo "stack $*" >> "$HIVE_TEST_LOG"; [ -n "${HIVE_TEST_READY:-}" ] && echo "$HIVE_TEST_READY"; exit 0' > "$AG/hive-stack.sh"
git init -q "$T/repo"
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state REPO_PATH=$T/repo HIVE_ACCOUNT=alice WATCH_PEERS=bob HIVE_TEST_LOG=$T/calls.log
S=$T/state; RS=$S/ready-stack.txt
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
stackcalls() { grep -c '^stack ready' "$T/calls.log" 2>/dev/null; true; }
first() { sed -n 1p "$RS" 2>/dev/null | cut -d' ' -f2; }
now=$(date -u +%s)
# a fresh snapshot, 5h window half gone at 50% and a quiet week: the floor of one applies in any state
printf '{"rate_limits":{"five_hour":{"used_percentage":50,"resets_at":%s},"seven_day":{"used_percentage":10,"resets_at":%s}}}' $((now + 9000)) $((now + 500000)) > "$S/usage-snapshot.json"
reset() { rm -f "$RS" "$RS.try" "$S/status-cache.txt"; : > "$T/calls.log"; }
need() { bash "$AG/hive-pace.sh" need 0; }

# 1 both files absent: need refreshes the count itself and starts a worker
reset; export HIVE_TEST_READY="example/project 3"
check "absent: need 0 prints 1" "$(need)" 1
check "absent: ready-stack.txt written by need" "$(first)" 3
check "absent: one stack read" "$(stackcalls)" 1

# 2 a 4 h old file (past the 3 h fallback age) with a stale 0: refreshed, not trusted
reset; echo "$((now - 14400)) 0" > "$RS"; echo "agents 0/3 · ready me 0 · PRs 0" > "$S/status-cache.txt"
check "4 h old: need 0 prints 1" "$(need)" 1

# 3 fresh file: no GitHub read at all
reset; echo "$now 2" > "$RS"
check "fresh: need 0 prints 1" "$(need)" 1
check "fresh: no stack read" "$(stackcalls)" 0

# 4 bounded: a failing read (stack prints nothing) is retried at most once per try window, and never writes a 0 over data
reset; unset HIVE_TEST_READY; echo "$((now - 14400)) 4" > "$RS"
need >/dev/null; need >/dev/null; need >/dev/null
check "blip: one stack read for three needs" "$(stackcalls)" 1
check "blip: old data not overwritten" "$(first)" 4
echo "$((now - 400))" > "$RS.try"; need >/dev/null
check "blip: retried after the try window" "$(stackcalls)" 2

# 5 a genuine 0 from a healthy read is written (nothing ready), and need 0 then starts nothing
reset; export HIVE_TEST_READY="example/project 0"
check "none ready: need 0 prints 0" "$(need)" 0
check "none ready: zero recorded" "$(first)" 0

# 6 the beacon tick refreshes it with no status line (statusline.sh and hive-status-refresh.sh never run here)
reset; export HIVE_TEST_READY="example/project 5"
bash "$AG/hive-beacon.sh" >/dev/null 2>&1
i=0; while [ ! -s "$RS" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
check "beacon tick: ready-stack.txt refreshed" "$(first)" 5
check "beacon tick: status line never ran" "$([ -e "$S/status-cache.txt" ] && echo yes || echo no)" no

# 7 HIVE_READY_REFRESH=0 turns it off
reset; HIVE_READY_REFRESH=0 bash "$AG/hive-ready-refresh.sh"
check "disabled: no stack read" "$(stackcalls)" 0
[ $fail = 0 ] && echo "pace-ready-headless: $pass passed" || { echo "pace-ready-headless: $fail FAILED, $pass passed"; exit 1; }
