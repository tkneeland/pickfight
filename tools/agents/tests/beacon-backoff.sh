#!/bin/bash
# Regression test for claude-hive #219 (red-team #191): a crash-looping daemon's supervisor backed off in silence, so the hub light
# stayed green. Now windows/hive-supervise.sh records $HIVE_STATE/backoff-<kind> ("<since> <until>") and hive-beacon.sh carries the
# live ones, older than BACKOFF_SHOW_SECS (180), as bo=<kind>@<since>,... on the USAGE line (hub/src/shared/health.ts does the colours).
# Scratch state, curl and gh stubs, HIVE_NOW pins the clock. No network.   bash tools/agents/tests/beacon-backoff.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-bo-test.XXXXXX") || exit 1; trap 'rm -rf "$T"' EXIT
hive_fixture "$T" || exit 1
mkdir -p "$T/bin" "$T/state"
printf '%s\n' '#!/bin/bash' 'echo "curl $* | $(cat | tr "\n" " ")" >> "$HIVE_TEST_LOG"; w=""; while [ $# -gt 0 ]; do [ "$1" = -w ] && w=$2; shift; done; [ -n "$w" ] && printf 200; exit 0' > "$T/bin/curl"
chmod +x "$T/bin/curl"; hive_noop_stub "$T/bin" gh; hive_stub_jq "$T/bin"
git init -q "$T/repo"
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state REPO_PATH=$T/repo HIVE_ACCOUNT=alice WATCH_PEERS=bob HIVE_TEST_LOG=$T/calls.log HIVE_READY_REFRESH=0
S=$T/state; base=1794663000
echo "HIVE_MSG_TOPIC=hive-testtopic" > "$S/msg.conf"
printf '{"rate_limits":{"five_hour":{"used_percentage":10,"resets_at":%s},"seven_day":{"used_percentage":20,"resets_at":%s}}}' $((base + 10000)) $((base + 400000)) > "$S/usage-snapshot.json"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
beacon() { HIVE_NOW=$((base + $1 * 60)) bash "$AG/hive-beacon.sh" >/dev/null 2>&1; }   # beacon <minutes after base>
usage_lines() { grep -c ' USAGE ' "$T/calls.log"; true; }
last_usage() { grep ' USAGE ' "$T/calls.log" | tail -n 1; }
: > "$T/calls.log"

# 1 healthy: no bo=
beacon 0; check "healthy: USAGE sent" "$(usage_lines)" 1
case $(last_usage) in *bo=*) check "healthy: no bo=" yes no;; *) check "healthy: no bo=" no no;; esac

# 2 a 1 min old backoff is not shown yet (a blip), the marker is live
echo "$((base + 11 * 60 - 60)) $((base + 11 * 60 + 600))" > "$S/backoff-automerge"
beacon 11; check "1 min old backoff: nothing sent" "$(usage_lines)" 1

# 3 backing off for 5 min: a change, so a USAGE goes out carrying bo=automerge@<since>
since=$((base + 6 * 60)); echo "$since $((base + 50 * 60))" > "$S/backoff-automerge"
beacon 12
check "5 min backoff: USAGE sent" "$(usage_lines)" 2
case $(last_usage) in *" bo=automerge@$since"*) check "5 min backoff: bo=automerge@since" ok ok;; *) check "5 min backoff: bo=automerge@since ($(last_usage))" no ok;; esac

# 4 unchanged kind set later: not resent before the hourly keepalive
beacon 30; check "same backoff, 30 min: not resent" "$(usage_lines)" 2

# 5 a second daemon joins: sorted by name, both listed
echo "$((base + 20 * 60)) $((base + 47 * 60))" > "$S/backoff-voice"; echo "$since $((base + 47 * 60))" > "$S/backoff-automerge"
beacon 45
case $(last_usage) in *" bo=automerge@$since,voice@$((base + 20 * 60))"*) check "two daemons listed" ok ok;; *) check "two daemons listed ($(last_usage))" no ok;; esac

# 6 recovered: the markers lapse 2 min after `until`; bo= goes away and that change is sent
beacon 60
case $(last_usage) in *bo=*) check "recovered: bo= dropped" yes no;; *) check "recovered: bo= dropped" no no;; esac
check "recovered: the change was sent" "$(usage_lines)" 4

# 7 the supervisor writes the marker, and keeps `since` across back-to-back waits (one episode)
# a stub for hive-throttle.sh crash: always a 1 s wait
printf '%s\n' '#!/bin/bash' '[ "$1" = crash ] && echo 1; exit 0' > "$AG/hive-throttle.sh"
rm -f "$S"/backoff-* "$S"/supervise-*.pid
hive_pidlock() { :; }
( KIND=automerge; . "$AG/hive-env.sh"; HIVE_DIR=$AG
  eval "$(sed -n '/^status() {/,/^KIND=\${1:-}/p' "$AG/windows/hive-supervise.sh" | sed '$d')"
  now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
  backoff; first=$(cat "$S/backoff-automerge"); backoff
  echo "$first" > "$T/first"; cat "$S/backoff-automerge" > "$T/second" ) >/dev/null 2>&1
read -r s1 u1 < "$T/first"; read -r s2 u2 < "$T/second"
case $s1$u1$s2$u2 in ''|*[!0-9]*) check "supervisor: marker is two epochs" bad ok;; *) check "supervisor: marker is two epochs" ok ok;; esac
check "supervisor: since kept across back-to-back waits" "$s2" "$s1"
[ "$u2" -ge "$u1" ]; check "supervisor: until moves on" "$?" 0
grep -q '"backoff"' "$S/automerge-status.json" 2>/dev/null; check "supervisor: status backoff still written" "$?" 0
[ $fail = 0 ] && echo "beacon-backoff: $pass passed" || { echo "beacon-backoff: $fail FAILED, $pass passed"; exit 1; }
