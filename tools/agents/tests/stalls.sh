#!/bin/bash
# Offline test for hive-stalls.sh (issue #123): on the triagemaster an unreviewed PR after 2h, an ASK unanswered after 30m, an
# idle TM with work waiting and a capped account holding tickets are each pushed once as INFO "stall: ..."; a cleared stall is
# forgotten and a recurrence pushes again; a failed send retries; on any account a worktree on an open ticket with no PR and no
# change for 1h is pushed; a non-triagemaster pushes only its workers; HIVE_STALLS=0 and the run throttle hold; the beacon runs
# it. gh and hive-msg are stubs, no network.
#   bash tools/agents/tests/stalls.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-stalls-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
mkdir -p "$T/state" "$T/bin" "$T/proj/p"
git init -q "$T/root"; git -C "$T/root" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
[ -e "$HIVE_TEST_DIR/gh.fail" ] && exit 1
case "$*" in
  "pr list"*headRefName*) cat "$HIVE_TEST_DIR/heads.txt" 2>/dev/null;;
  "pr list"*) cat "$HIVE_TEST_DIR/prs.json" 2>/dev/null || echo '[]';;
  "issue list"*) cat "$HIVE_TEST_DIR/open.txt" 2>/dev/null;;
  *) exit 1;;
esac
STUB
chmod +x "$T/bin/gh"
cat > "$AG/hive-msg.sh" <<EOF
#!/bin/bash
[ -e "$T/msg.fail" ] && exit 1
echo "\$*" >> "$T/msg.log"
EOF
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state REPO_PATH=$T/root HIVE_TEST_DIR=$T STALL_EVERY_SECS=0
hive_require_stub "$T/bin" gh
HIVE_ACCOUNT=alice . "$AG/hive-env.sh" || exit 1
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
run() { HIVE_ACCOUNT=${ACCT:-alice} bash "$AG/hive-stalls.sh" >/dev/null 2>&1; }
sent() { cat "$T/msg.log" 2>/dev/null | grep -c .; }
has() { cat "$T/msg.log" 2>/dev/null | grep -c -- "$1"; }
old() { perl -e '$t = time - $ARGV[0] * 60; utime $t, $t, @ARGV[1..$#ARGV]' "$@"; }   # old <minutes> <files...>
now=$(date -u +%s); iso() { TZ=UTC hive_fmt "$1" +%Y-%m-%dT%H:%M:%SZ; }
echo alice > "$T/state/triagemaster"
echo '' > "$T/open.txt"

# --- quiet: nothing stalls
echo '{"asks":[],"workers":[],"unassigned":[],"reviewQueue":[]}' > "$T/state/tm-state.json"
run; check "nothing stalled: no push" "$(sent)" 0

# --- the triagemaster's stalls
cat > "$T/prs.json" <<J
[{"number":7,"title":"Old unreviewed","createdAt":"$(iso $((now - 3 * 3600)))","isDraft":false,"labels":[]},
 {"number":8,"title":"Fresh","createdAt":"$(iso $((now - 600)))","isDraft":false,"labels":[]},
 {"number":9,"title":"Reviewed","createdAt":"$(iso $((now - 5 * 3600)))","isDraft":false,"labels":[{"name":"review-passed"}]},
 {"number":10,"title":"Draft","createdAt":"$(iso $((now - 5 * 3600)))","isDraft":true,"labels":[]}]
J
cat > "$T/state/tm-state.json" <<'J'
{"asks":[{"from":"bob","text":"@alice [q77] can I merge?","ageSec":2400},{"from":"carol","text":"@alice [q78] new one","ageSec":300}],
 "workers":[{"handle":"alice","role":"triagemaster","weeklyUsed":100,"assigned":2},{"handle":"bob","role":"dev","weeklyUsed":100,"assigned":3},
            {"handle":"carol","role":"dev","weeklyUsed":100,"assigned":0},{"handle":"dave","role":"dev","weeklyUsed":80,"assigned":4}],
 "unassigned":[{"number":3}],"reviewQueue":[{"pr":8,"state":"awaiting review"}]}
J
echo s > "$T/proj/p/s.jsonl"; old 120 "$T/proj/p/s.jsonl"
echo "{\"transcript_path\":\"$T/proj/p/s.jsonl\"}" > "$T/state/usage-snapshot.json"
run
check "pr: unreviewed 3h pushed" "$(has 'send INFO stall: PR example/project#7 has no review label after 3h: Old unreviewed')" 1
check "pr: fresh, reviewed and draft are not" "$(cat "$T/msg.log" | grep -cE '#(8|9|10) ')" 0
check "ask: 40m unanswered pushed" "$(has 'stall: ASK from bob unanswered for 40m: @alice \[q77\]')" 1
check "ask: a 5m ASK is not" "$(has 'q78')" 0
check "capped: bob holds tickets at 100%" "$(has 'stall: bob is at 100% weekly usage and still holds 3 assigned ticket(s)')" 1
check "capped: carol (none held), dave (80%) and the TM are not" "$(cat "$T/msg.log" | grep -cE 'stall: (carol|dave|alice) is at')" 0
check "tmidle: idle 2h with work" "$(has 'stall: the triagemaster (alice) has been idle 120m with 1 ready ticket(s) nobody took and 1 unreviewed PR(s)')" 1
check "four pushes" "$(sent)" 4
run; check "same stalls: not pushed again" "$(sent)" 4

