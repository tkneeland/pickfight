#!/bin/bash
# Offline test for hive-tm-state.sh (issue #149): the TM's state record (tm-state.json), the auto-assign of ready tickets nobody
# took after the nudge window (headroom; reserve, stale, out accounts, conflict-risk, blocked and in-progress tickets skipped;
# failed assignments fall through and back off; the assignee is woken), note/offer, open ASKs, the review queue, and the orders
# from the hub chat (strict args, assign/release refuse PRs and report failure, merge fails closed), and the take-back of unstarted
# tickets from accounts at 100% weekly for 12h+ (#125). gh and hive-msg are stubs.
#   bash tools/agents/tests/tm-state.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-tmstate-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
# never in quiet hours: the fixture's 20-9 ET window would make auto-assign skip non-urgent tickets at night
perl -pi -e 's/^QUIET_START=.*/QUIET_START=0/; s/^QUIET_END=.*/QUIET_END=0/' "$T"/repo/tools/agents/accounts/*.conf
grep -q "^QUIET_START=0$" "$T"/repo/tools/agents/accounts/bob.conf || { echo "FAIL fixture quiet-hours override did not apply"; exit 1; }
mkdir -p "$T/state" "$T/bin"
git init -q "$T/root"; git -C "$T/root" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$T/root" branch feat/issue-5-pushed   # ticket 5 has a branch but no PR and no assignee
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
echo "$*" >> "$HIVE_TEST_LOG"
D=$HIVE_TEST_DIR
case "$*" in
  "issue list"*) cat "$HIVE_TEST_ISSUES";;
  "pr list"*) cat "$HIVE_TEST_PRS";;
  "issue edit"*)
    [ -e "$D/edit.fail" ] && exit 1
    n=$3; for a in "$@"; do last=$a; done
    case "$*" in
      *--add-assignee*) [ -e "$D/edit.fail.$last" ] && exit 1; [ -e "$D/edit.noop" ] && exit 0
        jq --arg h "$last" '.assignees += [{login: $h}]' "$D/issue-$n.json" > "$D/i.tmp" && mv "$D/i.tmp" "$D/issue-$n.json";;
      *--remove-assignee*) [ -e "$D/remove.fail" ] && exit 1
        jq --arg h "$last" '.assignees |= map(select(.login != $h))' "$D/issue-$n.json" > "$D/i.tmp" && mv "$D/i.tmp" "$D/issue-$n.json";;
    esac; exit 0;;
  "pr view"*"--json author"*) echo someone;;
  "pr view"*) cat "$D/prv-$3.json" 2>/dev/null || exit 1;;
  "pr merge"*) exit 0;;
  "api graphql"*) echo "false feat/x";;
  "api repos/example/project/issues/events"*) cat "$D/events.json";;
  "api repos/example/project/issues/"*"/events"*)
    case "$*" in *actor*) echo reviewer;; *) m=${2#repos/example/project/issues/}; cat "$D/lab-${m%%/*}.txt" 2>/dev/null;; esac;;
  "api repos/example/project/issues/"*) cat "$D/issue-${2##*/}.json" 2>/dev/null || exit 1;;
  "api repos/example/project/collaborators/"*)   # 204 (exit 0), 404 for noaccess.<handle>, a 502 for apierr
    [ -e "$D/apierr" ] && { echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1; }
    [ -e "$D/noaccess.${2##*/}" ] && { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }; exit 0;;
  *) exit 1;;
