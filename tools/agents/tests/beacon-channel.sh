#!/bin/bash
# Offline tests for the channel-only usage beacon: hive_beacon, hive-succession.sh (+ --post TM, ticks and the hub verdict, #185) and
# hive-reserve.sh --dry read USAGE lines from msg-inbox.log, and backfill an empty inbox from the ntfy poll.
# Scratch HIVE_STATE_DIR, stub curl and gh first on PATH (gh logs and fails on any issues/432 call), a scratch git repo
# with a local origin. No network. macOS, Linux and Git Bash.   bash tools/agents/tests/beacon-channel.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-beacon-test.XXXXXX"); trap 'rm -rf "$T"' EXIT
hive_fixture "$T" || exit 1
echo "MIN_WEEKLY_REMAINING_FOR_TICKETS=15" >> "$AG/accounts/_shared.conf"   # every account's weekly stop: 85% used
mkdir -p "$T/bin" "$T/state"
cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
cfg=$(cat); echo "curl $* | $cfg" >> "$HIVE_TEST_LOG"
case $cfg in *poll=1*) cat "$HIVE_TEST_NTFY" 2>/dev/null;; esac
case " $* " in *" -w "*) printf 200;; esac   # send reads the HTTP code (-w)
exit 0
STUB
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
echo "gh $*" >> "$HIVE_TEST_LOG"
case "$*" in *432*) exit 1;; "issue list"*|"pr list"*|"api --paginate repos/"*"/issues?"*) echo '[]';; *) exit 1;; esac
STUB
# A date shim freezes the clock: `date +%s` / `date -u +%s` answer HIVE_NOW (every script that reads the time through `date`, hive-succession.sh
# included), anything else goes to the real date. Without it the ages here ran on real time, so a test slowed by load (a 2 min run) moved
# every "N minutes silent" case toward its threshold (issue #188). Nothing in this file sleeps.
REAL_DATE=$(command -v date)
cat > "$T/bin/date" <<STUB
#!/bin/bash
case "\$*" in "+%s"|"-u +%s") [ -n "\${HIVE_NOW:-}" ] && { echo "\$HIVE_NOW"; exit 0;};; esac
exec $REAL_DATE "\$@"
STUB
chmod +x "$T/bin/curl" "$T/bin/gh" "$T/bin/date"
git init -q --bare "$T/origin.git"; git init -q "$T/repo"
git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$T/repo" branch -M main; git -C "$T/repo" remote add origin "$T/origin.git"; git -C "$T/repo" push -q origin main
export HUB_URL=http://hub.test PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state REPO_PATH=$T/repo HIVE_TEST_LOG=$T/calls.log HIVE_TEST_NTFY=$T/ntfy.json
HIVE_ACCOUNT=alice . "$AG/hive-env.sh" || exit 1
echo "HIVE_MSG_TOPIC=hive-testtopic" > "$T/state/msg.conf"
now=$($REAL_DATE +%s); export HIVE_NOW=$now; iso() { TZ=UTC hive_epoch_fmt "$1" +%Y-%m-%dT%H:%M:%SZ; }
far=$(iso $((now + 4 * 86400))); soon=$(iso $((now + 3600)))   # weekly resets: outside / inside the 24h grace window
INBOX=$T/state/msg-inbox.log
usage() { echo "$1|$2|USAGE|$3% $4% $5 r5=${6:-$soon} agents=1"; }   # usage <epoch> <handle> <5h> <7d> <7d reset> [5h reset]
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
tm() { rm -f "$T/state/triagemaster"; HIVE_ACCOUNT=$1 bash "$AG/hive-succession.sh" ${2:-}; }
fresh=$((now - 600)); stale=$((now - 7 * 3600))

