#!/bin/bash
# Offline tests for the hub machine channel (issue #135): hive-msg.sh send goes to the hub first (a stub runner plays hive-voice.mjs:
# it keeps hub-link fresh and answers hub-outbox/ files) and falls back to ntfy when the hub cannot be used; the rollout scheme for
# mixed versions (dual-publish, beacons hub-only only at legacy 0, the exact old ntfy line); the listener's two readers (ntfy stream
# and hub-inbox.log) with the receiving-side dedupe, in both orders, with genuine repeats kept; and the peer-silent hold-off.
# Scratch HIVE_STATE_DIR, a curl stub (logs every send, serves the listen stream from a growing file) and real jq. No network.
#   bash tools/agents/tests/msg-hub.sh
. "$(dirname "$0")/lib.sh"
command -v jq >/dev/null 2>&1 || { echo "msg-hub: SKIP, no jq"; exit 0; }
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-hub-test.XXXXXX") && [ -d "$T" ] || { echo "msg-hub: cannot make a scratch dir" >&2; exit 1; }
T=$(cd "$T" && pwd) && case $T in */hive-hub-test.*) ;; *) echo "msg-hub: odd scratch dir '$T'" >&2; exit 1;; esac
hive_test_guard
hive_fixture "$T" || exit 1
mkdir -p "$T/bin" "$T/state"
cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
cfg=$(cat); data=""; w=""
while [ $# -gt 0 ]; do case $1 in -d) data=$2;; -w) w=$2;; esac; shift; done
if [ -n "$data" ]; then echo "SEND $data" >> "$HIVE_TEST_LOG"; tag=$(printf '%s\n' "$cfg" | sed -n 's/^header = "Tags: \(.*\)"$/\1/p'); [ -n "$tag" ] && echo "TAG $tag" >> "$HIVE_TEST_LOG"; [ -n "$w" ] && printf '%s' "${HIVE_TEST_CODE:-200}"; exit 0; fi
case $cfg in *poll=1*) ;; */json*) exec tail -n +1 -f "$HIVE_TEST_FEED";; esac
exit 0
STUB
chmod +x "$T/bin/curl"; hive_noop_stub "$T/bin" gh
git init -q "$T/repo"
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state REPO_PATH=$T/repo HIVE_ACCOUNT=alice HIVE_TEST_LOG=$T/calls.log HIVE_TEST_FEED=$T/feed.json WATCH_PEERS=bob
hive_require_stub "$T/bin" curl gh
S=$T/state; INBOX=$S/msg-inbox.log; WAKE=$S/msg-wake.txt; BOX=$S/hub-outbox
echo "HIVE_MSG_TOPIC=hive-testtopic" > "$S/msg.conf"
: > "$HIVE_TEST_LOG"; : > "$HIVE_TEST_FEED"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }

# ---- the stub runner: a background loop doing what hive-voice.mjs does for the scripts -------------------------------------
# $T/mode: ack (default) | refuse | silent; $T/legacy: the legacy count to answer; every forwarded message lands in $T/hub.log
cat > "$T/runner.sh" <<'EOF'
#!/bin/bash
S=$1; T=$2
while true; do
  if [ ! -f "$T/nolink" ]; then echo "up $(date +%s)" > "$S/hub-link.tmp" && mv -f "$S/hub-link.tmp" "$S/hub-link"; fi   # nolink: the test owns hub-link
  for f in "$S"/hub-outbox/*.msg; do
    [ -f "$f" ] || continue
    mode=$(cat "$T/mode" 2>/dev/null); mode=${mode:-ack}
    [ "$mode" = silent ] && continue
    id=${f##*/}; id=${id%.msg}
    cat "$f" >> "$T/hub.log"; echo "$id" >> "$T/hub.ids"
    if [ "$mode" = refuse ]; then echo "no unknown repo" > "$S/hub-outbox/$id.ack.tmp"; else echo "ok $(cat "$T/legacy" 2>/dev/null || echo 0)" > "$S/hub-outbox/$id.ack.tmp"; fi
    mv -f "$S/hub-outbox/$id.ack.tmp" "$S/hub-outbox/$id.ack"; rm -f "$f"
  done
  sleep 0.1
