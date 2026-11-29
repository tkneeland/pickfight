#!/bin/bash
# hive-msg.sh listen with HIVE_MSG_WAKE (claude-hive #126): a stack repo's channel listener (hive-watchdog.sh) runs on that repo's
# own state dir but writes its wake line to the file the studio TM watcher reads; without it the wake stays in the state dir.
# Stub curl serves one fresh ASK; no network.   bash tools/agents/tests/msg-wake-override.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-wake-test.XXXXXX") && [ -d "$T" ] || exit 1
T=$(cd "$T" && pwd) && case $T in */hive-wake-test.*) ;; *) exit 1;; esac
trap 'kill $LP 2>/dev/null; rm -rf "$T"' EXIT
hive_fixture "$T" || exit 1
mkdir -p "$T/bin" "$T/chan" "$T/main"
cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
cat >/dev/null; cat "$HIVE_TEST_STREAM" 2>/dev/null; exit 0
STUB
chmod +x "$T/bin/curl"
export PATH="$T/bin:$PATH" HIVE_TEST_STREAM=$T/stream.json HIVE_STATE_DIR=$T/chan
echo "HIVE_MSG_TOPIC=hive-testtopic" > "$T/chan/msg.conf"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
listen_until() {
  HIVE_ACCOUNT=carol bash "$AG/hive-msg.sh" listen & LP=$!
  for _ in $(seq 1 150); do [ "$(cat "$T/chan/.msg-last-id" 2>/dev/null)" = "m1" ] && break; sleep 0.1; done
  sleep 1; kill $LP 2>/dev/null; wait $LP 2>/dev/null
}
printf '{"id":"m1","time":%s,"event":"message","message":"bob ASK need a ruling on the hive tab"}\n' "$(date -u +%s)" > "$T/stream.json"
HIVE_MSG_WAKE=$T/main/msg-wake.txt listen_until
check "wake goes to HIVE_MSG_WAKE" "$(cat "$T/main/msg-wake.txt" 2>/dev/null)" "MSG ASK bob need a ruling on the hive tab"
check "the state dir wake stays empty" "$(test -e "$T/chan/msg-wake.txt" && echo present || echo absent)" absent
check "inbox is the channel's own" "$(grep -c '|bob|ASK|' "$T/chan/msg-inbox.log")" 1
rm -f "$T/chan/.msg-last-id" "$T/chan/msg-inbox.log"; listen_until
check "default wake is in the state dir" "$(cat "$T/chan/msg-wake.txt" 2>/dev/null)" "MSG ASK bob need a ruling on the hive tab"
echo "msg-wake-override: $pass passed, $fail failed"; [ $fail = 0 ]