# --- a cleared stall is forgotten; a recurrence pushes again
jq '.asks = []' "$T/state/tm-state.json" > "$T/x" && mv "$T/x" "$T/state/tm-state.json"; run
check "cleared: no new push" "$(sent)" 4
check "cleared: key dropped" "$(cat "$T/state/stalls-sent.txt" | grep -c '^ask:q77|')" 0
jq '.asks = [{"from":"bob","text":"@alice [q77] can I merge?","ageSec":3000}]' "$T/state/tm-state.json" > "$T/x" && mv "$T/x" "$T/state/tm-state.json"; run
check "recurred: pushed again" "$(has 'q77')" 2

# --- a failed send retries next run
touch "$T/msg.fail"; jq '.workers += [{"handle":"erin","role":"dev","weeklyUsed":100,"assigned":1}]' "$T/state/tm-state.json" > "$T/x" && mv "$T/x" "$T/state/tm-state.json"; run
rm -f "$T/msg.fail"; check "send failed: not recorded" "$(cat "$T/state/stalls-sent.txt" | grep -c '^capped:erin|')" 0
run; check "send retried" "$(has 'erin is at 100%')" 1

# --- tmidle only with work waiting
rm -f "$T/state/stalls-sent.txt"; : > "$T/msg.log"
jq '.unassigned = [] | .reviewQueue = [] | .asks = [] | .workers = []' "$T/state/tm-state.json" > "$T/x" && mv "$T/x" "$T/state/tm-state.json"; echo '[]' > "$T/prs.json"; run
check "tmidle: no work waiting, no push" "$(sent)" 0

# --- this machine's workers (any account)
git -C "$T/root" worktree add -q -b feat/issue-12-stuck "$T/wt12" 2>/dev/null; echo x > "$T/wt12/f"
git -C "$T/root" worktree add -q -b feat/issue-13-busy "$T/wt13" 2>/dev/null; echo x > "$T/wt13/f"
git -C "$T/root" worktree add -q -b feat/issue-14-in-review "$T/wt14" 2>/dev/null; echo x > "$T/wt14/f"
git -C "$T/root" worktree add -q -b feat/issue-15-closed "$T/wt15" 2>/dev/null; echo x > "$T/wt15/f"
for n in 12 14 15; do find "$T/wt$n" -type f -exec perl -e '$t = time - 7200; utime $t, $t, @ARGV' {} +; g=$(git -C "$T/wt$n" rev-parse --absolute-git-dir); old 120 "$g/index" "$g/HEAD"; done
printf '12\n13\n14\n' > "$T/open.txt"; echo feat/issue-14-in-review > "$T/heads.txt"
ACCT=bob; run
check "worker: stuck 2h with no PR pushed" "$(has "stall: bob's worker on #12 (feat/issue-12-stuck) has made no progress for 60m+ and has no PR")" 1
check "worker: busy, in review or closed are not" "$(cat "$T/msg.log" | grep -cE '#(13|14|15) ')" 0
check "worker: a non-triagemaster pushes nothing else" "$(sent)" 1
echo y > "$T/wt12/f"; run
check "worker: progress clears it" "$(cat "$T/state/stalls-sent.txt" | grep -c '^worker:bob:12|')" 0
ACCT=alice

# --- review findings on PR #170
# bots and hold labels are exempt, like the self-test (shared HIVE_REVIEW_WAITING_JQ)
rm -f "$T/state/stalls-sent.txt"; : > "$T/msg.log"; ACCT=alice
jq '.asks = [] | .workers = [] | .unassigned = [] | .reviewQueue = []' "$T/state/tm-state.json" > "$T/x" && mv "$T/x" "$T/state/tm-state.json"
echo '' > "$T/open.txt"
cat > "$T/prs.json" <<J
[{"number":21,"title":"Bot bump","createdAt":"$(iso $((now - 5 * 3600)))","isDraft":false,"labels":[],"author":{"login":"dependabot[bot]","is_bot":true}},
 {"number":22,"title":"On hold","createdAt":"$(iso $((now - 5 * 3600)))","isDraft":false,"labels":[{"name":"hold"}],"author":{"login":"bob"}},
 {"number":23,"title":"Human waiting","createdAt":"$(iso $((now - 5 * 3600)))","isDraft":false,"labels":[],"author":{"login":"bob"}},
 {"number":23,"title":"Human waiting","createdAt":"$(iso $((now - 5 * 3600)))","isDraft":false,"labels":[],"author":{"login":"bob"}}]
