#!/bin/bash
# Offline test for issue #215: a headless claude session that exits at once (CLI broke, 401, API blocked) must not keep the TM lease.
# hive-at-headless.sh counts consecutive short passes (under TM_SHORT_PASS_SECS) in .tm-pass-short and backs off through
# hive-throttle.sh crash; at TM_SHORT_PASS_MAX hive-tm-tick.sh writes no tick (the next account takes the role) even with a fresh
# triage watcher heartbeat and a fresh .tm-pass-start; the USAGE beacon says tmcrash=<n>. A pass that runs long, or one the wrapper
# ends itself, resets it. claude is a stub; no network.   bash tools/agents/tests/tm-dead-session.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-deadsession-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
ROOT_FIX=$T/repo; S=$T/state
mkdir -p "$S" "$T/home/.local/bin" "$T/bin" "$ROOT_FIX/docs/agents"
echo "rules v1" > "$ROOT_FIX/docs/agents/hive.md"
printf '#!/bin/bash\ncase " $* " in *" -K "*) cat >/dev/null;; esac; for a in "$@"; do [ "$a" = -w ] && printf 200; done; exit 0\n' > "$T/bin/curl"
printf '#!/bin/bash\nexit 1\n' > "$T/bin/gh"; chmod +x "$T/bin/curl" "$T/bin/gh"; hive_stub_jq "$T/bin"
export PATH="$T/bin:$PATH"
hive_require_stub "$T/bin" gh curl
# stub claude: sleeps $T/claude.secs, exits $T/claude.rc
cat > "$T/home/.local/bin/claude" <<STUB
#!/bin/bash
sleep \$(cat '$T/claude.secs'); exit \$(cat '$T/claude.rc')
STUB
chmod +x "$T/home/.local/bin/claude"
echo 0 > "$T/claude.secs"; echo 1 > "$T/claude.rc"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
LOG=$T/home/.claude/hive/at-headless.log
# run [VAR=value ...]: one wrapper pass (HIVE_HEADLESS_ONCE), extra env from the caller
run() { env HOME=$T/home HIVE_ACCOUNT=alice HIVE_STATE_DIR=$S REPO_PATH=$ROOT_FIX HIVE_HEADLESS_ONCE=1 PASS_CHECK_SECONDS=1 "$@" bash "$AG/hive-at-headless.sh" >/dev/null 2>&1; }
shorts() { cat "$S/.tm-pass-short" 2>/dev/null || echo none; }
tick() { HOME=$T/home HIVE_ACCOUNT=alice HIVE_STATE_DIR=$S REPO_PATH=$ROOT_FIX HIVE_PAUSE_FILE=$T/no-pause bash "$AG/hive-tm-tick.sh" --why 2>/dev/null; }
healthy() { touch "$S/.triage-watch-alive" "$S/msg-status.json"; rm -f "$S/throttled"; }
export CRASH_MAX_RESTARTS=2 CRASH_BACKOFF_SECS=60 HEADLESS_PAUSE_SECONDS=1

# 1 a pass that exits at once is a short pass; one or two do not drop the lease
healthy; rm -f "$LOG"
run; check "1 one short pass counted" "$(shorts)" 1
check "1 logged" "$(grep -c 'short pass #1' "$LOG")" 1
run; check "1 two" "$(shorts)" 2
rm -f "$S/tm-tick" "$S/.tm-tick-why"; tick >/dev/null
check "1 under three: still ticks" "$([ -f "$S/tm-tick" ] && echo yes || echo no)" yes

# 2 the third drops the lease although the watcher heartbeat and .tm-pass-start are fresh (the incident)
run; check "2 three short passes" "$(shorts)" 3
healthy; date +%s > "$S/.tm-pass-start"
rm -f "$S/tm-tick"; out=$(tick)
check "2 no tick written" "$([ -f "$S/tm-tick" ] && echo yes || echo no)" no
check "2 the reason names the crash loop" "$out" "no tick: the headless session is crash-looping (3 passes in a row ended in under 60s)"
check "2 kept for tm-check" "$(cat "$S/.tm-tick-why")" "the headless session is crash-looping (3 passes in a row ended in under 60s)"
check "2 the log says so" "$(grep -c 'crash loop: 3 short passes in a row' "$LOG")" 1

# 3 the restart interval backs off after CRASH_MAX_RESTARTS short passes
check "3 third short pass backs off 60s" "$(grep -c 'short pass #3.*backing off 60s' "$LOG")" 1
run; check "3 the fourth doubles it" "$(grep -c 'short pass #4.*backing off 120s' "$LOG")" 1
check "3 the first two did not back off" "$(grep 'short pass #[12] ' "$LOG" | grep -c backing)" 0

# 4 the beacon says so (tmcrash=<n>), and does not resend while unchanged
printf '#!/bin/bash\necho "send $*" >> "%s/calls.log"\n' "$T" > "$AG/hive-msg.sh"
cp "$AG/hive-tm-tick.sh" "$T/tm-tick.real"
for s in hive-tm-fire hive-tm-state hive-stalls hive-selftest hive-drill hive-tm-tick; do printf '#!/bin/bash\nexit 0\n' > "$AG/$s.sh"; done
base=1794663000
printf '{"rate_limits":{"seven_day":{"used_percentage":10,"resets_at":%s},"five_hour":{"used_percentage":10,"resets_at":%s}}}\n' $((base + 86400)) $((base + 9000)) > "$S/usage-snapshot.json"
echo "HIVE_MSG_TOPIC=t" > "$S/msg.conf"; rm -f "$S"/.usage-*; : > "$T/calls.log"
bcn() { HOME=$T/home HIVE_ACCOUNT=alice HIVE_STATE_DIR=$S REPO_PATH=$ROOT_FIX HIVE_NOW=$((base + $1 * 60)) bash "$AG/hive-beacon.sh" >/dev/null 2>&1; }
bcn 1; check "4 the beacon carries tmcrash=4" "$(grep 'send USAGE' "$T/calls.log" | tail -n 1 | grep -c ' tmcrash=4')" 1
bcn 12; check "4 unchanged: not due again" "$(grep -c 'send USAGE' "$T/calls.log")" 1