done
EOF
bash "$T/runner.sh" "$S" "$T" & RUNNER=$!
for _ in $(seq 1 50); do [ -f "$S/hub-link" ] && break; sleep 0.1; done
send() { bash "$AG/hive-msg.sh" send "$@" 2>/dev/null; }
ntfy_n() { grep -c "^SEND " "$HIVE_TEST_LOG"; }
hub_n() { [ -f "$T/hub.log" ] && wc -l < "$T/hub.log" | tr -d ' ' || echo 0; }
reset() { : > "$HIVE_TEST_LOG"; rm -f "$T/hub.log" "$T/hub.ids" "$T/mode" "$T/nolink" "$S"/.msg-* "$S/msg.log"; echo 0 > "$T/legacy"; rm -rf "$BOX"; mkdir -p "$BOX"
  # a fresh link at once: after a nolink case left a stale hub-link, the fake runner may not rewrite it before the next send on a
  # slow CI box, and the send would take the link-down path instead of the one under test (CI flake on #209/#210)
  echo "up $(date +%s)" > "$S/hub-link"; }

# 1 hub accepted, nobody on ntfy-only (legacy 0): a beacon goes hub-only, no ntfy message (the quota win)
reset
send HELLO alice; check "beacon: rc" "$?" 0
check "beacon legacy 0: hub got it" "$(hub_n)" 1
check "beacon legacy 0: the repo, type and text on the wire" "$(cat "$T/hub.log")" "$(printf 'example/project\tHELLO\talice')"
check "beacon legacy 0: no ntfy message" "$(ntfy_n)" 0
check "beacon legacy 0: counts as sent (HELLO gate)" "$([ -s "$S/.msg-last-sent" ] && echo yes)" yes
check "beacon legacy 0: ntfy budget untouched" "$(ls "$S"/.msg-count-* >/dev/null 2>&1 && echo used || echo untouched)" untouched
send USAGE "10% 20% 2026-12-01T00:00:00Z r5=2026-11-30T00:00:00Z agents=1"; send INFO "stall: x"
check "USAGE and INFO are beacons too" "$(hub_n) $(ntfy_n)" "3 0"
check "no outbox litter after answers" "$(ls "$BOX" | wc -l | tr -d ' ')" 0

# 2 legacy > 0 (an old machine reads only ntfy): the beacon goes to both, so the old machine still hears it
reset; echo 2 > "$T/legacy"
send HELLO alice; check "legacy 2: hub got it" "$(hub_n)" 1
check "legacy 2: ntfy got it too" "$(ntfy_n)" 1
# 2b the line on ntfy is exactly what an old machine parses: "<handle> <TYPE> <text> [s<n>/<max>]"
check "legacy 2: the old ntfy line, unchanged" "$(sed -n 's/^SEND //p' "$HIVE_TEST_LOG")" "alice HELLO alice [s1/100]"
# 2c B1: both copies carry the sender's id: the hub copy as the outbox id, the ntfy copy as an "m-<id>" tag (invisible to old receivers)
check "both copies carry one sender id" "$(sed -n 's/^TAG m-//p' "$HIVE_TEST_LOG")" "$(cat "$T/hub.ids")"

# 3 ASK ANSWER CLAIM RELEASE TM FIRE: both paths always (even at legacy 0); TICK is the dead-hub fallback: ntfy only
reset
for t in ASK ANSWER CLAIM RELEASE TM FIRE; do send $t "x $t"; done
check "dual types: all reached the hub" "$(hub_n)" 6
check "dual types: all reached ntfy" "$(ntfy_n)" 6
send TICK ok; check "TICK is ntfy only" "$(hub_n) $(ntfy_n)" "6 7"
check "FIRE reached ntfy (the phone push)" "$(grep -c '^SEND alice FIRE x FIRE \[s' "$HIVE_TEST_LOG")" 1