# 1-6 run as dave (rank 4, no snapshot of its own), so ranks 1-3 all come from the inbox
# 1 rank 1 under its 85% weekly stop keeps the role
{ usage $fresh alice 10 50 "$far"; usage $fresh bob 10 20 "$far"; usage $fresh carol 5 10 "$far"; } > "$INBOX"
check "under 85%" "$(tm dave)" alice
# 2 rank 1 at 85%, reset far: role passes to rank 2; an older line for the same handle is ignored
{ usage $((now - 3000)) alice 10 40 "$far"; usage $fresh alice 10 85 "$far"; usage $fresh bob 10 20 "$far"; usage $fresh carol 5 10 "$far"; } > "$INBOX"
check "at 85%" "$(tm dave)" bob
# 3 rank 1 over its stop inside the grace window keeps it; at 100% it passes anyway
{ usage $fresh alice 10 90 "$soon"; usage $fresh bob 10 20 "$far"; usage $fresh carol 5 10 "$far"; } > "$INBOX"
check "85% in grace" "$(tm dave)" alice
{ usage $fresh alice 10 100 "$soon"; usage $fresh bob 10 20 "$far"; usage $fresh carol 5 10 "$far"; } > "$INBOX"
check "100% in grace" "$(tm dave)" bob
# 4 rank 2 stale (7h) or itself at 85%: skip to rank 3
{ usage $fresh alice 10 95 "$far"; usage $stale bob 10 20 "$far"; usage $fresh carol 5 10 "$far"; } > "$INBOX"
check "rank 2 stale" "$(tm dave)" carol
{ usage $fresh alice 10 95 "$far"; usage $fresh bob 10 86 "$far"; usage $fresh carol 5 10 "$far"; } > "$INBOX"
check "rank 2 at 85%" "$(tm dave)" carol
# 5 rank 1 stale: offline, so the next viable account holds the role
{ usage $stale alice 10 20 "$far"; usage $fresh bob 10 20 "$far"; } > "$INBOX"
check "rank 1 stale" "$(tm dave)" bob
# 6 issue #185: heard is the message's channel time (what the hub sees too), not at=: a fresh message carrying a 7h-old
# snapshot still proves the machine is up
{ usage $fresh alice 10 95 "$far"; echo "$fresh|bob|USAGE|10% 20% $far r5=$soon agents=0 at=$(iso $stale)"; usage $fresh carol 5 10 "$far"; } > "$INBOX"
check "at= stale, message fresh" "$(tm dave)" bob
# 7 own numbers come from the usage snapshot, not the inbox (the listener skips our own messages)
echo "{\"rate_limits\":{\"five_hour\":{\"used_percentage\":10,\"resets_at\":$((now + 3600))},\"seven_day\":{\"used_percentage\":100,\"resets_at\":$((now + 3600))}}}" > "$T/state/usage-snapshot.json"
usage $fresh bob 10 20 "$far" > "$INBOX"
check "own snapshot" "$(tm alice)" bob
# 8 empty inbox: backfill from the ntfy poll (since=12h), skipping our own messages, then decide
rm -f "$INBOX"; : > "$HIVE_TEST_LOG"
{ echo "{\"event\":\"open\"}"
  echo "{\"id\":\"a\",\"time\":$fresh,\"event\":\"message\",\"message\":\"alice USAGE 10% 90% $far r5=$soon agents=0\"}"
  echo "{\"id\":\"b\",\"time\":$fresh,\"event\":\"message\",\"message\":\"bob USAGE 10% 20% $far r5=$soon agents=2\"}"
  echo "{\"id\":\"c\",\"time\":$fresh,\"event\":\"message\",\"message\":\"carol HELLO carol\"}"; } > "$HIVE_TEST_NTFY"