cp "$T/tm-tick.real" "$AG/hive-tm-tick.sh"

# 5 a pass that runs TM_SHORT_PASS_SECS is a working session: the count resets, the lease returns, the beacon drops the field
echo 4 > "$T/claude.secs"; echo 0 > "$T/claude.rc"
run TM_SHORT_PASS_SECS=2; check "5 a long pass resets the count" "$(shorts)" 0
healthy; rm -f "$S/tm-tick"; tick >/dev/null
check "5 ticks again" "$([ -f "$S/tm-tick" ] && echo yes || echo no)" yes
bcn 23; check "5 the beacon drops tmcrash (due again)" "$(grep 'send USAGE' "$T/calls.log" | tail -n 1 | grep -c tmcrash)" 0

# 6 a pass the wrapper ends itself (the cap) is not a crash, however early
echo 60 > "$T/claude.secs"; echo 0 > "$T/claude.rc"; echo 2 > "$S/.tm-pass-short"
run PASS_MAX_SECONDS=1; check "6 a capped pass resets, not counts" "$(shorts)" 0

# 7 a stale record (the wrapper is gone for good) stops counting after an hour
echo 5 > "$S/.tm-pass-short"
old=$(HIVE_ACCOUNT=alice HIVE_STATE_DIR=$S REPO_PATH=$ROOT_FIX bash -c '. "$1/hive-env.sh"; hive_fmt $(( $(date +%s) - 7200 )) +%Y%m%d%H%M.%S' _ "$AG")
touch -t "$old" "$S/.tm-pass-short"
healthy; rm -f "$S/tm-tick"; tick >/dev/null
check "7 a 2-hour-old crash record no longer blocks the tick" "$([ -f "$S/tm-tick" ] && echo yes || echo no)" yes

# 8 the Windows keepalive (#227) calls the same hive-pass.sh: start / end / alive drive the records hive_tm_crashloop reads
rm -f "$S/.tm-pass-short" "$S/.tm-pass-start" "$S/tm-tick"; : > "$T/win.log"
hp() { env HOME=$T/home HIVE_ACCOUNT=alice HIVE_STATE_DIR=$S REPO_PATH=$ROOT_FIX bash "$AG/hive-pass.sh" "$@"; }
hp start; check "8 start records the pass start" "$([ $(( $(date +%s) - $(cat "$S/.tm-pass-start") )) -lt 5 ] && echo fresh)" fresh
for i in 1 2 3; do ps=$(date +%s); hp end "$ps" - "$T/win.log" >/dev/null; done
check "8 three short passes counted" "$(shorts)" 3
check "8 logged like the bash wrapper" "$(grep -c 'crash loop: 3 short passes in a row' "$T/win.log")" 1
healthy; out=$(tick); check "8 the Windows crash loop drops the lease" "$out" "no tick: the headless session is crash-looping (3 passes in a row ended in under 60s)"
hp end "$(( $(date +%s) - 100 ))" - "$T/win.log" >/dev/null; check "8 a pass that ran 100s resets" "$(shorts)" 0
echo 2 > "$S/.tm-pass-short"; hp end "$(date +%s)" "cap" "$T/win.log" >/dev/null; check "8 a pass the keepalive ended itself resets" "$(shorts)" 0
echo 2 > "$S/.tm-pass-short"; hp alive; check "8 alive resets" "$(shorts)" 0
# 9 a short pass that worked is not a crash (2026-12-02: idle "nothing to do" passes end in under 60 s and dropped a working TM lease)
echo 2 > "$S/.tm-pass-short"; hp start; ps=$(cat "$S/.tm-pass-start"); hp done; hp end "$ps" - "$T/win.log" >/dev/null
check "9 a short pass that ran hive-pass.sh done resets" "$(shorts)" 0
echo 2 > "$S/.tm-pass-short"; hp start; ps=$(cat "$S/.tm-pass-start"); touch "$S/tm-note.json"; hp end "$ps" - "$T/win.log" >/dev/null
check "9 a short pass that wrote a TM note resets" "$(shorts)" 0
rm -f "$S/tm-note.json"; echo 1 > "$S/.tm-pass-short"; hp start; ps=$(cat "$S/.tm-pass-start"); hp end "$ps" - "$T/win.log" >/dev/null
check "9 start clears the last pass's done: a short pass with no sign of work still counts" "$(shorts)" 2
touch -t 202001010000 "$S/tm-note.json" 2>/dev/null; hp start; ps=$(cat "$S/.tm-pass-start"); hp end "$ps" - "$T/win.log" >/dev/null
check "9 a note from before the pass does not count" "$(shorts)" 3
check "9 the session prompt ends every pass with hive-pass.sh done" "$(grep -c 'hive-pass.sh done' "$AG/hive-session-prompt.md")" 1
check "8 hive-keepalive.ps1 calls hive-pass.sh start, alive and end" "$(grep -c 'passSh \(start\|alive\|end\)' "$AG/windows/hive-keepalive.ps1")" 3

echo "tm-dead-session: $pass passed, $fail failed"
[ "$fail" = 0 ]