# 4 HIVE_MSG_TRANSPORT: dual keeps beacons on both, hub makes them hub-only whatever legacy says, ntfy never uses the hub
reset; HIVE_MSG_TRANSPORT=dual send HELLO a; check "transport dual at legacy 0" "$(hub_n) $(ntfy_n)" "1 1"
reset; echo 3 > "$T/legacy"; HIVE_MSG_TRANSPORT=hub send HELLO a; check "transport hub at legacy 3" "$(hub_n) $(ntfy_n)" "1 0"
reset; HIVE_MSG_TRANSPORT=ntfy send HELLO a; check "transport ntfy" "$(hub_n) $(ntfy_n)" "0 1"
reset; echo "HIVE_MSG_TRANSPORT=ntfy" >> "$S/msg.conf"; send ASK a; check "transport from msg.conf" "$(hub_n) $(ntfy_n)" "0 1"
echo "HIVE_MSG_TOPIC=hive-testtopic" > "$S/msg.conf"

# 5 the hub cannot be used: ntfy carries it, nothing is lost, nothing hangs (every case under 6 s)
elapsed() { local a b; a=$(date +%s); "$@"; b=$(date +%s); echo $((b - a)); }
reset; touch "$T/nolink"; sleep 0.4; rm -f "$S/hub-link"
t0=$(date +%s); send HELLO a; rc=$?; t1=$(date +%s)
check "no runner link: rc" "$rc" 0; check "no runner link: ntfy got the beacon" "$(ntfy_n) $(hub_n)" "1 0"
check "no runner link: instant" "$([ $((t1 - t0)) -le 1 ] && echo yes)" yes
reset; touch "$T/nolink"; sleep 0.3; echo "down $(date +%s)" > "$S/hub-link"; send ASK a
check "link down: ntfy only" "$(ntfy_n) $(hub_n)" "1 0"
rm -f "$T/nolink"
reset; touch "$T/nolink"; sleep 0.3; echo "up $(( $(date +%s) - 120 ))" > "$S/hub-link"; send HELLO a
check "stale link (a dead runner): ntfy" "$(ntfy_n)" 1
reset; echo silent > "$T/mode"; t0=$(date +%s); HIVE_MSG_HUB_WAIT_DS=15 send HELLO a; rc=$?; t1=$(date +%s)
check "hub silent: rc" "$rc" 0; check "hub silent: fell back to ntfy" "$(ntfy_n)" 1
check "hub silent: bounded wait" "$([ $((t1 - t0)) -le 5 ] && echo yes)" yes
check "hub silent: the stale outbox file was withdrawn" "$(ls "$BOX" | wc -l | tr -d ' ')" 0
check "hub silent: logged" "$(grep -c 'hub did not answer a HELLO' "$S/beacon.log")" 1
reset; echo refuse > "$T/mode"; send USAGE "1% 2%"; check "hub refused a beacon: ntfy" "$(ntfy_n)" 1
check "hub refused: logged" "$(grep -c 'hub refused USAGE' "$S/beacon.log")" 1
reset; echo refuse > "$T/mode"; send ASK a; check "hub refused ASK: ntfy" "$(ntfy_n)" 1
# 5b ntfy itself failing after a hub-accepted beacon / a dual type
reset; HIVE_TEST_CODE=500 send HELLO a; rc=$?; check "hub took the beacon, ntfy would fail: only the hub, rc 0" "$rc $(ntfy_n)" "0 0"
reset; echo 1 > "$T/legacy"; HIVE_TEST_CODE=500 send HELLO a; check "legacy beacon, ntfy 500, hub took it: rc 0" "$?" 0
reset; HIVE_TEST_CODE=500 send ASK a; check "ASK, ntfy 500, hub took it: rc 5 (B5: delivered, push failed)" "$?" 5
# 5c a beacon during an ntfy 429 backoff still goes through the hub
reset; echo "$(( $(date +%s) + 3600 ))" > "$S/.msg-backoff-until"; send HELLO a; check "backoff: beacon via hub" "$? $(hub_n)" "0 1"
send ASK a; check "backoff: ASK still hits the hub; ntfy is paused (rc 5)" "$?" 5
reset; send FIRE "x"; check "FIRE with the hub and ntfy both fine: rc 0" "$?" 0
reset; touch "$T/nolink"; sleep 0.3; echo "down $(date +%s)" > "$S/hub-link"; HIVE_TEST_CODE=500 send FIRE x; check "hub down and ntfy failing: still plain failure rc 1" "$?" 1
rm -f "$T/nolink"; sleep 0.4
# 5d the budget: a capped beacon is not capped on the hub
reset; for _i in $(seq 95); do echo x; done > "$S/.msg-count-$(TZ=UTC date +%Y-%m-%d)"; send HELLO a; check "capped budget: hub still takes the beacon" "$? $(hub_n) $(ntfy_n)" "0 1 0"
# 5d2 the recovery drill's marker (#181): hub-blocked sends the message over ntfy, never the hub; a stale marker is swept and ignored
reset; send ASK a; check "no marker: the hub takes it, and .msg-hub-ok names it" "$(hub_n) $([ -s "$S/.msg-hub-ok" ] && echo ok)" "1 ok"
reset; echo 1 > "$S/hub-blocked"; send ASK a; rc=$?
check "marker: ntfy carries it, the hub sees nothing" "$rc $(ntfy_n) $(hub_n)" "0 1 0"
check "marker: the skip is counted" "$(wc -l < "$S/.msg-hub-blocked-hits" | tr -d ' ')" 1; check "marker: .msg-hub-ok untouched" "$([ -e "$S/.msg-hub-ok" ] && echo 1 || echo 0)" 0
check "marker: a fresh marker is left in place" "$([ -f "$S/hub-blocked" ] && echo 1 || echo 0)" 1
reset; echo 1 > "$S/hub-blocked"; send HELLO a; check "marker: a beacon goes over ntfy too (not hub-only)" "$(ntfy_n) $(hub_n)" "1 0"
rm -f "$S/hub-blocked"; send ASK a; check "marker removed: the next send goes via the hub again" "$(hub_n)" 1
reset; echo 1 > "$S/hub-blocked"; touch -t 202001010000 "$S/hub-blocked"; send ASK a
check "stale marker (10+ min): ignored, the hub takes it" "$(hub_n) $(ntfy_n)" "1 1"; check "stale marker: swept by the send" "$([ -f "$S/hub-blocked" ] && echo 1 || echo 0)" 0
reset; echo 1 > "$S/hub-blocked"; HIVE_TEST_CODE=500 send ASK a; check "marker, ntfy failing: plain failure rc 1 (not 5: the hub never had it)" "$?" 1
rm -f "$S/hub-blocked"