esac
STUB
chmod +x "$T/bin/gh"
cat > "$AG/hive-msg.sh" <<EOF2
#!/bin/bash
echo "msg \$*" >> "$T/calls.log"
EOF2
export HIVE_ASSIGN_CACHE_SECS=0   # scenarios flip access per tick; the cache has its own test (assign-access.sh)
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state REPO_PATH=$T/root HIVE_TEST_LOG=$T/gh.log HIVE_TEST_DIR=$T HIVE_TEST_ISSUES=$T/issues.json HIVE_TEST_PRS=$T/prs.json
hive_require_stub "$T/bin" gh
HIVE_ACCOUNT=alice . "$AG/hive-env.sh" || exit 1
now=$(date -u +%s); export HIVE_NOW=$now
iso() { TZ=UTC hive_fmt "$1" +%Y-%m-%dT%H:%M:%SZ; }
far=$(iso $((now + 4 * 86400))); r5=$(iso $((now + 7200)))
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
st() { HIVE_ACCOUNT=${ACCT:-alice} bash "$AG/hive-tm-state.sh" "$@"; }
j() { jq -r "$1" "$T/state/tm-state.json"; }
assigned() { grep -c "add-assignee $1\$" "$T/gh.log"; }
echo alice > "$T/state/triagemaster"
echo "{\"rate_limits\":{\"five_hour\":{\"used_percentage\":10,\"resets_at\":$((now+7200))},\"seven_day\":{\"used_percentage\":34,\"resets_at\":$((now+400000))}}}" > "$T/state/usage-snapshot.json"
beacon() { printf '%s|%s|USAGE|10%% %s%% %s r5=%s agents=%s at=%s\n' "$1" "$2" "$3" "$far" "$r5" "$4" "$(iso "$1")"; }
{ beacon "$now" bob 20 1; beacon "$((now-10800))" carol 20 1; beacon "$now" dave 1 0
  printf '%s|bob|ASK|@alice [q111] can bob merge #7 now?\n%s|carol|ASK|@alice [q222] old question\n%s|alice|ANSWER|[q222] yes\n' "$((now-600))" "$((now-900))" "$((now-800))"; } > "$T/state/msg-inbox.log"
cat > "$T/issues.json" <<'J'
[{"number":1,"title":"Ready one","labels":[{"name":"ready-for-agent"},{"name":"medium"}],"assignees":[],"createdAt":"2026-01-01T00:00:00Z"},
 {"number":2,"title":"Alice has it","labels":[{"name":"ready-for-agent"}],"assignees":[{"login":"alice"}],"createdAt":"2026-01-01T00:00:00Z"},
 {"number":3,"title":"Risky three","labels":[{"name":"ready-for-agent"},{"name":"conflict-risk"}],"assignees":[],"createdAt":"2026-01-01T00:00:00Z"},
 {"number":4,"title":"Not ready","labels":[{"name":"needs-triage"}],"assignees":[],"createdAt":"2026-01-01T00:00:00Z"},
 {"number":5,"title":"Pushed branch five","labels":[{"name":"ready-for-agent"}],"assignees":[],"createdAt":"2026-01-01T00:00:00Z"},
 {"number":6,"title":"Blocked six","labels":[{"name":"ready-for-agent"},{"name":"blocked"}],"assignees":[],"createdAt":"2026-01-01T00:00:00Z"},
 {"number":9,"title":"Bob has one","labels":[{"name":"ready-for-agent"}],"assignees":[{"login":"bob"}],"createdAt":"2026-01-01T00:00:00Z"}]
J
cat > "$T/prs.json" <<'J'
[{"number":7,"title":"Fix seven","author":{"login":"bob"},"createdAt":"2026-01-01T00:00:00Z","isDraft":false,"labels":[{"name":"review-blocked"}],"headRefName":"feat/issue-30-x","body":"","reviewRequests":[]},
 {"number":8,"title":"Add eight","author":{"login":"carol"},"createdAt":"2026-01-01T00:00:00Z","isDraft":false,"labels":[],"headRefName":"feat/issue-31-y","body":"","reviewRequests":[{"login":"dave"}]}]
J
echo "[{\"n\":7,\"l\":\"review-blocked\",\"at\":\"$(iso $((now-3600)))\"}]" > "$T/events.json"
for n in 1 2 3 5 9; do echo "{\"number\":$n,\"state\":\"open\",\"assignees\":[]}" > "$T/issue-$n.json"; done
echo '{"number":9,"state":"open","assignees":[{"login":"bob"}]}' > "$T/issue-9.json"
echo '{"number":8,"state":"open","pull_request":{},"assignees":[]}' > "$T/issue-8.json"
echo '{"number":11,"state":"closed","assignees":[]}' > "$T/issue-11.json"