J
run
check "pr: a bot's PR is exempt" "$(has '#21 ')" 0
check "pr: a hold-labelled PR is exempt" "$(has '#22 ')" 0
check "pr: the same stall twice in one run is pushed once" "$(has '#23 ')" 1
# a gh failure keeps the keys it owns; the next healthy run does not push them again
touch "$T/gh.fail"; run; rm -f "$T/gh.fail"
check "gh failed: the PR key is carried forward" "$(cat "$T/state/stalls-sent.txt" | grep -c '^pr:example/project#23|')" 1
run; check "gh back: not pushed again" "$(has '#23 ')" 1
# a bad tm-state.json keeps the ask keys
jq '.asks = [{"from":"bob","text":"@alice [q55] x","ageSec":4000}]' "$T/state/tm-state.json" > "$T/x" && mv "$T/x" "$T/state/tm-state.json"; run
check "ask pushed" "$(has q55)" 1
cp "$T/state/tm-state.json" "$T/tms.keep"; echo 'not json' > "$T/state/tm-state.json"; run
check "bad tm-state: the ask key is carried forward" "$(cat "$T/state/stalls-sent.txt" | grep -c '^ask:q55|')" 1
mv "$T/tms.keep" "$T/state/tm-state.json"; run; check "tm-state back: not pushed again" "$(has q55)" 1
# an ASK with no ageSec and STALL_ASK_MINUTES=0 does not break the other asks
jq '.asks = [{"from":"bob","text":"@alice [q56] no age"},{"from":"carol","text":"@alice [q57] aged","ageSec":100}]' "$T/state/tm-state.json" > "$T/x" && mv "$T/x" "$T/state/tm-state.json"
STALL_ASK_MINUTES=0 run; check "ask with no ageSec: the others still go out" "$(has q57)" 1
# the send cap
rm -f "$T/state/stalls-sent.txt"; : > "$T/msg.log"; echo '[]' > "$T/prs.json"
jq '.asks = [range(0; 7) | {from: "bob", text: "@alice [q6\(.)] cap", ageSec: 4000}]' "$T/state/tm-state.json" > "$T/x" && mv "$T/x" "$T/state/tm-state.json"
run; check "cap: at most 5 pushes per run" "$(sent)" 5
run; check "cap: the rest go out next run" "$(sent)" 7
jq '.asks = []' "$T/state/tm-state.json" > "$T/x" && mv "$T/x" "$T/state/tm-state.json"
# worktrees: a path with spaces is read whole; a prunable one whose directory is gone is skipped; a gh failure keeps worker keys
rm -f "$T/state/stalls-sent.txt"; : > "$T/msg.log"; echo '' > "$T/heads.txt"
git -C "$T/root" worktree add -q -b feat/issue-16-spaced "$T/wt sp 16" 2>/dev/null; echo x > "$T/wt sp 16/f"
git -C "$T/root" worktree add -q -b feat/issue-17-gone "$T/wt17" 2>/dev/null
find "$T/wt sp 16" -type f -exec perl -e '$t = time - 7200; utime $t, $t, @ARGV' {} +; g=$(git -C "$T/wt sp 16" rev-parse --absolute-git-dir); old 120 "$g/index" "$g/HEAD"
rm -rf "$T/wt17"
printf '16\n17\n' > "$T/open.txt"
ACCT=bob; run
check "worker: a path with spaces is checked" "$(has "bob's worker on #16 ")" 1
check "worker: a worktree whose directory is gone is skipped" "$(has '#17 ')" 0
touch "$T/gh.fail"; run; rm -f "$T/gh.fail"
check "gh failed: the worker key is carried forward" "$(cat "$T/state/stalls-sent.txt" | grep -c '^worker:bob:16|')" 1
run; check "gh back: the worker is not pushed again" "$(has "#16 ")" 1
ACCT=alice

# --- off switch and throttle
: > "$T/msg.log"; rm -f "$T/state/stalls-sent.txt" "$T/state/.stalls-last"
jq '.asks = [{"from":"bob","text":"@alice [q90] x","ageSec":4000}]' "$T/state/tm-state.json" > "$T/x" && mv "$T/x" "$T/state/tm-state.json"
HIVE_STALLS=0 run; check "HIVE_STALLS=0: no push" "$(sent)" 0
STALL_EVERY_SECS=600 run; check "first throttled run pushes" "$(has q90)" 1
rm -f "$T/state/stalls-sent.txt"; STALL_EVERY_SECS=600 run; check "a run within 10 min does nothing" "$(has q90)" 1

# --- the beacon tick runs it
rm -f "$T/state/stalls-sent.txt" "$T/state/.stalls-last"; : > "$T/msg.log"
printf '#!/bin/bash\nexit 0\n' > "$AG/hive-tm-state.sh"; printf '#!/bin/bash\nexit 0\n' > "$AG/hive-tm-fire.sh"; printf '#!/bin/bash\nexit 0\n' > "$AG/hive-selftest.sh"
HIVE_ACCOUNT=alice bash "$AG/hive-beacon.sh" >/dev/null 2>&1
check "beacon tick runs stalls" "$(has q90)" 1
echo "stalls: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