# 5e text with control characters and tabs stays one line on the wire
reset; send ASK "$(printf 'a\tb\nc')"; check "one line on the wire" "$(wc -l < "$T/hub.log" | tr -d ' ')" 1

# 5f B2: a long text is cut once, at the sender, before both paths: both copies carry the same text, and the ntfy line (which the
# listener cuts at 300) keeps its [s<n>/<max>] suffix
reset; long=$(printf 'word%03d ' $(seq 1 80)); send ASK "@bob $long"
hubtext=$(awk -F'\t' '{print $3}' "$T/hub.log"); ntfyline=$(sed -n 's/^SEND //p' "$HIVE_TEST_LOG")
check "B2: the ntfy line fits the listener's 300 characters with its suffix" "$([ ${#ntfyline} -le 300 ] && echo yes) $(printf '%s' "$ntfyline" | grep -c ' \[s1/100\]$')" "yes 1"
check "B2: hub text == ntfy text" "$hubtext" "$(printf '%s' "$ntfyline" | sed 's/^alice ASK //; s/ \[s1\/100\]$//')"
check "B2: the text was cut (not the whole 640)" "$([ ${#hubtext} -lt 290 ] && [ ${#hubtext} -gt 200 ] && echo yes)" yes
reset; send ASK "   spaced   "; check "B2: ends trimmed on both paths" "$(awk -F'\t' '{print "[" $3 "]"}' "$T/hub.log") $(sed -n 's/^SEND //p' "$HIVE_TEST_LOG")" "[spaced] alice ASK spaced [s1/100]"