# --- tick 1: inside the nudge window nothing is assigned; the record says why
st tick
check "record written" "$(j .v)" 1
check "holder" "$(j .holder)" alice
check "unassigned list" "$(j '[.unassigned[].number] | join(",")')" "1,3,5,6"
check "within window: reason" "$(j '.unassigned[0].reason | startswith("waiting for a taker")')" true
check "conflict-risk reason" "$(j '.unassigned[] | select(.number==3) | .reason | startswith("conflict-risk")')" true
check "pushed branch reason" "$(j '.unassigned[] | select(.number==5) | .reason | test("branch for it is already pushed")')" true
check "blocked reason" "$(j '.unassigned[] | select(.number==6) | .reason | startswith("blocked")')" true
check "no assignment yet" "$(grep -c 'add-assignee' "$T/gh.log")" 0
check "carol beacon stale" "$(j '.workers[] | select(.handle=="carol") | .beaconStale')" true
check "carol reason offline" "$(j '.workers[] | select(.handle=="carol") | .reason | startswith("offline")')" true
check "bob beacon fresh" "$(j '.workers[] | select(.handle=="bob") | .beaconStale')" false
check "dave is reserve" "$(j '.workers[] | select(.handle=="dave") | .role')" reserve
check "worker weekly" "$(j '.workers[] | select(.handle=="bob") | .weeklyUsed')" 20
check "bob has ready work and runs agents: not idle" "$(j '.workers[] | select(.handle=="bob") | .idleWithWork')" false
check "review queue: blocked PR held by its author" "$(j '.reviewQueue[] | select(.pr==7) | .holder')" bob
check "review queue: time in state, not age of the PR" "$(j '.reviewQueue[] | select(.pr==7) | .ageSec')" 3600
check "review queue: the requested reviewer holds it" "$(j '.reviewQueue[] | select(.pr==8) | .state + "/" + .holder')" "awaiting review/dave"
check "open asks: answered one left out" "$(j '.asks | length')" 1
check "ask age" "$(j '.asks[0].ageSec')" 600

# --- idle with work queued: bob runs nothing while ticket 9 waits on him
{ grep -v '|bob|USAGE|' "$T/state/msg-inbox.log"; beacon "$now" bob 20 0; } > "$T/in.tmp"; mv "$T/in.tmp" "$T/state/msg-inbox.log"
st tick
check "idle with work is flagged" "$(j '.workers[] | select(.handle=="bob") | .idleWithWork')" true
{ grep -v '|bob|USAGE|' "$T/state/msg-inbox.log"; beacon "$now" bob 20 1; } > "$T/in.tmp"; mv "$T/in.tmp" "$T/state/msg-inbox.log"

# --- note and offer
st note "filed #50" "reviewing PR 8"
st offer 1 carol "carol is idle"
st tick
check "last action" "$(j .lastAction.text)" "filed #50"
check "activity" "$(j .activity.text)" "reviewing PR 8"
check "offered to" "$(j '.unassigned[0].offeredTo')" carol

# --- tick 2: past the window the offer restarts, then assigns to the account with headroom (bob); #3 #5 #6 are never assigned
export HIVE_NOW=$((now + 31 * 60))
st tick
check "assigned to bob" "$(grep -c 'issue edit 1 -R example/project --add-assignee bob' "$T/gh.log")" 1
check "exactly one assignment" "$(grep -c add-assignee "$T/gh.log")" 1
check "conflict-risk never auto-assigned" "$(grep -c 'issue edit 3 ' "$T/gh.log")" 0
check "in-progress branch never reassigned" "$(grep -c 'issue edit 5 ' "$T/gh.log")" 0
check "blocked never assigned" "$(grep -c 'issue edit 6 ' "$T/gh.log")" 0
check "never to reserve dave" "$(assigned dave)" 0
check "never to stale carol" "$(assigned carol)" 0
check "assignee is woken" "$(grep -c '^msg send ASK @bob #1 ' "$T/calls.log")" 1
check "decision recorded" "$(j '.decisions[-1] | "\(.ticket) \(.to)"')" "1 bob"
check "decision reason" "$(j '.decisions[-1].reason | test("headroom")')" true
check "action noted" "$(j '.lastAction.text | startswith("assigned #1 to bob")')" true
check "assigned ticket leaves the list" "$(j '[.unassigned[].number] | join(",")')" "3,5,6"

