#!/bin/bash
# Offline test for the project priority stack (hive.md rule 28, hive-stack.sh): the studio's hive/projects.conf cached in
# HIVE_STUDIO_CACHE; `next` weighs every stacked repo, this game included (a hive game: only tickets assigned to this
# account; a repo with no hive.conf, the hive's own: unassigned and unclaimed ones too): priority first (critical, high, medium,
# low; unlabelled counts as medium), then stack rank, then oldest (#131), and exits 1 when the winner is in this game;
# `claim` refuses a ticket someone else has; `triage` and `review` run only on the (studio-wide) triagemaster and cover
# every stacked repo. Stub gh, no network.
#   bash tools/agents/tests/stack.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-stack-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" "STUDIO_REPO=example/studio" || exit 1
mkdir -p "$T/bin" "$T/state" "$T/studio" "$T/gh"
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
# a tiny gh: issues per repo in $GHD/<owner__repo>.json, comments in $GHD/<owner__repo>.<n>.comments.json; writes logged
repo=""; q="."; label=""; args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case ${args[i]} in -R) repo=${args[i+1]};; -q) q=${args[i+1]};; -l) label=${args[i+1]};; esac
done
slug() { echo "${1/\//__}"; }
case "$1 $2" in
  "api repos/"*)
    path=${2#repos/}; r=${path%%/contents/*}; r=${r%%/issues/*}; r=${r%%/collaborators/*}
    case $path in
      */contents/hive.conf) [ -f "$GHD/$(slug "$r").hive" ] && exit 0; echo '{"message":"Not Found"} (HTTP 404)' >&2; exit 1;;
      */issues/*/comments*) n=${path#*/issues/}; n=${n%%/*}; f="$GHD/$(slug "$r").$n.comments.json"
        [ -f "$f" ] || echo '[]' > "$f"; jq -r "$q" "$f";;
      */collaborators/*) [ -f "$GHD/$(slug "$r").noaccess" ] || exit 0; echo "gh: Not Found (HTTP 404)" >&2; exit 1;;
      */issues/*) n=${path##*/}; jq --argjson n "$n" '.[] | select(.number == $n)' "$GHD/$(slug "$r").json";;
      *) exit 1;;
    esac;;
  "issue list") f="$GHD/$(slug "$repo").json"; [ -f "$f" ] || echo '[]' > "$f"
    if [ -n "$label" ]; then jq --arg l "$label" '[.[] | select([.labels[].name] | index($l))]' "$f" | jq -r "$q"; else jq -r "$q" "$f"; fi;;
  "pr list") f="$GHD/$(slug "$repo").prs.json"; [ -f "$f" ] || echo '[]' > "$f"; jq -r "$q" "$f";;
  "issue view") jq --argjson n "$3" '.[] | select(.number == $n)' "$GHD/$(slug "$repo").json" | jq -r "$q";;
  "issue edit") echo "$*" >> "$GHD/writes.log"; f="$GHD/$(slug "$repo").json"
    jq --argjson n "$3" --arg h "${args[${#args[@]}-1]}" 'map(if .number == $n then .assignees += [{login: $h}] else . end)' "$f" > "$f.tmp" && mv "$f.tmp" "$f";;
  "issue comment") echo "$*" >> "$GHD/writes.log";;
  *) exit 1;;
esac
STUB
chmod +x "$T/bin/gh"; hive_stub_jq "$T/bin"
git init -q "$T/root"; git -C "$T/root" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state HIVE_STUDIO_CACHE=$T/studio REPO_PATH=$T/root GHD=$T/gh
hive_require_stub "$T/bin" gh
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
stk() { HIVE_ACCOUNT=${ACCT:-alice} bash "$AG/hive-stack.sh" "$@" 2>/dev/null; }
touch "$T/studio/.synced-at"   # the cache is fresh: no sync
iss() {   # iss <n> <labels csv> <assignee or -> <title>
  local l a; l=$(jq -cn --arg s "$2" '$s | split(",") | map(select(length > 0) | {name: .})'); [ "$3" = - ] && a='[]' || a="[{\"login\":\"$3\"}]"
  printf '{"number":%s,"title":"%s","labels":%s,"assignees":%s}' "$1" "$4" "$l" "$a"
}
touch "$T/gh/example__project.hive" "$T/gh/example__game2.hive"   # hive games; example/hive has no hive.conf

