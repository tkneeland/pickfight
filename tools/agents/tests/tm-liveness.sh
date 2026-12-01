#!/bin/bash
# Offline test for issue #185: one triagemaster rule everywhere. Part 1 runs the shared vectors (tm-liveness-vectors.json, also
# run by hub/test/tmliveness.test.ts) through hive-tm-liveness.sh. Part 2 checks what feeds it on a machine (hive_tm_facts:
# inbox, own-sent log, hub-relayed ticks, own tick, usage stops) and what hive-succession.sh does with the verdict (hub
# verdict adopted, partition rule, the TM notice on a handover). No network.   bash tools/agents/tests/tm-liveness.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-tmlive-test.XXXXXX") || exit 1
hive_test_guard
V="$(cd "$(dirname "$0")" && pwd)/tm-liveness-vectors.json"
hive_fixture "$T" "STUDIO_REPO=example/studio" || exit 1
mkdir -p "$T/bin" "$T/state" "$T/studio"
printf '#!/bin/bash\ncase " $* " in *" -K "*) cat >/dev/null;; esac; echo "curl $*" >> "$HIVE_TEST_LOG"; for a in "$@"; do [ "$a" = -w ] && printf 200; done; exit 0\n' > "$T/bin/curl"
printf '#!/bin/bash\ncase "$*" in "pr list"*) echo "[]";; *) exit 1;; esac\n' > "$T/bin/gh"
chmod +x "$T/bin/gh" "$T/bin/curl"; hive_stub_jq "$T/bin"
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state HIVE_STUDIO_CACHE=$T/studio HIVE_TEST_LOG=$T/calls.log
hive_require_stub "$T/bin" gh curl
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }

# ---- 1 the shared vectors ----------------------------------------------------------------------------------------------
n=$(jq '.cases | length' "$V")
i=0
while [ "$i" -lt "$n" ]; do
  facts=$(jq -r --argjson i "$i" '.now as $now | .cases[$i] as $c |
    "now \($now)",
    (if $c.incumbent then "incumbent \($c.incumbent)" else empty end),
    (if $c.takeover then "takeover \($c.takeover.holder) \($now - $c.takeover.atAgo) \($now + $c.takeover.untilIn)" else empty end),
    ($c.queue[] | "acct \(.handle) \(if .heardAgo == null then "-" else $now - .heardAgo end) \(if .tickAgo == null then "-" else $now - .tickAgo end) \(if .stopIn == 0 then 0 else $now + .stopIn end) \(if .throttled then 1 else 0 end) \(if .noAccess then 0 else 1 end)")' "$V")
  name=$(jq -r --argjson i "$i" '.cases[$i].name' "$V")
  want=$(jq -r --argjson i "$i" '.cases[$i].want | "\(.holder // "-") \(.reason)"' "$V")
  got=$(printf '%s\n' "$facts" | bash "$AG/hive-tm-liveness.sh")
  check "vector: $name" "$got" "$want"
  i=$((i + 1))
done

# ---- 2 on a machine ------------------------------------------------------------------------------------------------------
git init -q "$T/root"; git -C "$T/root" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
export REPO_PATH=$T/root HIVE_PAUSE_FILE=$T/no-pause
S=$T/state; INBOX=$S/msg-inbox.log; PT=$S/peer-ticks.txt; : > "$HIVE_TEST_LOG"
echo "HIVE_MSG_TOPIC=hive-testtopic" > "$S/msg.conf"
env_do() { HIVE_ACCOUNT=$1 bash -c '. "$1/hive-env.sh" || exit 1; eval "$2"' _ "$AG" "$2"; }
now=$(date +%s)
iso() { env_do alice "TZ=UTC hive_epoch_fmt $1 +%Y-%m-%dT%H:%M:%SZ"; }
far=$(iso $((now + 4 * 86400))); r5=$(iso $((now + 3600)))
usage() { echo "$1|$2|USAGE|${3:-10}% ${4:-20}% $far r5=$r5 agents=1"; }
printf '# queue\nalice=on\nbob=on\ncarol=on\n' > "$T/studio/accounts-active.conf"
succ() { HIVE_ACCOUNT=$1 bash "$AG/hive-succession.sh" ${2:-} 2>/dev/null; }
healthy() { touch "$S/.triage-watch-alive" "$S/msg-status.json"; rm -f "$S/throttled"; }

# 2a hive_tm_facts: heard from any channel message (CR, case), ticks from the hub relay or a channel TICK, stops from USAGE
{ usage $((now - 600)) alice; printf '%s|BOB|HELLO|bob\r\n' $((now - 300)); echo "$((now - 120))|carol|TICK|ok"; usage $((now - 60)) carol 10 100; } > "$INBOX"
printf '# hub %s shift 0\nalice %s\n' "$now" $((now - 90)) > "$PT"
f=$(env_do dave 'hive_tm_facts' | grep '^acct')
check "facts: alice heard by USAGE, ticked via the hub" "$(echo "$f" | awk '$2=="alice"{print ($3=='$((now - 600))'), ($4=='$((now - 90))'), $5}')" "1 1 0"
check "facts: bob heard (CR, case), no tick" "$(echo "$f" | awk '$2=="bob"{print ($3=='$((now - 300))'), $4}')" "1 -"
check "facts: carol ticked on the channel, at its weekly stop" "$(echo "$f" | awk '$2=="carol"{print ($4=='$((now - 120))'), ($5 != 0)}')" "1 1"
check "facts: except drops an account" "$(env_do dave 'hive_tm_facts alice' | grep -c '^acct alice')" 0

# 2b own facts: self heard is the own-sent log, self tick is the hub relay or the own channel TICK, never the local tm-tick file
: > "$INBOX"; rm -f "$PT"; date +%s > "$S/tm-tick"; echo $((now - 30)) > "$S/.msg-last-sent"
check "self: a local tm-tick alone is no lease" "$(env_do alice 'hive_tm_facts' | awk '$2=="alice"{print $4}')" "-"
echo $((now - 40)) > "$S/.msg-last-tick"
check "self: its own channel TICK is" "$(env_do alice 'hive_tm_facts' | awk '$2=="alice"{print ($4=='$((now - 40))')}')" 1
rm -f "$S/.msg-last-tick" "$S/.msg-last-sent" "$S/tm-tick"

# 2c hive-tm-tick.sh writes tm-tick only when the TM loop is healthy, and says why not
rm -f "$S/.triage-watch-alive" "$S/msg-status.json" "$S/.tm-pass-start"
check "tick: no watcher, no tick" "$(HIVE_ACCOUNT=alice bash "$AG/hive-tm-tick.sh" --why)" "no tick: no triage watcher heartbeat in 15 min and no headless pass running"
check "tick: the reason is kept for tm-check" "$(cat "$S/.tm-tick-why")" "no triage watcher heartbeat in 15 min and no headless pass running"
check "tick: none written" "$([ -f "$S/tm-tick" ] && echo yes || echo no)" no
touch "$S/.tm-pass-start"
check "tick: a headless pass running counts, but the channel supervisor is down" "$(HIVE_ACCOUNT=alice bash "$AG/hive-tm-tick.sh" --why)" "no tick: the channel supervisor is not running (msg-status.json stale)"
healthy; touch "$S/throttled"
check "tick: throttled (#179), no tick" "$(HIVE_ACCOUNT=alice bash "$AG/hive-tm-tick.sh" --why)" "no tick: this machine is throttled (#179)"
healthy; touch "$HIVE_PAUSE_FILE"
check "tick: paused on purpose, no tick" "$(HIVE_ACCOUNT=alice bash "$AG/hive-tm-tick.sh" --why)" "no tick: the TM session is paused on purpose"
rm -f "$HIVE_PAUSE_FILE"
echo '{"rate_limits":{"seven_day":{"used_percentage":100,"resets_at":'$((now + 86400))'},"five_hour":{"used_percentage":5,"resets_at":'$((now + 3600))'}}}' > "$S/usage-snapshot.json"
check "tick: at its own weekly stop, no tick" "$(HIVE_ACCOUNT=alice bash "$AG/hive-tm-tick.sh" --why)" "no tick: at its own 5h or weekly stop"
rm -f "$S/usage-snapshot.json"
HIVE_ACCOUNT=alice bash "$AG/hive-tm-tick.sh" --why >/dev/null
check "tick: healthy writes tm-tick" "$([ "$(( $(cat "$S/tm-tick" 2>/dev/null || echo 0) - now ))" -ge 0 ] && echo yes)" yes
check "tick: and clears the reason" "$([ -f "$S/.tm-tick-why" ] && echo yes || echo no)" no

# 2d the channel TICK fallback: only with a stale hub relay, at most every 20 min, and only when this account is needed
healthy; : > "$HIVE_TEST_LOG"; rm -f "$S/.msg-last-tick"
{ usage $((now - 60)) bob; usage $((now - 60)) carol; } > "$INBOX"; echo $((now - 10)) > "$S/.msg-last-sent"
printf '# hub %s shift 0\nalice %s\nbob %s\n' "$now" $((now - 30)) $((now - 30)) > "$PT"
HIVE_ACCOUNT=alice bash "$AG/hive-tm-tick.sh"
check "fallback: a fresh hub relay: only the holder sends, one heartbeat TICK (#214)" "$(grep -c ' TICK ok' "$HIVE_TEST_LOG")" 1
: > "$HIVE_TEST_LOG"; rm -f "$S/.msg-last-tick"
HIVE_ACCOUNT=bob bash "$AG/hive-tm-tick.sh"
check "fallback: a fresh hub relay, not the holder: nothing on the channel" "$(grep -c ' TICK ok' "$HIVE_TEST_LOG")" 0
rm -f "$S/.msg-last-tick"
touch -t "$(env_do alice "hive_fmt $((now - 1200)) +%Y%m%d%H%M.%S")" "$PT"
HIVE_ACCOUNT=alice bash "$AG/hive-tm-tick.sh"
check "fallback: relay stale, alice is the holder: one channel TICK" "$(grep -c ' TICK ok' "$HIVE_TEST_LOG")" 1
check "fallback: the own TICK is logged" "$([ -s "$S/.msg-last-tick" ] && echo yes)" yes
HIVE_ACCOUNT=alice bash "$AG/hive-tm-tick.sh"
check "fallback: rate-limited to one per 20 min" "$(grep -c ' TICK ok' "$HIVE_TEST_LOG")" 1
# carol (below alice and bob, both leased) is not needed; challenged by dave's channel TICK below it, it answers
rm -f "$S/.msg-last-tick"; : > "$HIVE_TEST_LOG"; echo $((now - 10)) > "$S/.msg-last-sent"
{ usage $((now - 60)) alice; echo "$((now - 100))|alice|TICK|ok"; usage $((now - 60)) bob; echo "$((now - 100))|bob|TICK|ok"; } > "$INBOX"
HIVE_ACCOUNT=carol bash "$AG/hive-tm-tick.sh"
check "fallback: a lower, unneeded account stays quiet" "$(grep -c ' TICK ok' "$HIVE_TEST_LOG")" 0
printf '# queue\nalice=on\nbob=on\ncarol=on\ndave=on\n' > "$T/studio/accounts-active.conf"
echo "$((now - 50))|dave|TICK|ok" >> "$INBOX"
HIVE_ACCOUNT=carol bash "$AG/hive-tm-tick.sh"
check "fallback: it answers a lower account's channel TICK (no split on a hub outage)" "$(grep -c ' TICK ok' "$HIVE_TEST_LOG")" 1
printf '# queue\nalice=on\nbob=on\ncarol=on\n' > "$T/studio/accounts-active.conf"
rm -f "$S/.msg-last-tick" "$S/.msg-last-sent"

# 2e replay of the 11-28 incident on a machine: alice (the holder) went dark; its last message 3h ago, no tick since. bob's
# machine used to keep it (its runner ignored presence), the hub kept it 6h. Now both evaluate the same facts and agree.
{ usage $((now - 10800)) alice; usage $((now - 120)) bob; usage $((now - 120)) carol; } > "$INBOX"
printf '# hub %s shift 0\nalice %s\nbob %s\ncarol %s\n' "$now" $((now - 10800)) $((now - 40)) $((now - 40)) > "$PT"
echo alice > "$S/triagemaster"; rm -f "$S/hub-tm.txt"
check "11-28: carol's machine moves the role to bob" "$(succ carol)" bob
echo alice > "$S/triagemaster"
check "11-28: dave's machine (same facts) agrees" "$(succ dave)" bob
check "11-28: the verdict is local (no hub verdict yet)" "$(cut -d' ' -f1,2 "$S/.tm-verdict")" "local leased"
printf 'bob\n' > "$S/hub-tm.txt"
check "11-28: with the hub's verdict relayed, every machine adopts it" "$(succ carol)" bob
check "11-28: .tm-verdict says hub" "$(cut -d' ' -f1 "$S/.tm-verdict")" hub
# split-brain guard: bob's machine with a slightly different view (it has not seen carol's newest tick) still adopts the hub
printf '# hub %s shift 0\nalice %s\nbob %s\n' "$now" $((now - 10800)) $((now - 40)) > "$PT"
check "11-28: a machine with a partial view still follows the hub" "$(succ bob)" bob
# bob's tick never reaches the hub (old runner): alice back with a fresh tick wins the role back on the hub's next verdict
printf 'alice\n' > "$S/hub-tm.txt"
check "11-28: a recovered higher account takes the role back" "$(succ carol)" alice

# 2f the TM notice on a handover names the previous holder, once
echo carol > "$S/triagemaster"; : > "$HIVE_TEST_LOG"; date +%s > "$S/.msg-last-sent"
printf 'alice\n' > "$S/hub-tm.txt"
succ alice --post >/dev/null
check "notice: TM alice ... (from carol)" "$(grep -c 'TM alice until .* (from carol)' "$HIVE_TEST_LOG")" 1
succ alice --post >/dev/null
check "notice: not repeated" "$(grep -c 'TM alice until' "$HIVE_TEST_LOG")" 1
rm -f "$S/hub-tm.txt" "$S/.msg-last-sent"

# 2g hive-tm-check.sh: the liveness lines
echo bob > "$S/triagemaster"; echo "hub leased $now" > "$S/.tm-verdict"; rm -f "$S/.tm-tick-why"
printf '# hub %s shift 0\nbob %s\n' "$now" $((now - 600 * 2)) > "$PT"; date +%s > "$S/tm-tick"
out=$(HIVE_ACCOUNT=bob HIVE_TM_CHECK_SKIP_PROCS=1 bash "$AG/hive-tm-check.sh" 2>&1)
check "tm-check: reports where the verdict came from" "$(echo "$out" | grep -c '^INFO TM verdict from hub (leased); holder bob last ticked 20 min ago')" 1
check "tm-check: the holder ticks locally but the hub has not seen it for 20 min: FAIL" "$(echo "$out" | grep -c "^FAIL this account ticks locally but its tick is not reaching")" 1
printf '# hub %s shift 0\nbob %s\n' "$now" $((now - 60)) > "$PT"
out=$(HIVE_ACCOUNT=bob HIVE_TM_CHECK_SKIP_PROCS=1 bash "$AG/hive-tm-check.sh" 2>&1)
check "tm-check: a tick that reaches the hub passes" "$(echo "$out" | grep -c '^PASS TM tick reaches the hub')" 1
rm -f "$PT"; echo "the channel supervisor is not running (msg-status.json stale)" > "$S/.tm-tick-why"
out=$(HIVE_ACCOUNT=bob HIVE_TM_CHECK_SKIP_PROCS=1 bash "$AG/hive-tm-check.sh" 2>&1)
check "tm-check: an old runner (no peer-ticks.txt) is a WARN" "$(echo "$out" | grep -c '^WARN this machine has no peer-ticks.txt')" 1
check "tm-check: why this account is not ticking" "$(echo "$out" | grep -c '^INFO this account is not ticking: the channel supervisor')" 1

echo "tm-liveness: $pass passed, $fail failed"
[ "$fail" = 0 ]