# ---- receiving ------------------------------------------------------------------------------------------------------------------
reset; : > "$INBOX"; rm -f "$S/hub-inbox.log" "$S/.msg-hub-ids" "$S/.msg-twin"; : > "$HIVE_TEST_FEED"
bash "$AG/hive-msg.sh" listen >> "$T/listen.log" 2>&1 & LP=$!
now=$(date -u +%s)
hubline() { echo "$1|$now|$2|$3|$4" >> "$S/hub-inbox.log"; }
# ntfy <id> <message> [mid] [epoch]: an ntfy event; mid = the sender's id tag (new senders), none = an older sender
ntfy() { printf '{"id":"%s","time":%s,"event":"message","message":"%s"%s}\n' "$1" "${4:-$now}" "$2" "${3:+,\"tags\":[\"m-$3\"]}" >> "$HIVE_TEST_FEED"; }
inbox_has() { grep -c "^$now|$1|$2|$3\$" "$INBOX"; }
waitn() { for _ in $(seq 1 100); do [ "$(wc -l < "$INBOX" | tr -d ' ')" -ge "$1" ] && return 0; sleep 0.1; done; return 1; }
settle() { sleep 1.6; }
for _ in $(seq 1 30); do [ -f "$S/hub-listen-alive" ] && break; sleep 0.1; done
check "listener marks itself alive for the runner's cap frame" "$([ -f "$S/hub-listen-alive" ] && echo yes)" yes

# 6 a hub-only message is delivered (a new machine's beacon), wake files follow the same rules as ntfy
hubline hv-carol-1 carol HELLO "carol"
waitn 1; check "hub path: delivered to the inbox" "$(inbox_has carol HELLO carol)" 1
hubline hv-bob-1 bob ASK "@alice please look"
waitn 2; check "hub path: ASK to me delivered" "$(inbox_has bob ASK '@alice please look')" 1
check "hub path: ASK wakes the watcher" "$(cat "$WAKE" 2>/dev/null)" "MSG ASK bob @alice please look"
rm -f "$WAKE"; hubline hv-bob-2 bob ASK "@carol not for alice"; waitn 3
check "hub path: ASK for another account does not wake" "$(cat "$WAKE" 2>/dev/null)" ""