# --- no stack: nothing ranks above this game
check "no stack: next" "$(stk next; echo "exit $?")" "exit 1"
check "no stack: list is this game" "$(stk list)" "example/project"

printf '# header\nexample/hive\r\n example/game2 # comment\nexample/project\nexample/hive\n' > "$T/studio/projects.conf"
check "list: order, comments, CRLF, repeats" "$(stk list | tr '\n' ' ')" "example/hive example/game2 example/project "

# --- next: the hive's own repo first; unassigned counts there, high before medium, then oldest
echo "[$(iss 7 ready-for-agent,medium - "old medium"),$(iss 9 ready-for-agent,high - "newer high"),$(iss 3 needs-triage - "untriaged"),$(iss 4 ready-for-agent,high bob "bob's")]" > "$T/gh/example__hive.json"
echo "[$(iss 20 ready-for-agent,high - "game2 unassigned"),$(iss 21 ready-for-agent,medium alice "game2 mine")]" > "$T/gh/example__game2.json"
check "next: hive repo, high first, others' skipped" "$(stk next)" "example/hive 9 newer high"
echo '[{"body":"[CLAIM] carol","user":{"login":"carol"},"created_at":"'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'"}]' > "$T/gh/example__hive.9.comments.json"
check "next: a fresh claim by someone else is skipped" "$(stk next)" "example/hive 7 old medium"
echo '[{"body":"[CLAIM] carol","user":{"login":"carol"},"created_at":"2020-01-01T00:00:00Z"}]' > "$T/gh/example__hive.9.comments.json"
check "next: a stale claim is not" "$(stk next)" "example/hive 9 newer high"
echo '[]' > "$T/gh/example__hive.json"
check "next: a hive game counts only tickets assigned to me" "$(stk next)" "example/game2 21 game2 mine"
echo '[]' > "$T/gh/example__game2.json"
check "next: nothing above: exit 1" "$(stk next; echo "exit $?")" "exit 1"
# --- priority first, stack rank second (#131)
printf 'example/hive\nexample/game2\nexample/project\nexample/other\n' > "$T/studio/projects.conf"
echo "[$(iss 7 ready-for-agent,medium - "hive medium")]" > "$T/gh/example__hive.json"
echo "[$(iss 21 ready-for-agent,high alice "game2 high")]" > "$T/gh/example__game2.json"
check "next: a high lower in the stack beats a medium in the hive" "$(stk next)" "example/game2 21 game2 high"
echo "[$(iss 21 ready-for-agent,medium alice "game2 medium")]" > "$T/gh/example__game2.json"
check "next: equal priority: the higher-ranked repo" "$(stk next)" "example/hive 7 hive medium"
echo "[$(iss 50 ready-for-agent,high alice "my game high")]" > "$T/gh/example__project.json"
check "next: this game's high beats the hive's medium: exit 1" "$(stk next; echo "exit $?")" "exit 1"
echo "[$(iss 50 ready-for-agent,medium alice "my game medium")]" > "$T/gh/example__project.json"
check "next: this game's medium loses to a hive medium ranked above" "$(stk next)" "example/hive 7 hive medium"
echo '[]' > "$T/gh/example__hive.json"; echo '[]' > "$T/gh/example__game2.json"
echo "[$(iss 30 ready-for-agent,medium - "below me medium")]" > "$T/gh/example__other.json"
check "next: a tie with a repo below: this game wins, exit 1" "$(stk next; echo "exit $?")" "exit 1"
echo "[$(iss 30 ready-for-agent,high - "below me high")]" > "$T/gh/example__other.json"
check "next: a high below this game beats its medium" "$(stk next)" "example/other 30 below me high"
echo "[$(iss 50 ready-for-agent,high bob "bob's game high")]" > "$T/gh/example__project.json"
check "next: this game's tickets for others don't count" "$(stk next)" "example/other 30 below me high"
echo '[]' > "$T/gh/example__project.json"; echo '[]' > "$T/gh/example__other.json"
check "next: nothing anywhere: exit 1" "$(stk next; echo "exit $?")" "exit 1"