# --- a failed assignment tries the next candidate, then backs off
: > "$T/gh.log"; : > "$T/calls.log"; rm -f "$T/state/tm-offers.log" "$T/state/tm-seen.txt"; export HIVE_NOW=$now; st tick   # window restarts
export HIVE_NOW=$((now + 31 * 60)); touch "$T/edit.fail.bob"
st tick
check "bob failed: alice (next candidate) got it" "$(assigned alice)" 1
check "failed assignee not woken" "$(grep -c '@bob' "$T/calls.log")" 0
rm -f "$T/edit.fail.bob" "$T/state/tm-offers.log" "$T/state/tm-seen.txt"; export HIVE_NOW=$now; st tick; export HIVE_NOW=$((now + 31 * 60)); : > "$T/gh.log"
touch "$T/edit.fail"; st tick
check "every candidate failed: reason says so" "$(j '.unassigned[] | select(.number==1) | .reason | startswith("assigning failed on every candidate")')" true
tries=$(grep -c add-assignee "$T/gh.log"); : > "$T/gh.log"; st tick
check "backoff: no retry within 10 minutes" "$(grep -c add-assignee "$T/gh.log")" 0
check "backoff reason" "$(j '.unassigned[] | select(.number==1) | .reason | test("10 minute backoff")')" true
rm -f "$T/edit.fail"; rm -f "$T/state/tm-assign-fail.txt"

# --- no repo access (#225): GitHub drops such an assignee silently, so the account is skipped and the next candidate gets it
rm -f "$T/state/tm-offers.log" "$T/state/tm-seen.txt"; export HIVE_NOW=$now; st tick; export HIVE_NOW=$((now + 31 * 60)); : > "$T/gh.log"
touch "$T/noaccess.bob"; st tick
check "no access: bob is never asked to take it" "$(assigned bob)" 0
check "no access: the next candidate (alice) got it" "$(assigned alice)" 1
rm -f "$T/state/tm-offers.log" "$T/state/tm-seen.txt"; : > "$T/gh.log"; export HIVE_NOW=$now; st tick; export HIVE_NOW=$((now + 31 * 60)); touch "$T/noaccess.alice"; rm -f "$T/state/tm-assign-fail.txt"
echo '{"number":1,"state":"open","assignees":[]}' > "$T/issue-1.json"; st tick
check "no access anywhere: nothing assigned" "$(grep -c add-assignee "$T/gh.log")" 0
check "no access anywhere: the reason says why" "$(j '.unassigned[] | select(.number==1) | .reason | test("no repo access")')" true
check "no access is not a failure to back off from" "$(grep -c '^1|' "$T/state/tm-assign-fail.txt" 2>/dev/null)" 0
rm -f "$T/noaccess.alice"; : > "$T/gh.log"; touch "$T/apierr"; st tick
check "API error is not read as no access: bob is tried" "$(assigned bob)" 1
rm -f "$T/noaccess.bob" "$T/apierr" "$T/state/tm-assign-fail.txt"

# --- no headroom anywhere: the record says why, per account
export HIVE_NOW=$((now + 200 * 60)); : > "$T/gh.log"
{ grep -v '|bob|USAGE|' "$T/state/msg-inbox.log"; beacon "$((now-10800))" bob 20 1; } > "$T/in.tmp"; mv "$T/in.tmp" "$T/state/msg-inbox.log"
echo "{\"rate_limits\":{\"five_hour\":{\"used_percentage\":95,\"resets_at\":$((now+7200))},\"seven_day\":{\"used_percentage\":34,\"resets_at\":$((now+400000))}}}" > "$T/state/usage-snapshot.json"
st tick
check "stale beacons: no taker" "$(grep -c add-assignee "$T/gh.log")" 0
check "reason names no headroom" "$(j '.unassigned[] | select(.number==1) | .reason | test("no account has headroom")')" true
check "reason names why per account" "$(j '.unassigned[] | select(.number==1) | .reason | test("dave reserve") and test("carol offline") and test("alice at its stop")')" true

# --- auto-assign off
{ grep -v '|bob|USAGE|' "$T/state/msg-inbox.log"; beacon "$now" bob 20 1; } > "$T/in.tmp"; mv "$T/in.tmp" "$T/state/msg-inbox.log"
echo "{\"rate_limits\":{\"five_hour\":{\"used_percentage\":10,\"resets_at\":$((now+7200))},\"seven_day\":{\"used_percentage\":34,\"resets_at\":$((now+400000))}}}" > "$T/state/usage-snapshot.json"
export HIVE_NOW=$((now + 31 * 60)); : > "$T/gh.log"; HIVE_TM_AUTOASSIGN=0 st tick
check "auto-assign off" "$(grep -c add-assignee "$T/gh.log")" 0

