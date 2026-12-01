#!/bin/bash
# Offline regression test for issue #239: ONE hub voice runner per account per machine. The hub keeps one socket per account,
# so two game checkouts of one account (two state dirs, one account dir) that each ran `hive-supervise.sh voice` started two
# runners that knocked each other off the hub every 10 min; while the stale checkout's runner held the slot the TM tick never
# reached the hub. Here the second supervisor must stand by (no runner, so no connection) and take over only when the first
# stops. Then hive-tm-check.sh must WARN when a sibling checkout of the account runs different hive tooling.
# Stub node/gh, no network. macOS, Linux and Git Bash.   bash tools/agents/tests/voice-one-runner.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-voice1-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
H=$T/hive   # stands in for ~/.claude/hive: <owner__repo>/<handle> per game, _account/<handle> per account
P=$H/example__project/alice; G=$H/example__game2/alice; A=$H/_account/alice
mkdir -p "$T/bin" "$P" "$G" "$A" "$T/studio"
# node stub: answers the version probe, else records which state dir "connected" and stays up like a runner
cat > "$T/bin/node" <<'S'
#!/bin/bash
[ "$1" = -p ] && { echo 22; exit 0; }
echo "connect $HIVE_STATE" >> "$HIVE_TEST_LOG"; exec sleep 120
S
cat > "$T/bin/gh" <<'S'
#!/bin/bash
case "$1 $2" in "api user") echo alice;; "auth token") echo gho_test;; *) echo '[]';; esac
S
chmod +x "$T/bin/"*; hive_stub_jq "$T/bin"
git init -q "$T/root"; git -C "$T/root" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
export PATH="$T/bin:$PATH" HIVE_ACCOUNT=alice HIVE_ACCT_STATE_DIR=$A HIVE_TEST_LOG=$T/calls.log HIVE_DRY_RUN=1 \
  HUB_URL=http://hub.test HUB_VOICE_TOKEN=test-token HIVE_VOICE_STANDBY_SECS=1 HIVE_STUDIO_CACHE=$T/studio REPO_PATH=$T/root \
  HIVE_TM_CHECK_SKIP_PROCS=1
hive_require_stub "$T/bin" node gh
fails=0
ok() { if [ "$2" = 0 ]; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
waitfor() { local i=0; while [ $i -lt 300 ]; do grep -q "$1" "$2" 2>/dev/null && return 0; sleep 0.1; i=$((i + 1)); done; return 1; }
conns() { grep -c '^connect ' "$T/calls.log" 2>/dev/null; }

# --- 1. two checkouts' voice supervisors for one account: only one runner connects -------------------------------------
: > "$T/calls.log"
HIVE_STATE_DIR=$P bash "$AG/windows/hive-supervise.sh" voice 2>>"$T/sup.err" & s1=$!
waitfor "connect $P" "$T/calls.log"; ok "first checkout's supervisor starts the runner" $?
HIVE_STATE_DIR=$G bash "$AG/windows/hive-supervise.sh" voice 2>>"$T/sup.err" & s2=$!
waitfor standby "$G/voice-status.json"; ok "second checkout's supervisor stands by" $?
sleep 3   # several standby polls (1 s each): it must stay off the hub while the holder lives
c=$(conns); [ "$c" = 1 ]; ok "only one runner connects for the account (got $c)" $?
waitfor "example__project" "$G/voice-status.json"; ok "standby status names the checkout holding the runner" $?   # rewritten every poll; the holder records voice-runner.where just after it starts
kill -0 "$s2" 2>/dev/null; ok "standby supervisor keeps running (no exit, no crash loop)" $?
[ ! -e "$G/backoff-voice" ]; ok "standby is not a crash backoff" $?

# --- 2. the holder stops: the standby takes over -----------------------------------------------------------------------
kill "$s1"; wait "$s1" 2>/dev/null
waitfor "connect $G" "$T/calls.log"; ok "standby takes over when the holder stops" $?
c=$(conns); [ "$c" = 2 ]; ok "exactly one new connection on takeover (got $c)" $?
waitfor running "$G/voice-status.json"; ok "new holder's status is running" $?
# a supervisor started now (the first checkout again) stands by behind the new holder
HIVE_STATE_DIR=$P bash "$AG/windows/hive-supervise.sh" voice 2>>"$T/sup.err" & s1=$!
waitfor standby "$P/voice-status.json"; ok "a restarted first supervisor stands by behind the new holder" $?
sleep 2; c=$(conns); [ "$c" = 2 ]; ok "...and starts no runner (got $c)" $?
kill "$s1" "$s2"; wait "$s1" "$s2" 2>/dev/null
[ ! -e "$A/voice-runner.pid" ]; ok "stopping the holder frees the account lock" $?

# --- 3. hive-tm-check.sh WARNs on a sibling checkout with different hive tooling ---------------------------------------
cp "$HIVE_TEST_SRC/hive-voice.mjs" "$AG/"
S2=$T/game2/tools/agents; mkdir -p "$S2/windows"
cp "$AG/hive-voice.mjs" "$S2/"; cp "$AG/windows/hive-supervise.sh" "$S2/windows/"
echo "$AG" > "$P/checkout"; echo "$S2" > "$G/checkout"
tmc() { HIVE_STATE_DIR=$P bash "$AG/hive-tm-check.sh" 2>/dev/null | grep 'sibling checkout'; }
out=$(tmc); [ -z "$out" ]; ok "same tooling in the sibling: no warning (got '$out')" $?
echo "// an older runner" >> "$S2/hive-voice.mjs"
out=$(tmc)
case $out in "WARN sibling checkout $T/game2 "*"differs: hive-voice.mjs"*"git -C $T/game2 pull"*) ok "stale sibling hive-voice.mjs: WARN names the checkout and says to pull" 0;;
  *) ok "stale sibling hive-voice.mjs: WARN names the checkout and says to pull (got '$out')" 1;; esac
cp "$AG/hive-voice.mjs" "$S2/"
printf '# header\n# claude-hive aaa1111\nabc tools/agents/hive-env.sh\n' > "$AG/MANIFEST"
printf '# header\n# claude-hive bbb2222\nabc tools/agents/hive-env.sh\n' > "$S2/MANIFEST"
out=$(tmc); [ -z "$out" ]; ok "MANIFEST differing only in its version line: no warning (got '$out')" $?
printf '# header\n# claude-hive bbb2222\nold tools/agents/hive-env.sh\n' > "$S2/MANIFEST"
out=$(tmc)
case $out in "WARN "*"differs: MANIFEST; there claude-hive bbb2222, here aaa1111"*) ok "stale sibling MANIFEST: WARN with both versions" 0;;
  *) ok "stale sibling MANIFEST: WARN with both versions (got '$out')" 1;; esac
rm -f "$AG/MANIFEST" "$S2/MANIFEST"; rm -rf "$S2"
out=$(tmc); [ -z "$out" ]; ok "sibling checkout folder gone: no warning (got '$out')" $?

[ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
