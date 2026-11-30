#!/bin/bash
# Offline test for hive-tm-fire.sh (issue #122): a hive-tm-check FAIL posts one FIRE (hive-msg.sh send FIRE: hub chat + ntfy)
# and an outbox FIRE; the same failure set does not repeat; a changed set fires again; a clean run then a recurrence fires
# again; WARN-only never fires; a non-triagemaster never fires; a failed send retries; the beacon runs it. tm-check and
# hive-msg are stubs, no network.
#   bash tools/agents/tests/tm-fire.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-tmfire-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
printf '#!/bin/bash\nexit 0\n' > "$AG/hive-selftest.sh"   # the beacon runs the daily self-test (#134): not here
mkdir -p "$T/state" "$T/bin"
git init -q "$T/root"; git -C "$T/root" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
# stubs inside the fixture copy: tm-check prints $T/tmc.out; hive-msg records its calls and fails when $T/msg.fail exists
cat > "$AG/hive-tm-check.sh" <<EOF
#!/bin/bash
cat "$T/tmc.out"; grep -q '^FAIL ' "$T/tmc.out" && exit 1; exit 0
EOF
cat > "$AG/hive-msg.sh" <<EOF
#!/bin/bash
[ -e "$T/msg.fail" ] && exit 1
echo "\$*" >> "$T/msg.log"
[ -e "$T/msg.rc5" ] && exit 5   # the hub delivered, ntfy failed (hive-msg.sh send exit 5)
exit 0
EOF
export HIVE_STATE_DIR=$T/state REPO_PATH=$T/root
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
fire() { HIVE_ACCOUNT=${ACCT:-alice} bash "$AG/hive-tm-fire.sh" >/dev/null 2>&1; }
sent() { [ -f "$T/msg.log" ] && grep -c . "$T/msg.log" || echo 0; }
outbox() { grep -c '^\[FIRE\]' "$T/state/outbox.log" 2>/dev/null || echo 0; }
echo alice > "$T/state/triagemaster"

printf 'WARN something minor\n' > "$T/tmc.out"; fire
check "warn only: no FIRE" "$(sent)" 0
printf 'FAIL triage watcher not running: restart it\nWARN minor\n' > "$T/tmc.out"; fire
check "fail: one FIRE sent" "$(sent)" 1
check "fail: FIRE type and text" "$(head -n 1 "$T/msg.log")" "send FIRE tm-check FAIL (1): triage watcher not running: restart it"
check "fail: outbox FIRE" "$(outbox)" 1
fire; fire
check "same failure: not repeated" "$(sent)" 1
printf 'FAIL triage watcher not running: restart it\nFAIL main is red for 30 min+ (CI): fire\n' > "$T/tmc.out"; fire
check "changed set: fires again" "$(sent)" 2
check "changed set: counts both" "$(tail -n 1 "$T/msg.log" | cut -c1-29)" "send FIRE tm-check FAIL (2): "
printf 'PASS all good\n' > "$T/tmc.out"; fire
check "clean: state cleared" "$([ -e "$T/state/.tm-fire-last" ] && echo yes || echo no)" no
printf 'FAIL triage watcher not running: restart it\n' > "$T/tmc.out"; fire
check "cleared then recurred: fires again" "$(sent)" 3
touch "$T/msg.fail"; printf 'FAIL private channel listener not supervised\n' > "$T/tmc.out"; fire
check "send failed: nothing recorded" "$(sent)" 3
rm -f "$T/msg.fail"; fire
check "send retried next tick" "$(sent)" 4
# B5: exit 5 = the hub delivered the FIRE and only the ntfy phone push failed: that FIRE is sent. Not resent every tick (a retry storm of
# fresh FIREs to every peer during an ntfy 429 backoff), the outbox FIRE and the dedupe record are written, the log says the push is pending
touch "$T/msg.rc5"; printf 'FAIL ntfy is in backoff\n' > "$T/tmc.out"; fire
check "B5: hub delivered, ntfy failed: sent once" "$(sent)" 5
check "B5: outbox FIRE written" "$(outbox)" 5
fire; fire; fire
check "B5: not resent on later ticks" "$(sent)" 5
check "B5: the push-pending state is logged" "$(grep -c 'phone push (ntfy) pending' "$T/state/beacon.log")" 1
rm -f "$T/msg.rc5"
printf 'PASS all good\n' > "$T/tmc.out"; fire; sed -i.bak '/^send FIRE tm-check FAIL (1): ntfy is in backoff/d' "$T/msg.log"; rm -f "$T/msg.log.bak"
ACCT=bob; printf 'FAIL something else\n' > "$T/tmc.out"; fire
check "not the triagemaster: no FIRE" "$(sent)" 4
ACCT=alice
# the beacon tick runs it (the FAIL set differs from the recorded one, so a FIRE goes out); the beacon itself then stops at no snapshot
HIVE_ACCOUNT=alice bash "$AG/hive-beacon.sh" >/dev/null 2>&1
check "beacon tick runs tm-fire" "$(grep -c "^send FIRE" "$T/msg.log")" 5
echo "tm-fire: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