# --- claim
echo "[$(iss 9 ready-for-agent,high - "free"),$(iss 4 ready-for-agent bob "taken")]" > "$T/gh/example__hive.json"
echo '[]' > "$T/gh/example__hive.9.comments.json"
check "claim: free" "$(stk claim example/hive 9)" "claimed example/hive#9"
check "claim: assigns and comments" "$(grep -c -e 'issue edit 9 -R example/hive --add-assignee alice' -e 'issue comment 9 -R example/hive --body \[CLAIM\] alice' "$T/gh/writes.log")" 2
check "claim: someone else's: exit 1" "$(stk claim example/hive 4; echo "exit $?")" "exit 1"
check "claim: bad args: exit 2" "$(stk claim hive x; echo "exit $?")" "exit 2"

# --- triage: one studio-wide triagemaster lists untriaged issues in EVERY stacked repo (self-serve and hive games)
printf 'example/hive\nexample/project\nexample/game2\n' > "$T/studio/projects.conf"
echo "[$(iss 3 needs-triage - "triage me"),$(iss 5 "" - "unlabelled"),$(iss 9 ready-for-agent - "done"),$(iss 6 wontfix - "no")]" > "$T/gh/example__hive.json"
echo "[$(iss 11 "" - "game2 new"),$(iss 12 ready-for-human - "game2 human")]" > "$T/gh/example__game2.json"
echo "[$(iss 13 needs-triage - "own game new"),$(iss 14 needs-info - "own game asked")]" > "$T/gh/example__project.json"
echo alice > "$T/state/triagemaster"
check "triage: every stacked repo, in stack order" "$(stk triage | tr '\n' '|')" "example/hive 3 triage me|example/hive 5 unlabelled|example/project 13 own game new|example/game2 11 game2 new|"
check "triage: anyone else: exit 1" "$(ACCT=bob stk triage; echo "exit $?")" "exit 1"
printf 'example/game2\nexample/hive\nexample/project\n' > "$T/studio/projects.conf"
check "triage: no top-game distinction" "$(stk triage | tr '\n' '|')" "example/game2 11 game2 new|example/hive 3 triage me|example/hive 5 unlabelled|example/project 13 own game new|"
echo '[]' > "$T/gh/example__hive.json"; echo '[]' > "$T/gh/example__game2.json"; echo '[]' > "$T/gh/example__project.json"
check "triage: nothing untriaged: exit 1" "$(stk triage; echo "exit $?")" "exit 1"

# --- review: the same TM lists open non-draft unlabelled PRs in every stacked repo, its own PRs included
printf 'example/hive\nexample/project\nexample/game2\n' > "$T/studio/projects.conf"
echo '[{"number":40,"title":"waiting","isDraft":false,"labels":[]},{"number":41,"title":"draft","isDraft":true,"labels":[]},{"number":42,"title":"passed","isDraft":false,"labels":[{"name":"review-passed"}]},{"number":43,"title":"blocked","isDraft":false,"labels":[{"name":"review-blocked"}]}]' > "$T/gh/example__hive.prs.json"
echo '[{"number":50,"title":"game2 pr","isDraft":false,"labels":[{"name":"p2"}]}]' > "$T/gh/example__game2.prs.json"
echo '[{"number":60,"title":"my own pr","isDraft":false,"labels":[]}]' > "$T/gh/example__project.prs.json"
check "review: every stacked repo" "$(stk review | tr '\n' '|')" "example/hive 40 waiting|example/project 60 my own pr|example/game2 50 game2 pr|"
check "review: anyone else: exit 1" "$(ACCT=bob stk review; echo "exit $?")" "exit 1"
echo '[]' > "$T/gh/example__hive.prs.json"; echo '[]' > "$T/gh/example__game2.prs.json"; echo '[]' > "$T/gh/example__project.prs.json"
check "review: nothing waiting: exit 1" "$(stk review; echo "exit $?")" "exit 1"
rm -f "$T/studio/projects.conf"
echo '[{"number":61,"title":"solo","isDraft":false,"labels":[]}]' > "$T/gh/example__project.prs.json"
check "review: no stack: this game only" "$(stk review)" "example/project 61 solo"