# 7 dedupe: hub first, then the ntfy twin (dual-published ASK): once
hubline hv-bob-3 bob ASK "@alice dual one"; waitn 4
ntfy n1 "bob ASK @alice dual one [s4/100]" 3; settle
check "dedupe hub then ntfy: one line" "$(inbox_has bob ASK '@alice dual one')" 1
# 8 ntfy first, then the hub twin
ntfy n2 "bob ANSWER dual two [s5/100]" 4; waitn 5
hubline hv-bob-4 bob ANSWER "dual two"; settle
check "dedupe ntfy then hub: one line" "$(inbox_has bob ANSWER 'dual two')" 1
# 9 two genuine identical sends (both dual) are two messages, not collapsed into one
hubline hv-bob-5 bob CLAIM 77; ntfy n3 "bob CLAIM 77 [s6/100]" 5; waitn 6
hubline hv-bob-6 bob CLAIM 77; ntfy n4 "bob CLAIM 77 [s7/100]" 6; settle
check "two identical sends stay two" "$(inbox_has bob CLAIM 77)" 2
# 10 mixed version: an old machine speaks only ntfy; a new sender's beacon is hub-only: both are heard
ntfy n5 "dave USAGE 5% 6% 2026-12-01T00:00:00Z agents=1 [s2/100]"; hubline hv-carol-2 carol USAGE "7% 8%"; settle
check "old sender (ntfy only) delivered" "$(inbox_has dave USAGE '5% 6% 2026-12-01T00:00:00Z agents=1')" 1
check "new sender (hub only) delivered" "$(inbox_has carol USAGE '7% 8%')" 1
check "the send-count suffix is stripped on ntfy" "$(grep -c '\[s2/100\]' "$INBOX")" 0
# 11 the same hub id again (a replay at reconnect, or the runner re-appending): once
hubline hv-bob-3 bob ASK "@alice dual one"; hubline hv-carol-2 carol USAGE "7% 8%"; settle
check "replayed ids are not re-delivered" "$(inbox_has bob ASK '@alice dual one') $(inbox_has carol USAGE '7% 8%')" "1 1"
# 12 own messages from the hub are skipped
hubline hv-alice-1 alice HELLO "alice"; settle
check "own hub message skipped" "$(inbox_has alice HELLO alice)" 0
# 13 a hub replay of a message ntfy already delivered long enough ago (a different id, same text) is not a second copy
ntfy n6 "bob INFO replay probe [s8/100]"; waitn 10
hubline hv-bob-9 bob INFO "replay probe"; settle
check "replay of an ntfy-delivered message: once" "$(inbox_has bob INFO 'replay probe')" 1
# 14 a partial line (the runner is mid-write) waits for its newline
printf 'hv-bob-10|%s|bob|INFO|half' "$now" >> "$S/hub-inbox.log"; settle
check "partial line not taken" "$(inbox_has bob INFO half)" 0
echo " done" >> "$S/hub-inbox.log"; waitn 11; settle
check "completed line taken" "$(inbox_has bob INFO 'half done')" 1
# 15 a trimmed hub-inbox.log (smaller than the offset) is re-read from the top without re-delivering
tail -n 3 "$S/hub-inbox.log" > "$S/hub-inbox.log.tmp" && mv "$S/hub-inbox.log.tmp" "$S/hub-inbox.log"
hubline hv-bob-11 bob INFO "after trim"; settle
check "after a trim: new line delivered, old ones not repeated" "$(inbox_has bob INFO 'after trim') $(inbox_has bob INFO 'half done')" "1 1"
# 15b B1: a second RELEASE with the same words an hour later, over the other path only, is its own message (content-only dedupe ate it)
hubline hv-bob-30 bob RELEASE 42; waitn 13
ntfy n30 "bob RELEASE 42 [s9/100]" 31 $((now + 3600)); settle
check "B1: same words, different sender ids: two messages" "$(grep -c '|bob|RELEASE|42$' "$INBOX")" 2
# the same id pairs the copies however far apart their clocks are
hubline hv-bob-32 bob HELLO bob; ntfy n32 "bob HELLO bob [s10/100]" 32 $((now - 1000)); settle
check "B1: same sender id, clocks 1000 s apart: one message" "$(grep -c '|bob|HELLO|bob$' "$INBOX")" 1
# an older sender's copy (no id) is a twin only within 300 s
hubline hv-bob-33 bob INFO "no tag probe"; ntfy n33 "bob INFO no tag probe [s11/100]" "" $((now - 1000)); settle
check "B1: untagged copy 1000 s away is not the twin" "$(grep -c '|bob|INFO|no tag probe$' "$INBOX")" 2
hubline hv-bob-34 bob INFO "no tag near"; ntfy n34 "bob INFO no tag near [s12/100]" "" $((now + 120)); settle
check "B1: untagged copy 120 s away is the twin" "$(grep -c '|bob|INFO|no tag near$' "$INBOX")" 1
# bash runs a TERM trap only after the foreground curl | reader pipeline ends (the supervisor kills the process group): do the same
pkill -P $LP 2>/dev/null; kill $LP 2>/dev/null; wait $LP 2>/dev/null
check "listener stopped its hub reader" "$(sleep 1.5; pgrep -f "hub-chunk" | wc -l | tr -d ' ')" 0