# --- only the triagemaster writes the record
rm -f "$T/state/tm-state.json"; ACCT=bob st tick; check "non-TM writes nothing" "$([ -e "$T/state/tm-state.json" ] && echo yes || echo no)" no
ACCT=alice

# --- orders from the hub chat: assign / release
echo '{"number":5,"state":"open","assignees":[]}' > "$T/issue-5.json"
check "order assign" "$(st order assign 5 bob)" "OK: assigned #5 to bob"
check "assign verified in GitHub" "$(jq -r '.assignees[0].login' "$T/issue-5.json")" bob
check "assign wakes the assignee" "$(grep -c '^msg send ASK @bob #5 ' "$T/calls.log")" 1
check "assign unknown account refused" "$(st order assign 5 zed | cut -c1-8)" "REFUSED:"
check "assign: shell junk in the account refused" "$(st order assign 5 'bob;touch x' | cut -c1-8)" "REFUSED:"
check "assign: junk number refused" "$(st order assign '5 6' bob | cut -c1-8)" "REFUSED:"
check "assign: extra argument refused" "$(st order assign 5 bob extra | cut -c1-8)" "REFUSED:"
check "assign refuses a PR" "$(st order assign 8 bob | cut -c1-8)" "REFUSED:"
check "assign refuses a closed issue" "$(st order assign 11 bob | cut -c1-8)" "REFUSED:"
check "assign refuses a number GitHub does not know" "$(st order assign 99 bob | cut -c1-8)" "REFUSED:"
echo '{"number":5,"state":"open","assignees":[]}' > "$T/issue-5.json"; touch "$T/edit.noop"
check "assign that did not take effect is refused" "$(st order assign 5 bob | cut -c1-8)" "REFUSED:"; rm -f "$T/edit.noop"
echo '{"number":5,"state":"open","assignees":[]}' > "$T/issue-5.json"; touch "$T/noaccess.bob"; : > "$T/gh.log"
check "order assign without repo access is refused with the reason" "$(st order assign 5 bob | grep -c '^REFUSED: bob has no repo access')" 1
check "order assign without repo access changes nothing" "$(grep -c 'issue edit' "$T/gh.log")" 0
rm -f "$T/noaccess.bob"
touch "$T/edit.fail"; check "failed assign is refused" "$(st order assign 5 bob | cut -c1-8)" "REFUSED:"; rm -f "$T/edit.fail"
echo '{"number":5,"state":"open","assignees":[{"login":"bob"}]}' > "$T/issue-5.json"; : > "$T/calls.log"
check "order release" "$(st order release 5)" "OK: released #5 (was bob)"
check "release posts RELEASE" "$(grep -c 'msg send RELEASE 5' "$T/calls.log")" 1
check "release with nothing assigned is refused" "$(st order release 5 | cut -c1-8)" "REFUSED:"
check "release refuses a PR" "$(st order release 8 | cut -c1-8)" "REFUSED:"
check "release of an unreadable number is refused" "$(st order release 99 | cut -c1-8)" "REFUSED:"
echo '{"number":5,"state":"open","assignees":[{"login":"bob"}]}' > "$T/issue-5.json"; touch "$T/remove.fail"
check "release that GitHub refuses is reported" "$(st order release 5 | cut -c1-8)" "REFUSED:"; rm -f "$T/remove.fail"

