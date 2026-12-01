#!/bin/bash
# Offline test for issue #214 and the hub as the one source of truth (2026-12-01: a machine with a stale hub verdict never elects;
# it keeps the last holder and steps down if that was itself). Original #214 notes: a lower account that lost its hub relay (peer-ticks.txt and hub-tm.txt aged past TM_RELAY_FRESH_SECS) but
# still has the channel must not elect itself while a higher account holds the role (its beacons are hub-only, so the channel
# shows it only through an old tick). Two fixes: the stale-relay machine keeps the previous holder while it is eligible (the
# "incumbent" fact of the shared rule), and a fresh-relay holder sends a channel TICK every TM_TICK_HOLDER_SECS so ntfy-only
# machines see its lease. bob is the higher account, alice the lower. Stub curl/gh, scratch state, no network.
#   bash tools/agents/tests/tm-split-brain.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-splitbrain-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" "STUDIO_REPO=example/studio" || exit 1
mkdir -p "$T/bin" "$T/state" "$T/studio"
printf '#!/bin/bash\ncase " $* " in *" -K "*) cat >/dev/null;; esac; echo "curl $*" >> "$HIVE_TEST_LOG"; case " $* " in *healthz*) printf "%%s" "${HUB_HEALTH:-200}"; exit 0;; esac; for a in "$@"; do [ "$a" = -w ] && printf 200; done; exit 0\n' > "$T/bin/curl"
printf '#!/bin/bash\ncase "$*" in "pr list"*) echo "[]";; *) exit 1;; esac\n' > "$T/bin/gh"
chmod +x "$T/bin/gh" "$T/bin/curl"; hive_stub_jq "$T/bin"
git init -q "$T/root"; git -C "$T/root" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
export HUB_URL=http://hub.test PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state HIVE_STUDIO_CACHE=$T/studio REPO_PATH=$T/root HIVE_TEST_LOG=$T/calls.log HIVE_PAUSE_FILE=$T/no-pause
hive_require_stub "$T/bin" gh curl
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
S=$T/state; INBOX=$S/msg-inbox.log; PT=$S/peer-ticks.txt; HT=$S/hub-tm.txt; : > "$HIVE_TEST_LOG"
echo "HIVE_MSG_TOPIC=hive-testtopic" > "$S/msg.conf"
env_do() { HIVE_ACCOUNT=$1 bash -c '. "$1/hive-env.sh" || exit 1; eval "$2"' _ "$AG" "$2"; }
now=$(date +%s)
iso() { env_do alice "TZ=UTC hive_epoch_fmt $1 +%Y-%m-%dT%H:%M:%SZ"; }
far=$(iso $((now + 4 * 86400))); r5=$(iso $((now + 3600)))
usage() { echo "$1|$2|USAGE|10% 20% $far r5=$r5 agents=1"; }
printf '# queue\nbob=on\nalice=on\n' > "$T/studio/accounts-active.conf"
succ() { HIVE_ACCOUNT=$1 bash "$AG/hive-succession.sh" 2>/dev/null; }
age() { touch -t "$(env_do alice "hive_fmt $((now - $2)) +%Y%m%d%H%M.%S")" "$1"; }   # age <file> <seconds>

