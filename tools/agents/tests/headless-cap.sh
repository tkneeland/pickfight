#!/bin/bash
# Offline test for the headless pass cap in hive-at-headless.sh (issue #124): a claude -p pass ends (process tree killed, one
# log line saying why) after PASS_MAX_SECONDS or when hive.md / the session prompt changes; a normal exit logs no cap line; the
# fingerprint helper tracks both files. claude is a stub that sleeps; the loop runs one pass (HIVE_HEADLESS_ONCE=1), no network.
#   bash tools/agents/tests/headless-cap.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-headless-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
ROOT_FIX=$T/repo
mkdir -p "$T/state" "$T/home/.local/bin" "$ROOT_FIX/docs/agents"
echo "rules v1" > "$ROOT_FIX/docs/agents/hive.md"
# stub claude: records its child's pid, then sleeps for $T/claude.secs (a child process, so the tree kill is exercised)
cat > "$T/home/.local/bin/claude" <<EOF
#!/bin/bash
bash -c "trap '' TERM; sleep \\\$(cat '$T/claude.secs')" &   # ignores TERM: only the KILL on the same list ends it
echo \$! > "$T/claude.child"
wait
EOF
chmod +x "$T/home/.local/bin/claude"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
LOG=$T/home/.claude/hive/at-headless.log
run() {  # run [bg]: one wrapper pass with the cap knobs from the environment
  rm -f "$LOG" "$T/claude.child"
  HOME=$T/home HIVE_ACCOUNT=alice HIVE_STATE_DIR=$T/state REPO_PATH=$ROOT_FIX HIVE_HEADLESS_ONCE=1 PASS_CHECK_SECONDS=1 \
    bash "$AG/hive-at-headless.sh" >/dev/null 2>&1
}
capline() { local c; c=$(grep -c 'ending pass' "$LOG" 2>/dev/null); echo "${c:-0}"; }
alive() { [ -f "$T/claude.child" ] && kill -0 "$(cat "$T/claude.child")" 2>/dev/null && echo yes || echo no; }

# 1 fingerprint: changes with hive.md and with the session prompt, stable otherwise
fp() { ( export HIVE_ACCOUNT=alice HIVE_STATE_DIR=$T/state REPO_PATH=$ROOT_FIX; . "$AG/hive-env.sh" >/dev/null 2>&1; hive_pass_fingerprint ); }
a=$(fp); b=$(fp)
check "fingerprint stable" "$a" "$b"
echo "rules v2" > "$ROOT_FIX/docs/agents/hive.md"; c=$(fp)
[ "$a" != "$c" ]; check "fingerprint changes with hive.md" $? 0
echo "# x" >> "$AG/hive-session-prompt.md"; d=$(fp)
[ "$c" != "$d" ]; check "fingerprint changes with the session prompt" $? 0

# 2 timeout: the pass is cut at PASS_MAX_SECONDS, one line says so, the child process is gone
echo 120 > "$T/claude.secs"
s=$(date +%s); PASS_MAX_SECONDS=2 run; e=$(( $(date +%s) - s ))
check "timeout: one cap line" "$(capline)" 1
check "timeout: says the cap" "$(grep -c 'ending pass: pass reached the 2s cap' "$LOG")" 1
[ "$e" -lt 60 ]; check "timeout: pass ended long before the stub would" $? 0
check "timeout: claude child killed" "$(alive)" no
check "timeout: exit line logged" "$(grep -c ' exit ' "$LOG")" 1

# 3 change: hive.md edited mid-pass ends the pass
( sleep 3; echo "rules v3" >> "$ROOT_FIX/docs/agents/hive.md" ) &
PASS_MAX_SECONDS=600 run
check "change: one cap line" "$(capline)" 1
check "change: says why" "$(grep -c 'ending pass: hive.md or the session prompt changed' "$LOG")" 1
check "change: claude child killed" "$(alive)" no

# 3b the session prompt edited mid-pass ends it too
( sleep 3; echo "# y" >> "$AG/hive-session-prompt.md" ) &
PASS_MAX_SECONDS=600 run
check "prompt change: one cap line" "$(capline)" 1

# 4 a pass that ends by itself logs no cap line and is left alone
echo 1 > "$T/claude.secs"
PASS_MAX_SECONDS=600 run
check "normal exit: no cap line" "$(capline)" 0
check "normal exit: start and exit logged" "$(grep -c -e ' start' -e ' exit 0' "$LOG")" 2

# 5 nothing changed and under the cap: the pass runs to its natural end
echo 4 > "$T/claude.secs"
PASS_MAX_SECONDS=600 run
check "unchanged under cap: not cut" "$(capline)" 0
echo "headless-cap: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