# --- orders: merge fails closed
OK_PR() {  # OK_PR <n>: an open, non-draft, green, review-passed PR whose review came after its last commit
  cat > "$T/prv-$1.json" <<J
{"state":"OPEN","isDraft":false,"headRefOid":"abc123","mergeable":"MERGEABLE","labels":[{"name":"review-passed"}],
 "statusCheckRollup":[{"conclusion":"SUCCESS"},{"conclusion":"SKIPPED"}],"commits":[{"committedDate":"2026-11-01T10:00:00Z"}]}
J
  echo "2026-11-01T11:00:00Z" > "$T/lab-$1.txt"
}
mrg() { st order merge "$1" | cut -c1-8; }
: > "$T/gh.log"
OK_PR 20; check "merge: all gates hold" "$(st order merge 20)" "OK: merged PR #20"
check "merge pins the head commit" "$(grep -c 'pr merge 20 .*--match-head-commit abc123' "$T/gh.log")" 1
: > "$T/gh.log"
check "merge: no such PR / gh error" "$(mrg 21)" "REFUSED:"
check "merge: an issue number is not a PR" "$(mrg 5)" "REFUSED:"
OK_PR 22; jq '.isDraft = true' "$T/prv-22.json" > "$T/x" && mv "$T/x" "$T/prv-22.json"; check "merge: draft refused" "$(mrg 22)" "REFUSED:"
OK_PR 23; jq '.state = "MERGED"' "$T/prv-23.json" > "$T/x" && mv "$T/x" "$T/prv-23.json"; check "merge: closed refused" "$(mrg 23)" "REFUSED:"
OK_PR 24; jq '.labels = [{"name":"review-blocked"}]' "$T/prv-24.json" > "$T/x" && mv "$T/x" "$T/prv-24.json"; check "merge: review-blocked refused" "$(mrg 24)" "REFUSED:"
OK_PR 25; jq '.labels = []' "$T/prv-25.json" > "$T/x" && mv "$T/x" "$T/prv-25.json"; check "merge: no review-passed refused" "$(mrg 25)" "REFUSED:"
OK_PR 26; jq '.labels += [{"name":"review-blocked"}]' "$T/prv-26.json" > "$T/x" && mv "$T/x" "$T/prv-26.json"; check "merge: both labels refused" "$(mrg 26)" "REFUSED:"
OK_PR 27; jq '.statusCheckRollup = [{"conclusion":"FAILURE"}]' "$T/prv-27.json" > "$T/x" && mv "$T/x" "$T/prv-27.json"; check "merge: red CI refused" "$(mrg 27)" "REFUSED:"
OK_PR 28; jq '.statusCheckRollup = [{"conclusion":"","state":"PENDING"}]' "$T/prv-28.json" > "$T/x" && mv "$T/x" "$T/prv-28.json"; check "merge: pending CI refused" "$(mrg 28)" "REFUSED:"
OK_PR 29; jq '.mergeable = "CONFLICTING"' "$T/prv-29.json" > "$T/x" && mv "$T/x" "$T/prv-29.json"; check "merge: conflicts refused" "$(mrg 29)" "REFUSED:"
OK_PR 30; echo "2026-11-01T09:00:00Z" > "$T/lab-30.txt"; check "merge: review older than the head commit (stale SHA) refused" "$(mrg 30)" "REFUSED:"
OK_PR 31; rm -f "$T/lab-31.txt"; check "merge: unknown review time refused" "$(mrg 31)" "REFUSED:"
check "merge: non-digit number refused" "$(mrg '30;ls')" "REFUSED:"
check "merge: extra argument refused" "$(st order merge 20 21 | cut -c1-8)" "REFUSED:"
OK_PR 32; check "merge: REQUIRE_REVIEW_PASS=0 refused" "$(REQUIRE_REVIEW_PASS=0 st order merge 32 | cut -c1-8)" "REFUSED:"
check "none of the refused PRs was merged" "$(grep -c 'pr merge' "$T/gh.log")" 0
check "unknown order refused" "$(st order explode 1 | cut -c1-8)" "REFUSED:"
check "non-TM order refused" "$(ACCT=bob st order merge 20 | cut -c1-8)" "REFUSED:"

# --- take back (issue #125): unstarted tickets of an account at 100% weekly for 12h+ go to the TM, once
export HIVE_NOW=$now; cp "$T/issues.json" "$T/issues.keep"; cp "$T/state/msg-inbox.log" "$T/inbox.keep"
cat > "$T/issues.json" <<'J'
[{"number":40,"title":"Dave's unstarted","labels":[{"name":"ready-for-agent"}],"assignees":[{"login":"dave"}],"createdAt":"2026-01-01T00:00:00Z"},
 {"number":41,"title":"Dave's started","labels":[{"name":"ready-for-agent"}],"assignees":[{"login":"dave"}],"createdAt":"2026-01-01T00:00:00Z"},
 {"number":42,"title":"Dave's not ready","labels":[{"name":"needs-info"}],"assignees":[{"login":"dave"}],"createdAt":"2026-01-01T00:00:00Z"},
 {"number":43,"title":"Bob's unstarted","labels":[{"name":"ready-for-agent"}],"assignees":[{"login":"bob"}],"createdAt":"2026-01-01T00:00:00Z"}]
