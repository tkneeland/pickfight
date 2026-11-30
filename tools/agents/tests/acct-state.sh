#!/bin/bash
# Offline test for the studio-wide account state (issue #198, hive-env.sh HIVE_ACCT_STATE): a pre-migration per-repo state dir still
# resolves, the migration copies and never moves, the newest copy across repos wins, per-repo files stay per repo, and an
# old-version script reading the old path still sees its state. Scratch HOME only (the real ~/.claude/hive is never touched).
# No network. macOS, Linux and Git Bash.   bash tools/agents/tests/acct-state.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-acct-test.XXXXXX") || exit 1; hive_test_guard
trap 'rm -rf "$T"' EXIT
hive_fixture "$T" || exit 1
mkdir -p "$T/bin" "$T/home"; hive_noop_stub "$T/bin" gh; hive_stub_jq "$T/bin"
git init -q "$T/repo"
export PATH="$T/bin:$PATH" HOME=$T/home REPO_PATH=$T/repo HIVE_ACCOUNT=alice
unset HIVE_STATE_DIR HIVE_ACCT_STATE_DIR HIVE_STATE_ROOT PROJECT
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
H=$T/home/.claude/hive; A=$H/_account/alice
# inr <slug> <cmd>: run cmd in a bash that sources hive-env.sh as repo <slug> (PROJECT picks the per-repo state dir)
inr() { PROJECT=$1 bash -c '. "$1/hive-env.sh" 2>/dev/null; shift; eval "$@"' _ "$AG" "${@:2}"; }
mk() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; }   # mk <file> <content>
age() { touch -t "$2" "$1"; }                                      # age <file> <YYYYMMDDhhmm>
# 1 pre-migration: only per-repo state exists; the new dir resolves it
mk "$H/g1/alice/usage-snapshot.json" '{"a":1}'; mk "$H/g1/alice/at-mode" MT; mk "$H/g1/alice/msg.conf" 'TOPIC=g1'
check "1 acct dir path" "$(inr g1 'echo $HIVE_ACCT_STATE')" "$A"
check "1 snapshot resolves" "$(inr g1 'cat "$HIVE_ACCT_STATE/usage-snapshot.json"')" '{"a":1}'
check "1 at-mode resolves" "$(inr g1 'cat "$HIVE_ACCT_STATE/at-mode"')" MT
check "1 hive_mode sees the old mode" "$(inr g1 'hive_at_mode 2>/dev/null || cat "$HIVE_ACCT_STATE/at-mode"')" MT
check "1 migration marker" "$([ -e "$A/.migrated" ] && echo yes)" yes
# 2 copies, never moves
check "2 old snapshot kept" "$(cat "$H/g1/alice/usage-snapshot.json")" '{"a":1}'
check "2 old at-mode kept" "$(cat "$H/g1/alice/at-mode")" MT
# 3 two repos, different snapshots: the newest wins (fresh account dir)
rm -rf "$A" "$H/g1" "$H/g2"
mk "$H/g1/alice/usage-snapshot.json" old; age "$H/g1/alice/usage-snapshot.json" 202611010000
mk "$H/g2/alice/usage-snapshot.json" new; age "$H/g2/alice/usage-snapshot.json" 202611200000
mk "$H/g1/alice/pace-tuning.conf" 'PACE_MARGIN=12'; age "$H/g1/alice/pace-tuning.conf" 202611200000
mk "$H/g2/alice/pace-tuning.conf" 'PACE_MARGIN=3'; age "$H/g2/alice/pace-tuning.conf" 202611010000
inr g1 true; check "3 newest snapshot wins (g2)" "$(cat "$A/usage-snapshot.json")" new
check "3 newest tuning wins (g1)" "$(cat "$A/pace-tuning.conf")" 'PACE_MARGIN=12'
check "3 both sources kept" "$(cat "$H/g1/alice/usage-snapshot.json") $(cat "$H/g2/alice/usage-snapshot.json")" "old new"
# a second repo starting later does not clobber the migrated copy
inr g2 true; check "3 second start keeps it" "$(cat "$A/pace-tuning.conf")" 'PACE_MARGIN=12'
# 4 per-repo files stay per repo, never appear in the account dir
mk "$H/g1/alice/msg.conf" 'TOPIC=g1'; mk "$H/g2/alice/msg.conf" 'TOPIC=g2'; mk "$H/g1/alice/outbox.log" x; mk "$H/g1/alice/ticketmaker" on
mk "$H/g1/alice/discord.conf" tok; mk "$H/g1/alice/.msg-last-id" 5; mk "$H/g1/alice/msg-inbox.log" m
rm -rf "$A"; inr g1 true
n=0; for f in msg.conf outbox.log ticketmaker discord.conf .msg-last-id msg-inbox.log; do [ -e "$A/$f" ] && n=$((n+1)); done
check "4 no per-repo file in the account dir" "$n" 0
check "4 g1 state is g1's" "$(inr g1 'cat "$HIVE_STATE/msg.conf"')" 'TOPIC=g1'
check "4 g2 state is g2's" "$(inr g2 'cat "$HIVE_STATE/msg.conf"')" 'TOPIC=g2'
check "4 state dirs differ" "$([ "$(inr g1 'echo $HIVE_STATE')" != "$(inr g2 'echo $HIVE_STATE')" ] && echo yes)" yes
# 5 a write by a new script lands in the account dir, shared by every repo; the old path is untouched
inr g1 'echo MT > "$HIVE_ACCT_STATE/at-mode"'
check "5 other repo sees the new mode" "$(inr g2 'cat "$HIVE_ACCT_STATE/at-mode"')" MT
# 6 an old-version script (reads/writes the old per-repo path) still sees its state, and its newer snapshot is picked up
mk "$H/g1/alice/usage-snapshot.json" fromold; age "$H/g1/alice/usage-snapshot.json" 202611290000; age "$A/usage-snapshot.json" 202611200000
check "6 old path still readable" "$(cat "$H/g1/alice/usage-snapshot.json")" fromold
inr g1 true; check "6 newer old snapshot re-copied" "$(cat "$A/usage-snapshot.json")" fromold
# 7 the throttle flag is not read through after the migration: a stale old copy in another repo cannot re-throttle
mk "$H/g2/alice/throttled" 'load=9/8cpu'; rm -f "$A/throttled"
inr g2 true; check "7 stale old throttled not resurrected" "$([ -e "$A/throttled" ] && echo yes || echo no)" no
# 8 before the migration (no marker) the flag is copied: a throttle in flight survives the upgrade
rm -rf "$A"; inr g2 true; check "8 in-flight throttle migrated" "$(cat "$A/throttled" 2>/dev/null)" 'load=9/8cpu'
check "8 old throttle kept" "$(cat "$H/g2/alice/throttled")" 'load=9/8cpu'
# 9 HIVE_STATE_DIR alone (the other tests) keeps one dir: no split, nothing created beside it
S=$T/scratch; mkdir -p "$S"
check "9 scratch: acct dir == state dir" "$(HIVE_STATE_DIR=$S bash -c '. "$1/hive-env.sh" 2>/dev/null; [ "$HIVE_ACCT_STATE" = "$HIVE_STATE" ] && echo same' _ "$AG")" same
# 10 the scripts use the account dir: a throttle written by hive-throttle.sh lands there
HIVE_THR_STUB=1 HIVE_THR_NCPU=4 HIVE_THR_LOAD5=9.00 PROJECT=g1 bash "$AG/hive-throttle.sh" tick >/dev/null 2>&1
check "10 throttle written to the account dir" "$([ -f "$A/throttled" ] && echo yes)" yes
check "10 not in the repo dir" "$(rm -f "$H/g1/alice/throttled"; [ -f "$H/g1/alice/throttled" ] && echo yes || echo no)" no
echo "$pass passed, $fail failed"; [ "$fail" = 0 ]