# --- priority labels (#132): critical first, old p1/p2/p3 read as high/medium/low, unlabelled counts as medium
printf 'example/hive\nexample/game2\nexample/project\nexample/other\n' > "$T/studio/projects.conf"
echo '[]' > "$T/gh/example__project.json"; echo '[]' > "$T/gh/example__other.json"
echo "[$(iss 7 ready-for-agent,high - "hive high")]" > "$T/gh/example__hive.json"
echo "[$(iss 21 ready-for-agent,critical alice "game2 critical")]" > "$T/gh/example__game2.json"
check "next: critical beats high in a higher-ranked repo" "$(stk next)" "example/game2 21 game2 critical"
echo "[$(iss 21 ready-for-agent,p1 alice "game2 old p1")]" > "$T/gh/example__game2.json"
check "next: old p1 ties with high: the higher-ranked repo" "$(stk next)" "example/hive 7 hive high"
echo "[$(iss 7 ready-for-agent,p2 - "hive old p2")]" > "$T/gh/example__hive.json"
check "next: old p1 beats old p2" "$(stk next)" "example/game2 21 game2 old p1"
echo "[$(iss 7 ready-for-agent,p3 - "hive old p3")]" > "$T/gh/example__hive.json"
echo "[$(iss 21 ready-for-agent alice "game2 unlabelled")]" > "$T/gh/example__game2.json"
check "next: unlabelled counts as medium, beats low and p3" "$(stk next)" "example/game2 21 game2 unlabelled"
echo "[$(iss 7 ready-for-agent,medium - "hive medium")]" > "$T/gh/example__hive.json"
check "next: unlabelled ties with medium: the higher-ranked repo" "$(stk next)" "example/hive 7 hive medium"
echo "[$(iss 7 ready-for-agent,p3,high - "hive both")]" > "$T/gh/example__hive.json"
echo "[$(iss 21 ready-for-agent,low alice "game2 low")]" > "$T/gh/example__game2.json"
check "next: a ticket with old and new labels takes the better one" "$(stk next)" "example/hive 7 hive both"
echo '[]' > "$T/gh/example__hive.json"; echo '[]' > "$T/gh/example__game2.json"
rm -f "$T/studio/projects.conf"

# --- no repo access (#225): a repo whose collaborators API says 404 for this account is skipped, never claimed
echo "[]" > "$T/gh/example__hive.9.comments.json"
printf "example/hive\nexample/game2\n" > "$T/studio/projects.conf"
touch "$T/gh/example__game2.noaccess"; rm -f "$T/state"/.can-assign.*
echo "[$(iss 20 ready-for-agent,critical alice "game2 critical")]" > "$T/gh/example__game2.json"
echo "[$(iss 9 ready-for-agent,high - "newer high")]" > "$T/gh/example__hive.json"
check "next: a repo this account cannot be assigned in is skipped" "$(stk next)" "example/hive 9 newer high"
check "ready: it counts 0 there" "$(stk ready | grep '^example/game2 ')" "example/game2 0"
: > "$T/gh/writes.log"
check "claim: no repo access is refused" "$(stk claim example/game2 20; echo "exit $?")" "exit 2"
check "claim: nothing was edited" "$(grep -c 'issue edit' "$T/gh/writes.log")" 0
rm -f "$T/gh/example__game2.noaccess" "$T/state"/.can-assign.*
check "next: with access it wins again" "$(stk next)" "example/game2 20 game2 critical"

echo "stack: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