# alice's machine 31+ min into bob's hub-only reign: the relay died 40 min ago, bob's last relayed tick is 40 min old, the channel
# is fresh (carol beacons on it), bob's last channel message was a USAGE 50 min ago (hub-only since), alice itself is healthy
printf '# queue\nbob=on\nalice=on\ncarol=on\n' > "$T/studio/accounts-active.conf"
touch "$S/.triage-watch-alive" "$S/msg-status.json"
setup() {
  { usage $((now - ${1:-3000})) bob; usage $((now - 60)) carol; } > "$INBOX"
  printf '# hub %s shift 0\nbob %s\n' $((now - 2400)) $((now - 2400)) > "$PT"; age "$PT" 2400
  echo bob > "$HT"; age "$HT" 2400
  echo bob > "$S/triagemaster"; date +%s > "$S/.msg-last-sent"; echo $((now - 30)) > "$S/.msg-last-tick"   # alice sent its own channel TICK
}
setup
check "stale relay, bob eligible: alice does not elect itself" "$(succ alice)" bob
check "  .tm-verdict says the hub verdict is stale (no local election)" "$(cut -d' ' -f1 "$S/.tm-verdict")" "hub-stale"
check "  carol (alice's twin) does not either" "$(succ carol)" bob
# the hub is the one source of truth (2026-12-01): even with bob unheard 83 min, alice never elects itself; the hub moves the role
setup 5000; printf '# hub %s shift 0\nbob %s\n' $((now - 5000)) $((now - 5000)) > "$PT"; age "$PT" 2400
check "bob unheard 83 min, stale hub verdict: alice still does not take the role" "$(succ alice)" bob
# the holder whose own relay went stale steps down (the hub cannot see its ticks and moves the role)
setup; echo alice > "$S/triagemaster"
check "alice held the role and its relay is stale: it steps down" "$(succ alice)" bob
# stepping down picks an eligible successor: bob at its weekly stop is skipped for carol
setup; echo alice > "$S/triagemaster"; { echo "$((now - 60))|bob|USAGE|10% 100% $far r5=$r5 agents=1"; usage $((now - 60)) carol; } > "$INBOX"
check "the holder steps down past an account at its stop" "$(succ alice)" carol
# the hub itself unreachable 30+ min (setup ages the verdict 40 min): every machine falls back to the local rule
setup 5000; printf '# hub %s shift 0\nbob %s\n' $((now - 5000)) $((now - 5000)) > "$PT"; age "$PT" 2400
# (no automatic fallback: alice cannot tell "hub down" from "my route to the hub is down", and electing itself made two TMs)
: > "$HIVE_TEST_LOG"; rm -f "$S/.hub-down-fired" "$S/.hub-down-checked"
check "hub unreachable 40 min: still no local election" "$(HUB_HEALTH=000 HIVE_ACCOUNT=alice bash "$AG/hive-succession.sh" --post 2>/dev/null)" bob
check "  one FIRE says so" "$(grep -c 'FIRE' "$HIVE_TEST_LOG")" 1
HUB_HEALTH=000 HIVE_ACCOUNT=alice bash "$AG/hive-succession.sh" --post >/dev/null 2>&1
check "  only once per outage" "$(grep -c 'FIRE' "$HIVE_TEST_LOG")" 1
: > "$HIVE_TEST_LOG"; rm -f "$S/.hub-down-fired" "$S/.hub-down-checked"
HUB_HEALTH=200 HIVE_ACCOUNT=alice bash "$AG/hive-succession.sh" --post >/dev/null 2>&1
check "  no FIRE while the hub answers (this machine's runner is the problem)" "$(grep -c 'FIRE' "$HIVE_TEST_LOG")" 0
: > "$HIVE_TEST_LOG"; HUB_HEALTH=200 HIVE_ACCOUNT=alice bash "$AG/hive-succession.sh" --post >/dev/null 2>&1
check "  the hub is probed at most every 10 min" "$(grep -c 'healthz' "$HIVE_TEST_LOG")" 0
# no HUB_URL (not hub-connected, e.g. private mode) with a leftover hub-tm.txt: the local rule
setup 5000; printf '# hub %s shift 0\nbob %s\n' $((now - 5000)) $((now - 5000)) > "$PT"; age "$PT" 2400
check "leftover hub-tm.txt without HUB_URL: the local rule" "$(HUB_URL= succ alice)" alice
# the emergency switch brings back the local rule
setup 5000; printf '# hub %s shift 0\nbob %s\n' $((now - 5000)) $((now - 5000)) > "$PT"; age "$PT" 2400
check "HIVE_TM_LOCAL_RULE=1: the old local rule (alice takes it)" "$(HIVE_TM_LOCAL_RULE=1 succ alice)" alice
# a fresh relay keeps the old behaviour: the hub verdict (bob) is adopted, and with no verdict the leased account wins
setup; touch "$PT"; touch "$HT"
check "fresh relay: the hub verdict is adopted" "$(succ alice)" bob
setup; touch "$PT"; rm -f "$HT"
check "fresh relay, no verdict: the local rule (bob stale, alice leased) names alice" "$(env_do alice 'hive_tm_eval; echo $tm_holder')" alice
# no relay file at all (an old runner): no incumbent, the plain rule applies
setup; rm -f "$PT" "$HT"
check "no peer-ticks.txt (old runner): the plain rule, alice leased by its own tick" "$(succ alice)" alice
rm -f "$S/.msg-last-tick"

# (a) the fresh-relay holder's channel TICK, so an ntfy-only machine sees the lease
healthy() { touch "$S/.triage-watch-alive" "$S/msg-status.json"; rm -f "$S/throttled"; }
healthy; : > "$HIVE_TEST_LOG"; rm -f "$S/.msg-last-tick"
# every peer fresh on the hub: it sees the lease there, so no ntfy message (quota, TM review)
{ usage $((now - 60)) alice; } > "$INBOX"; printf '# hub %s shift 0\nbob %s\nalice %s\n' "$now" $((now - 20)) $((now - 20)) > "$PT"; echo bob > "$HT"; echo bob > "$S/triagemaster"
HIVE_ACCOUNT=bob bash "$AG/hive-tm-tick.sh"
check "holder, every peer fresh on the hub: no channel TICK" "$(grep -c ' TICK ok' "$HIVE_TEST_LOG")" 0
# alice is ntfy-only: stale on the hub relay, heard on the channel a minute ago
printf '# hub %s shift 0\nbob %s\nalice %s\n' "$now" $((now - 20)) $((now - 900)) > "$PT"
HIVE_ACCOUNT=bob bash "$AG/hive-tm-tick.sh"
check "holder, a peer ntfy-only: one channel TICK" "$(grep -c ' TICK ok' "$HIVE_TEST_LOG")" 1
HIVE_ACCOUNT=bob bash "$AG/hive-tm-tick.sh"
check "  not again within TM_TICK_HOLDER_SECS" "$(grep -c ' TICK ok' "$HIVE_TEST_LOG")" 1
echo $(( $(date +%s) - 1600 )) > "$S/.msg-last-tick"
HIVE_ACCOUNT=bob bash "$AG/hive-tm-tick.sh"
check "  again once 25 min passed" "$(grep -c ' TICK ok' "$HIVE_TEST_LOG")" 2
: > "$HIVE_TEST_LOG"; rm -f "$S/.msg-last-tick"; echo alice > "$HT"; echo alice > "$S/triagemaster"
HIVE_ACCOUNT=bob bash "$AG/hive-tm-tick.sh"
check "non-holder, fresh relay: no channel TICK" "$(grep -c ' TICK ok' "$HIVE_TEST_LOG")" 0
# with the TICK on the channel, the stale-relay machine sees bob leased (the rule itself, no incumbent needed)
setup; echo "$((now - 100))|bob|TICK|ok" >> "$INBOX"
check "bob's channel TICK is a lease on alice's machine" "$(env_do alice 'hive_tm_eval; echo $tm_holder $tm_reason')" "bob leased"

echo "tm-split-brain: $pass passed, $fail failed"
[ "$fail" = 0 ]