# 15c A1: a listener start does not re-deliver old hub lines (older than the 3 h ledger), and fresh ones still arrive
reset; : > "$INBOX"; : > "$HIVE_TEST_FEED"; rm -f "$S/.msg-hub-ids" "$S/.msg-twin"
{ echo "hv-bob-40|$((now - 4 * 3600))|bob|CLAIM|9|"; echo "hv-bob-41|$((now - 20 * 86400))|bob|CLAIM|10"; echo "hv-bob-42|$((now - 600))|bob|INFO|recent one"; } > "$S/hub-inbox.log"
bash "$AG/hive-msg.sh" listen >> "$T/listen.log" 2>&1 & LP=$!
waitn 1; settle
check "A1: only the recent hub line delivered at start" "$(wc -l < "$INBOX" | tr -d ' ') $(grep -c 'recent one' "$INBOX")" "1 1"
check "A1: old ids are not in the ledger either" "$(grep -c 'hv-bob-4[01]' "$S/.msg-hub-ids")" 0
pkill -P $LP 2>/dev/null; kill $LP 2>/dev/null; wait $LP 2>/dev/null

# 16 backfill keeps what the hub delivered and does not double the twin of a hub message
reset; : > "$INBOX"; rm -f "$S/hub-inbox.log" "$S/.msg-twin"
echo "hv-bob-20|$now|bob|ASK|@alice backfill me" > "$S/hub-inbox.log"
cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
cat >/dev/null
printf '{"id":"b1","time":%s,"event":"message","message":"bob INFO ntfy only [s1/100]"}\n' "$HIVE_TEST_NOW"
exit 0
STUB
HIVE_TEST_NOW=$now bash "$AG/hive-msg.sh" backfill
check "backfill: ntfy line" "$(inbox_has bob INFO 'ntfy only')" 1
check "backfill: hub line (hub-only beacons are not on ntfy)" "$(inbox_has bob ASK '@alice backfill me')" 1
HIVE_TEST_NOW=$now bash "$AG/hive-msg.sh" backfill
check "backfill is idempotent" "$(wc -l < "$INBOX" | tr -d ' ')" 2
check "A2: backfill recorded the hub id, so a listener start does not deliver it again" "$(grep -cxF hv-bob-20 "$S/.msg-hub-ids")" 1

# 16b A2: a message that went both ways and is already in the inbox (the hub's clock 2 s off ntfy's) is not added again by backfill;
# an old hub line (13 h) is out of the 12 h window; two genuine identical sends within 300 s both stay
reset; : > "$INBOX"; rm -f "$S/.msg-hub-ids"
printf '%s|bob|ASK|@alice both ways\n%s|bob|CLAIM|5\n%s|bob|CLAIM|5\n' "$now" "$now" "$((now + 20))" > "$INBOX"
{ echo "hv-bob-50|$((now + 2))|bob|ASK|@alice both ways"; echo "hv-bob-51|$((now - 13 * 3600))|bob|INFO|too old"; echo "hv-bob-52|$now|bob|CLAIM|5"; echo "hv-bob-53|$((now + 20))|bob|CLAIM|5"; } > "$S/hub-inbox.log"
cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
cat >/dev/null
for m in "bob ASK @alice both ways [s1/100]" "bob CLAIM 5 [s2/100]" "bob CLAIM 5 [s3/100]"; do printf '{"id":"x","time":%s,"event":"message","message":"%s"}\n' "$HIVE_TEST_NOW" "$m"; done
exit 0
STUB
HIVE_TEST_NOW=$((now + 1)) bash "$AG/hive-msg.sh" backfill
check "A2: nothing doubled, nothing too old" "$(wc -l < "$INBOX" | tr -d ' ') $(grep -c 'too old' "$INBOX")" "3 0"
check "A2: ids of the hub lines in the window recorded" "$(grep -c 'hv-bob-5[0-3]' "$S/.msg-hub-ids")" 3

