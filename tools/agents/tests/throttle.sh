#!/bin/bash
# Offline test for the self-throttle governor (issue #179, hive-throttle.sh): throttle on from stubbed load, heat and memory readings,
# off only after the healthy hysteresis, the owner ping, the crash-loop backoff (restart counts, exponential, capped, window), the
# beacon's thr=1 thr_why=... field, and the supervisor's backoff hook. Scratch HIVE_STATE_DIR, HIVE_THR_STUB readings, HIVE_NOW clock.
# No network. macOS, Linux and Git Bash.   bash tools/agents/tests/throttle.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-throttle-test.XXXXXX") || exit 1; hive_test_guard
trap 'rm -rf "$T"' EXIT
hive_fixture "$T" || exit 1
mkdir -p "$T/bin" "$T/state"
cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
echo "curl $* | $(cat 2>/dev/null | tr '\n' ' ')" >> "$HIVE_TEST_LOG"
hdr=""; w=""
while [ $# -gt 0 ]; do case $1 in -D) hdr=$2; shift;; -w) w=$2; shift;; esac; shift; done
[ -n "$hdr" ] && printf 'HTTP/1.1 200 X\r\n\r\n' > "$hdr"
[ -n "$w" ] && printf '200'
exit 0
STUB
chmod +x "$T/bin/curl"
hive_noop_stub "$T/bin" gh; hive_stub_jq "$T/bin"
git init -q "$T/repo"
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state REPO_PATH=$T/repo HIVE_ACCOUNT=alice HIVE_TEST_LOG=$T/calls.log
S=$T/state; THR=$S/throttled; TH="$AG/hive-throttle.sh"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
base=1794663000
export HIVE_THR_STUB=1
unset HIVE_THR_LOAD5 HIVE_THR_NCPU HIVE_THR_SPEED HIVE_THR_TEMP_C HIVE_THR_MEMFREE
tick() { HIVE_NOW=$((base + $1 * 60)) bash "$TH" tick; }   # tick <minutes after base>
on() { [ -f "$THR" ] && echo 1 || echo 0; }
healthy() { unset HIVE_THR_LOAD5 HIVE_THR_SPEED HIVE_THR_TEMP_C HIVE_THR_MEMFREE; export HIVE_THR_NCPU=4; }
healthy
# 1 healthy: no file
tick 0 >/dev/null; check "1 healthy: not throttled" "$(on)" 0
# 2 load: 5-min load per core at the limit (2.0 x 4 cores = 8.00) throttles at once; just under does not
export HIVE_THR_LOAD5=7.99; tick 1 >/dev/null; check "2 load 7.99 on 4 cores: ok" "$(on)" 0
export HIVE_THR_LOAD5=8.00; tick 2 >/dev/null; check "2 load 8.00 on 4 cores: throttled" "$(on)" 1
check "2 reason is one line" "$(cat "$THR")" "load=8.00/4cpu"
check "2 status" "$(bash "$TH" status)" "thr=1 why=load=8.00/4cpu"
# 3 hysteresis: healthy for 14 minutes stays throttled, a relapse restarts the clock, 15 healthy minutes clear it
healthy; tick 10 >/dev/null; check "3 first healthy sample: still throttled" "$(on)" 1
tick 24 >/dev/null; check "3 healthy 14 min: still throttled" "$(on)" 1
export HIVE_THR_MEMFREE=4; tick 25 >/dev/null; check "3 relapse: mem throttles" "$(cat "$THR")" "mem=4%free"
healthy; tick 26 >/dev/null; tick 40 >/dev/null; check "3 clock restarted by the relapse (14 min)" "$(on)" 1
tick 41 >/dev/null; check "3 healthy 15 min: cleared" "$(on)" 0
check "3 status after clear" "$(bash "$TH" status)" "thr=0"
check "3 healthy streak file removed" "$([ -f "$S/.throttle-healthy" ] && echo 1 || echo 0)" 0
grep -q 'throttle on: load=8.00/4cpu' "$S/throttle.log"; check "3 logged on" "$?" 0
grep -q 'throttle off' "$S/throttle.log"; check "3 logged off" "$?" 0
# 4 heat and combined reasons; configurable thresholds
export HIVE_THR_SPEED=60; tick 50 >/dev/null; check "4 macOS speed limit 60: heat" "$(cat "$THR")" "heat=cpu-limit-60%"
healthy; export HIVE_THR_TEMP_C=95 HIVE_THR_MEMFREE=3 HIVE_THR_LOAD5=9; tick 51 >/dev/null
check "4 linux temp + mem + load together" "$(cat "$THR")" "load=9/4cpu heat=95C mem=3%free"
check "4 status joins with commas" "$(bash "$TH" status)" "thr=1 why=load=9/4cpu,heat=95C,mem=3%free"
healthy; export THROTTLE_TEMP_C=100 THROTTLE_CLEAR_MINS=1; export HIVE_THR_TEMP_C=95; tick 100 >/dev/null; tick 102 >/dev/null
check "4 raised TEMP limit + CLEAR_MINS=1 (95C is fine)" "$(on)" 0
unset THROTTLE_TEMP_C THROTTLE_CLEAR_MINS
# 5 owner ping only past THROTTLE_PING_MINS, once
healthy; rm -f "$THR" "$S"/.throttle-*; echo "HIVE_MSG_TOPIC=hive-testtopic" > "$S/msg.conf"; : > "$HIVE_TEST_LOG"
export HIVE_THR_LOAD5=20; tick 200 >/dev/null; tick 230 >/dev/null
check "5 no ping at 30 min" "$(grep -c '^curl' "$HIVE_TEST_LOG")" 0
tick 261 >/dev/null; n=$(grep -c '^curl' "$HIVE_TEST_LOG"); check "5 ping past 60 min" "$n" 1
tick 300 >/dev/null; check "5 pinged once per episode" "$(grep -c '^curl' "$HIVE_TEST_LOG")" "$n"
healthy; rm -f "$THR" "$S"/.throttle-*
# 6 crash-loop backoff: K=5 restarts in M=10 min is fine, the 6th waits 60s, then 120s, 240s ... capped, and old restarts age out
rm -f "$S"/.restarts-*
cr() { HIVE_NOW=$((base + $1)) bash "$TH" crash "${2:-automerge}"; }
r=""; for i in 0 10 20 30 40; do r="$r $(cr $i)"; done; check "6 five restarts: no backoff" "$r" " 0 0 0 0 0"
check "6 sixth restart: 60s" "$(cr 50)" 60
check "6 seventh: 120s" "$(cr 60)" 120
check "6 eighth: 240s" "$(cr 70)" 240
check "6 other daemon unaffected" "$(cr 70 voice)" 0
for i in 80 90 100 110 120; do cr $i >/dev/null; done; check "6 capped at CRASH_BACKOFF_MAX_SECS (1800)" "$(cr 130)" 1800
grep -q 'crash-loop: automerge restarted' "$S/throttle.log"; check "6 backoff logged" "$?" 0
check "6 window: restarts 15 min later start over" "$(cr 1000)" 0
CRASH_MAX_RESTARTS=2 CRASH_BACKOFF_SECS=5 bash -c 'for i in 1 2; do HIVE_NOW=$((1794700000 + i)) bash "$0" crash cfg >/dev/null; done; HIVE_NOW=1794700003 bash "$0" crash cfg' "$TH" > "$T/o.txt"
check "6 K and base are configurable" "$(cat "$T/o.txt")" 5
# 7 beacon: thr=1 thr_why=... rides the USAGE message and a change makes it due; thr=0 sends nothing extra
echo "HIVE_MSG_TOPIC=hive-testtopic" > "$S/msg.conf"; rm -f "$S"/.msg-* "$S"/.usage-* "$THR" "$S"/.throttle-*; : > "$HIVE_TEST_LOG"
printf '{"rate_limits":{"seven_day":{"used_percentage":10,"resets_at":%s},"five_hour":{"used_percentage":10,"resets_at":%s}}}\n' $((base + 86400)) $((base + 9000)) > "$S/usage-snapshot.json"
touch -t 202611140000 "$S/usage-snapshot.json" 2>/dev/null
bcn() { HIVE_NOW=$((base + $1 * 60)) bash "$AG/hive-beacon.sh" >/dev/null 2>&1; }
healthy; bcn 1; sent=$(grep -c ' USAGE ' "$HIVE_TEST_LOG"); check "7 first beacon sent" "$sent" 1
grep ' USAGE ' "$HIVE_TEST_LOG" | grep -q 'thr=' ; check "7 thr=0: no thr field" "$?" 1
bcn 12; check "7 nothing changed: not due" "$(grep -c ' USAGE ' "$HIVE_TEST_LOG")" 1
export HIVE_THR_LOAD5=9 HIVE_THR_MEMFREE=2; bcn 23
check "7 throttle makes it due" "$(grep -c ' USAGE ' "$HIVE_TEST_LOG")" 2
grep ' USAGE ' "$HIVE_TEST_LOG" | tail -n 1 | grep -q 'thr=1 thr_why=load=9/4cpu,mem=2%free'; check "7 beacon carries thr=1 thr_why" "$?" 0
check "7 beacon wrote the file" "$(on)" 1
# 8 the supervisor hook: a daemon that keeps dying is backed off by hive-supervise.sh (stubbed hive-throttle crash, one-second wait)
mkdir -p "$T/sup"; cp -R "$AG" "$T/sup/agents"
printf '#!/bin/bash\n[ "$1" = crash ] && { echo "crash $2" >> "$HIVE_TEST_LOG"; echo 1; }\n' > "$T/sup/agents/hive-throttle.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/sup/agents/hive-automerge.sh"
: > "$HIVE_TEST_LOG"; rm -f "$S"/supervise-*.pid
bash "$T/sup/agents/windows/hive-supervise.sh" automerge >/dev/null 2>&1 & sp=$!
i=0; while [ $i -lt 60 ] && ! grep -q '^crash automerge' "$HIVE_TEST_LOG"; do sleep 0.1; i=$((i+1)); done
i=0; while [ $i -lt 30 ] && ! grep -q backoff "$S/automerge-status.json" 2>/dev/null; do sleep 0.1; i=$((i+1)); done
grep -q backoff "$S/automerge-status.json" 2>/dev/null; b=$?
kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null; pkill -P "$sp" 2>/dev/null
grep -q '^crash automerge' "$HIVE_TEST_LOG"; check "8 supervisor asks for a backoff after an exit" "$?" 0
check "8 status shows backoff (amber)" "$b" 0
echo "$pass passed, $fail failed"; [ "$fail" = 0 ]