J
git -C "$T/root" branch feat/issue-41-started
{ grep -v '|dave|USAGE|' "$T/inbox.keep"; beacon "$now" dave 100 0; } > "$T/state/msg-inbox.log"
rm -f "$T/state/tm-capped.txt" "$T/state/tm-takeback.log"; : > "$T/gh.log"
tb() { HIVE_TM_AUTOASSIGN=0 st tick >/dev/null 2>&1; }
taken() { grep -c -- "issue edit $1 -R example/project --remove-assignee $2 --add-assignee alice" "$T/gh.log"; }
echo '{"number":40,"state":"open","assignees":[{"login":"dave"}]}' > "$T/issue-40.json"
tb
check "takeback: the 100% mark starts now" "$(awk -F'|' '$1 == "dave" { print $2 }' "$T/state/tm-capped.txt")" "$now"
check "takeback: the record shows cappedSince" "$(j '.workers[] | select(.handle == "dave") | .cappedSince')" "$now"
check "takeback: not before 12h" "$(taken 40 dave)" 0
echo "dave|$((now - 13 * 3600))" > "$T/state/tm-capped.txt"; tb
check "takeback: 13h at 100%: the unstarted ticket goes to the TM" "$(taken 40 dave)" 1
check "takeback: the ticket says why" "$(grep -c 'issue comment 40 --repo example/project --body Taken back by the triagemaster (alice): @dave has been at 100% of its weekly usage for 13h' "$T/gh.log")" 1
check "takeback: a ticket with a pushed branch stays" "$(taken 41 dave)" 0
check "takeback: a ticket that is not ready stays" "$(taken 42 dave)" 0
check "takeback: an account under 100% keeps its tickets" "$(taken 43 bob)" 0
check "takeback: logged as a decision" "$(j '[.decisions[] | select(.ticket == 40 and .to == "alice")] | length')" 1
check "takeback: the mark survives the takeback" "$(awk -F'|' '$1 == "dave" { print $2 }' "$T/state/tm-capped.txt")" "$((now - 13 * 3600))"
tb
check "takeback: a ticket handed back is not taken again" "$(taken 40 dave)" 1
: > "$T/gh.log"; echo "dave|$((now - 13 * 3600))" > "$T/state/tm-capped.txt"; rm -f "$T/state/tm-takeback.log"
HIVE_TM_TAKEBACK=0 HIVE_TM_AUTOASSIGN=0 st tick >/dev/null 2>&1
check "takeback: HIVE_TM_TAKEBACK=0 never takes" "$(taken 40 dave)" 0
{ grep -v '|dave|USAGE|' "$T/inbox.keep"; beacon "$((now - 10800))" dave 100 0; } > "$T/state/msg-inbox.log"; tb
check "takeback: a stale beacon keeps the old mark" "$(awk -F'|' '$1 == "dave" { print $2 }' "$T/state/tm-capped.txt")" "$((now - 13 * 3600))"
{ grep -v '|dave|USAGE|' "$T/inbox.keep"; beacon "$now" dave 99 0; } > "$T/state/msg-inbox.log"; tb
check "takeback: a beacon under 100% clears the mark" "$(grep -c '^dave|' "$T/state/tm-capped.txt")" 0
ACCT=alice; { grep -v '|dave|USAGE|' "$T/inbox.keep"; beacon "$now" dave 100 0; } > "$T/state/msg-inbox.log"
echo "alice|$((now - 13 * 3600))" > "$T/state/tm-capped.txt"; tb
check "takeback: the TM's own account is never marked" "$(grep -c '^alice|' "$T/state/tm-capped.txt")" 0
unset ACCT
mv "$T/issues.keep" "$T/issues.json"; mv "$T/inbox.keep" "$T/state/msg-inbox.log"; git -C "$T/root" branch -q -D feat/issue-41-started

# --- the beacon tick runs it
rm -f "$T/state/tm-state.json"; HIVE_NOW=$now HIVE_ACCOUNT=alice bash "$AG/hive-beacon.sh" >/dev/null 2>&1
check "beacon tick writes the record" "$([ -s "$T/state/tm-state.json" ] && echo yes || echo no)" yes
echo "tm-state: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