# 17 ping: ntfy quiet but the hub delivered within the window still counts as a live channel
cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
cat >/dev/null; exit 0
STUB
bash "$AG/hive-msg.sh" ping 12h 2>/dev/null; check "ping: quiet ntfy + fresh hub-inbox = alive" "$?" 0
rm -f "$S/hub-inbox.log"; bash "$AG/hive-msg.sh" ping 12h 2>/dev/null; check "ping: nothing anywhere = dead" "$?" 1
# A4: a failed ntfy poll (auth, network, 5xx) is a dead channel even when the hub delivered recently
echo "hv-bob-60|$(date -u +%s)|bob|HELLO|bob" > "$S/hub-inbox.log"
cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
cat >/dev/null; exit 22
STUB
bash "$AG/hive-msg.sh" ping 12h 2>/dev/null; check "A4: poll failed + fresh hub-inbox = still dead" "$?" 1

# 18 heartbeat's peer-silent alert holds off while our own hub link is down (hub-only beacons cannot reach us)
reset; : > "$INBOX"; echo "$(( $(date -u +%s) - 3 * 3600 ))|bob|HELLO|bob" >> "$INBOX"; rm -f "$WAKE"
echo "$(date -u +%s)" > "$S/.msg-last-sent"
touch "$T/nolink"; sleep 0.4; echo "down $(( $(date -u +%s) - 3600 ))" > "$S/hub-link"
echo 1 > "$S/.msg-hub-legacy"
HIVE_MSG_NOSEND=1 bash "$AG/hive-msg.sh" heartbeat >/dev/null 2>&1
check "A3: a dead runner at legacy 1 (beacons also on ntfy) does NOT switch the alarm off" "$(cut -c1-24 "$WAKE" 2>/dev/null)" "MSG FIRE peer-silent bob"
rm -f "$WAKE" "$S/.msg-silent-bob"; echo 0 > "$S/.msg-hub-legacy"
HIVE_MSG_NOSEND=1 bash "$AG/hive-msg.sh" heartbeat >/dev/null 2>&1
check "peer-silent held off while the hub link is down and beacons are hub-only (legacy 0)" "$(cat "$WAKE" 2>/dev/null)" ""
rm -f "$T/nolink"; sleep 0.5
HIVE_MSG_NOSEND=1 bash "$AG/hive-msg.sh" heartbeat >/dev/null 2>&1
check "peer-silent fires again once the link is up" "$(cut -c1-24 "$WAKE" 2>/dev/null)" "MSG FIRE peer-silent bob"
rm -f "$S/hub-link" "$S/.msg-silent-bob" "$WAKE"; touch "$T/nolink"
HIVE_MSG_NOSEND=1 bash "$AG/hive-msg.sh" heartbeat >/dev/null 2>&1
check "no runner ever (no hub-link file): ntfy-only behaviour unchanged" "$(cut -c1-24 "$WAKE" 2>/dev/null)" "MSG FIRE peer-silent bob"

kill $RUNNER 2>/dev/null; wait $RUNNER 2>/dev/null
[ "$fail" = 0 ] && echo "msg-hub: $pass checks passed" || { echo "msg-hub: $fail failed, $pass passed"; exit 1; }