check "backfill holder" "$(tm carol)" bob
check "backfill polled" "$(grep -c 'json?poll=1&since=12h' "$HIVE_TEST_LOG")" 1
check "backfill skips own" "$(grep -c '|carol|' "$INBOX")" 0
check "backfill lines" "$(wc -l < "$INBOX" | tr -d ' ')" 2
tm carol >/dev/null; check "fresh inbox: no second poll" "$(grep -c 'poll=1' "$HIVE_TEST_LOG")" 1
HIVE_ACCOUNT=carol bash "$AG/hive-msg.sh" backfill; check "backfill dedupes" "$(wc -l < "$INBOX" | tr -d ' ')" 2
# 9 --post: the stand-in sends TM on the channel (never GitHub); HIVE_DRY_RUN sends nothing
{ usage $fresh alice 10 95 "$far"; usage $fresh bob 10 20 "$far"; } > "$INBOX"; : > "$HIVE_TEST_LOG"
rm -f "$T/state/triagemaster"; HIVE_DRY_RUN=1 HIVE_ACCOUNT=carol bash "$AG/hive-succession.sh" --post >/dev/null
check "dry run sends nothing" "$(grep -c 'TM' "$HIVE_TEST_LOG")" 0
{ usage $fresh alice 10 95 "$far"; usage $fresh carol 10 20 "$far"; } > "$INBOX"
check "post holder" "$(tm bob --post)" carol
{ usage $fresh alice 10 95 "$far"; usage $fresh bob 10 20 "$far"; } > "$INBOX"; : > "$HIVE_TEST_LOG"
check "not the holder: no post" "$(tm carol --post)" bob
check "no TM from a non-holder" "$(grep -c TM "$HIVE_TEST_LOG")" 0
echo "{\"rate_limits\":{\"five_hour\":{\"used_percentage\":5,\"resets_at\":$((now + 3600))},\"seven_day\":{\"used_percentage\":20,\"resets_at\":$((now + 4 * 86400))}}}" > "$T/state/usage-snapshot.json"
usage $fresh alice 10 95 "$far" > "$INBOX"; echo "$now" > "$T/state/.msg-last-sent"   # bob was heard: it sent a message
echo alice > "$T/state/triagemaster"; HIVE_ACCOUNT=bob bash "$AG/hive-succession.sh" --post >/dev/null
check "TM sent, naming the previous holder (#185)" "$(grep -c "bob TM bob until .* (from alice)" "$HIVE_TEST_LOG")" 1
: > "$HIVE_TEST_LOG"; HIVE_ACCOUNT=bob bash "$AG/hive-succession.sh" --post >/dev/null
check "no second TM while the holder is unchanged" "$(grep -c "bob TM" "$HIVE_TEST_LOG")" 0
# 10 hive-reserve.sh --dry decides from the same inbox lines (as the reserve account dave)
reserve() { HIVE_ACCOUNT=dave bash "$AG/hive-reserve.sh" --dry | sed 's/ *| needed=\([01]\).*/ needed=\1/'; }
{ usage $fresh alice 10 50 "$far"; usage $fresh bob 10 20 "$far"; usage $fresh carol 5 10 "$far"; } > "$INBOX"
check "reserve all able" "$(reserve)" "alice:able bob:able carol:able needed=0"
{ usage $fresh alice 10 85 "$far"; usage $stale bob 10 20 "$far"; usage $fresh carol 100 10 "$far" "$(iso $((now + 7200)))"; } > "$INBOX"
check "reserve unable" "$(reserve)" "alice:unable bob:unable carol:unable needed=1"
{ usage $fresh alice 10 95 "$soon"; usage $fresh bob 10 20 "$far"; usage $fresh carol 5 10 "$far"; } > "$INBOX"
check "reserve grace" "$(reserve)" "alice:able bob:able carol:able needed=0"
# 11 no fresh channel data -> no decision: reserve exits quietly, succession keeps the current holder
nodec() { rm -f "$T/state/triagemaster"; echo bob > "$T/state/triagemaster"; HIVE_ACCOUNT=dave bash "$AG/hive-succession.sh"; }
# A: no channel configured, empty inbox
mv "$T/state/msg.conf" "$T/conf.bak"; rm -f "$INBOX" "$T/state/.msg-backfill-last"
check "A reserve no decision" "$(reserve)" "no fresh channel data: no decision"
check "A succession keeps holder" "$(nodec)" bob
mv "$T/conf.bak" "$T/state/msg.conf"
# B: listener down; a backfill 10 min ago found nothing new; newest peer USAGE now 6h05m old
old=$((now - 6 * 3600 - 300))
{ usage $old alice 10 95 "$far"; usage $old bob 10 20 "$far"; usage $old carol 5 10 "$far"; } > "$INBOX"
touch "$T/state/.msg-backfill-last"; : > "$HIVE_TEST_LOG"
check "B reserve no decision" "$(reserve)" "no fresh channel data: no decision"
check "B succession keeps holder" "$(nodec)" bob
check "B rate-limited: no poll" "$(grep -c 'poll=1' "$HIVE_TEST_LOG")" 0
# B2: same inbox, 15 min later (stamp gone): backfill polls again, finds fresh lines, merges them in time order
rm -f "$T/state/.msg-backfill-last"
check "B2 succession decides" "$(tm dave)" bob
check "B2 polled" "$(grep -c 'poll=1' "$HIVE_TEST_LOG")" 1
check "B2 inbox time-ordered" "$(cut -d'|' -f1 "$INBOX" | sort -n | tr '\n' ' ')" "$(cut -d'|' -f1 "$INBOX" | tr '\n' ' ')"
check "B2 merged" "$(wc -l < "$INBOX" | tr -d ' ')" 6
# 12 status line: peers' usage from the inbox (line 3); nothing anywhere touched issue 432
{ usage $fresh bob 12 34 "$far"; usage $stale carol 5 10 "$far"; } > "$INBOX"
HIVE_ACCOUNT=alice bash "$AG/hive-status-refresh.sh"
check "status peers" "$(sed -n 2p "$T/state/status-cache.txt")" "peers bob 5h 12% 7d 34% · carol 5h 5% 7d 10% (7h old) · dave ?"
check "no #432 call" "$(grep -c 432 "$HIVE_TEST_LOG")" 0
# 13 issues #129/#185: the role follows the TM loop's ticks (hive-tm-tick.sh -> hub -> peer-ticks.txt, in this machine's clock;
# no ntfy). A holder whose newest tick is 30 min old loses it though its beacon is fresh; the role returns on its first tick back.
PT=$T/state/peer-ticks.txt
{ usage $fresh alice 10 50 "$far"; usage $fresh bob 10 20 "$far"; usage $fresh carol 5 10 "$far"; } > "$INBOX"
rm -f "$PT" "$T/state/hub-tm.txt"
check "no ticks anywhere (an older hive): first heard" "$(tm dave)" alice
printf '# hub 1 shift 0\nalice %s\nbob %s\ncarol %s\n' $((now - 120)) $((now - 60)) $((now - 60)) > "$PT"
check "ticking: keeps the role" "$(tm dave)" alice
printf 'alice %s\nbob %s\ncarol %s\n' $((now - 1900)) $((now - 60)) $((now - 60)) > "$PT"
check "alice's loop silent 31 min: role passes down" "$(tm dave)" bob
printf 'alice %s\nbob %s\ncarol %s\n' $((now - 1500)) $((now - 60)) $((now - 60)) > "$PT"
check "alice silent 25 min: keeps the role" "$(tm dave)" alice
printf 'Alice %s\nbob %s\ncarol %s\n' $((now - 1900)) $((now - 1900)) $((now - 60)) > "$PT"
check "case-insensitive, down the queue" "$(tm dave)" carol
printf 'alice %s\nbob %s\n' $((now - 1900)) $((now - 60)) > "$PT"
check "no line for carol: bob holds the lease" "$(tm dave)" bob
printf 'alice %s\nbob %s\n' $((now - 1900)) $((now - 60)) > "$PT"; touch -t 202001010000 "$PT"
check "relay file stale: the ticks it holds still age the same" "$(tm dave)" bob
printf 'alice %s\nbob %s\ncarol %s\n' $((now - 5)) $((now - 60)) $((now - 60)) > "$PT"
check "alice ticks again: role returns" "$(tm dave)" alice
{ usage $fresh alice 10 95 "$far"; usage $fresh bob 10 20 "$far"; usage $fresh carol 5 10 "$far"; } > "$INBOX"
check "alice ticking but out of usage: still passes down" "$(tm dave)" bob
# a channel TICK (the fallback while the hub relay is down) counts like a relayed one
rm -f "$PT"; { usage $fresh alice 10 50 "$far"; usage $fresh bob 10 20 "$far"; echo "$((now - 60))|bob|TICK|ok"; } > "$INBOX"
check "channel TICK holds a lease" "$(tm dave)" bob
# the hub's verdict (hub-tm.txt) is adopted while fresh: the hub and every machine name the same holder
printf 'alice %s\nbob %s\ncarol %s\n' $((now - 60)) $((now - 60)) $((now - 60)) > "$PT"
echo carol > "$T/state/hub-tm.txt"
check "hub verdict adopted" "$(tm dave)" carol
check "verdict source recorded" "$(cut -d' ' -f1 "$T/state/.tm-verdict")" hub
echo zed > "$T/state/hub-tm.txt"
check "fresh hub verdict naming no account here: local rule" "$(tm dave)" alice
check "  recorded as local" "$(cut -d' ' -f1 "$T/state/.tm-verdict")" local
echo carol > "$T/state/hub-tm.txt"; touch -t 202001010000 "$T/state/hub-tm.txt"
echo alice > "$T/state/triagemaster"
check "stale hub verdict: no local election, the last holder stays (hub is the one source of truth)" "$(tm dave)" alice
check "stale source recorded" "$(cut -d' ' -f1 "$T/state/.tm-verdict")" "hub-stale"
check "HIVE_TM_LOCAL_RULE=1: the local rule" "$(HIVE_TM_LOCAL_RULE=1 tm dave)" alice
check "local source recorded" "$(cut -d' ' -f1-2 "$T/state/.tm-verdict")" "local leased"
rm -f "$T/state/hub-tm.txt"
# partition (no fresh relay, no channel): no new decision, but a holder that is this account steps down to a successor it can
# still see leased (a machine waking from sleep never resumes on its pre-sleep verdict)
mv "$T/state/msg.conf" "$T/conf.bak"; rm -f "$INBOX"
printf 'alice %s\nbob %s\n' $((now - 9000)) $((now - 60)) > "$PT"; touch -t 202001010000 "$PT"
echo carol > "$T/state/triagemaster"
check "partition: this account steps down" "$(HIVE_ACCOUNT=carol bash "$AG/hive-succession.sh")" bob
echo carol > "$T/state/triagemaster"
check "partition: a peer's view keeps the holder" "$(HIVE_ACCOUNT=dave bash "$AG/hive-succession.sh")" carol
mv "$T/conf.bak" "$T/state/msg.conf"; rm -f "$PT"
echo "beacon-channel: $pass passed, $fail failed"; [ "$fail" = 0 ]
