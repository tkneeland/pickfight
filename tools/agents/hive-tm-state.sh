#!/bin/bash
# The triagemaster's state record and the hub chat's orders (issue #149, "Hub chat is the TM"). Zero tokens, triagemaster only.
#   hive-tm-state.sh tick                 one pass (hive-beacon.sh runs it every tick): takes back unstarted tickets from accounts at
#                                         100% weekly usage for TM_TAKEBACK_HOURS (issue #125), assigns ready tickets nobody took after
#                                         the nudge window to the account with headroom, then writes $HIVE_STATE/tm-state.json
#   hive-tm-state.sh note <action> [activity]   the session records what it just did (and, optionally, what it is doing now)
#   hive-tm-state.sh offer <n> <handle> [reason] the session records that it offered ready ticket #n to <handle> (restarts the nudge window)
#   hive-tm-state.sh order assign <n> <handle>   a studio member's order from the hub chat: assign issue #n to <handle>
#   hive-tm-state.sh order release <n>           ... unassign issue #n and post RELEASE
#   hive-tm-state.sh order merge <pr>            ... merge PR #pr, ONLY when it is an open, non-draft PR with green checks whose review-passed
#                                                label is newer than its head commit (rule 12); it fails closed on any GitHub error
#   hive-tm-state.sh show                 print tm-state.json
# Every order prints one result line starting OK or REFUSED; the session answers the order's ASK with it (ANSWER [q<id>] <line>).
# Arguments are validated strictly (numbers are digits, handles are account names); nothing else is accepted.
# The voice runner (hive-voice.mjs) sends tm-state.json to the hub over its authenticated socket whenever it changes; the hub
# shows it to the chat as context.tm. Nothing here is a setting: the file is a report of what the TM did and why.
# Env knobs: TM_NUDGE_MINUTES (30: a ready ticket nobody took for this long, since first seen or last offered, is assigned),
# HIVE_TM_AUTOASSIGN=0 (never assign on its own), HIVE_TM_MAX_UNASSIGNED (20 rows in the record), HIVE_TM_GH_TIMEOUT (30 s per gh call),
# TM_TAKEBACK_HOURS (12: an account seen at 100% weekly for this long loses its unstarted tickets to the TM), HIVE_TM_TAKEBACK=0 (never).
. "$(dirname "$0")/hive-env.sh" || exit 0
: "${TM_NUDGE_MINUTES:=30}" "${HIVE_TM_MAX_UNASSIGNED:=20}" "${HIVE_TM_GH_TIMEOUT:=30}" "${TM_TAKEBACK_HOURS:=12}"
# every gh call here has no stdin (a heredoc-fed loop must not have its input eaten) and a time limit when `timeout` exists
_gh=$(type -P gh 2>/dev/null); _to=$(type -P timeout 2>/dev/null || type -P gtimeout 2>/dev/null)
gh() { if [ -n "$_to" ]; then "$_to" "$HIVE_TM_GH_TIMEOUT" "$_gh" "$@" </dev/null; else "$_gh" "$@" </dev/null; fi; }
NOTE=$HIVE_STATE/tm-note.json
OFFERS=$HIVE_STATE/tm-offers.log        # epoch|ticket|handle|reason
SEEN=$HIVE_STATE/tm-seen.txt            # ticket|epoch first seen ready and unassigned
DECISIONS=$HIVE_STATE/tm-decisions.log  # epoch|ticket|handle|reason
FAILS=$HIVE_STATE/tm-assign-fail.txt    # ticket|epoch of the last failed assignment (10 minute backoff)
CAPPED=$HIVE_STATE/tm-capped.txt        # handle|epoch first seen at 100% weekly (cleared when a beacon shows less)
TAKEN=$HIVE_STATE/tm-takeback.log       # epoch|ticket|from: taken back once; a ticket handed back is never taken again
OUT=$HIVE_STATE/tm-state.json
now() { echo "${HIVE_NOW:-$(date -u +%s)}"; }
clip() { printf '%s' "$1" | tr '\n\r' '  ' | cut -c1-"${2:-200}"; }
mkdir -p "$HIVE_STATE" 2>/dev/null
note_set() {  # note_set <action> [activity]
  local t old; t=$(now); old=$(cat "$NOTE" 2>/dev/null); [ -n "$old" ] || old='{}'
  printf '%s' "$old" | jq --arg a "$(clip "$1")" --arg act "$(clip "${2:-}")" --argjson t "$t" \
    '. + {action: $a, actionAt: $t} + (if $act != "" then {activity: $act, activityAt: $t} else {} end)' > "$NOTE.tmp" && mv "$NOTE.tmp" "$NOTE"
}
# record_assign <ticket> <handle> <reason> <how>: the one place an assignment is bookkept and the assignee woken (an ASK @handle wakes
# its triage watcher; the answer is not needed)
record_assign() {
  local t; t=$(now)
  printf '%s|%s|%s|%s\n' "$t" "$1" "$2" "$(clip "$3" 160 | tr '|' '/')" >> "$DECISIONS"
  printf '%s|%s|%s|%s\n' "$t" "$1" "$2" "$4" >> "$OFFERS"
  note_set "assigned #$1 to $2: $3"
  bash "$HIVE_DIR/hive-msg.sh" send ASK "@$2 #$1 is assigned to you by the triagemaster ($4): start it. No answer needed." </dev/null >/dev/null 2>&1 || true
}
refuse() { echo "REFUSED: $*"; exit 1; }
# issue_json <n>: the issue as GitHub's issues API gives it, or fail (closed)
issue_json() { local o; o=$(gh api "repos/$REPO/issues/$1" 2>/dev/null) || return 1; printf '%s' "$o" | jq -e 'type == "object" and has("number")' >/dev/null 2>&1 || return 1; printf '%s' "$o"; }

cmd=${1:-}; [ $# -gt 0 ] && shift
case $cmd in
  note)
    [ -n "${1:-}" ] || { echo "usage: hive-tm-state.sh note <action> [activity]"; exit 2; }
    note_set "$1" "${2:-}"; exit 0;;
  offer)
    case ${1:-} in ''|*[!0-9]*) echo "usage: hive-tm-state.sh offer <n> <handle> [reason]"; exit 2;; esac
    [ -n "${2:-}" ] || { echo "usage: hive-tm-state.sh offer <n> <handle> [reason]"; exit 2; }
    printf '%s|%s|%s|%s\n' "$(now)" "$1" "$2" "$(clip "${3:-offered}" 120 | tr '|' '/')" >> "$OFFERS"
    exit 0;;
  show) cat "$OUT" 2>/dev/null || echo '{}'; exit 0;;
  tick|order) ;;
  *) echo "usage: hive-tm-state.sh tick|note|offer|order|show"; exit 2;;
esac

# ---- orders (from a studio member, via the hub chat and its relay ASK) ----------------------------------------------------
if [ "$cmd" = order ]; then
  verb=${1:-}; [ $# -gt 0 ] && shift
  hive_is_triagemaster || refuse "$HIVE_ACCOUNT is not the triagemaster"
  [ "$TRACKER" = github ] && [ "$PRIVATE" != 1 ] || refuse "orders need the GitHub tracker"
  n=${1:-}; case $n in ''|*[!0-9]*) refuse "the number must be digits only";; esac
  [ ${#n} -le 9 ] || refuse "the number is too long"
  case $verb in
    assign)
      h=${2:-}; [ $# -eq 2 ] || refuse "assign takes a number and one account"
      case ${h#@} in ''|*[!A-Za-z0-9-]*) refuse "not an account name";; esac
      known=""; for x in $(hive_handles); do [ "$(printf %s "$x" | tr A-Z a-z)" = "$(printf %s "${h#@}" | tr A-Z a-z)" ] && known=$x; done
      [ -n "$known" ] || refuse "$h is not an account in this hive"
      hive_is_out "$known" && refuse "$known is switched out in the hub and takes no tickets"
      ij=$(issue_json "$n") || refuse "could not read #$n on GitHub"
      printf '%s' "$ij" | jq -e '(.pull_request | not) and .state == "open"' >/dev/null || refuse "#$n is not an open issue (a PR or a closed one cannot be assigned)"
      gh issue edit "$n" --repo "$REPO" --add-assignee "$known" >/dev/null 2>&1 || refuse "GitHub would not assign #$n to $known"
      ij=$(issue_json "$n") && printf '%s' "$ij" | jq -e --arg h "$known" 'any(.assignees[]; .login | ascii_downcase == ($h | ascii_downcase))' >/dev/null || refuse "assigning #$n to $known did not take effect"
      record_assign "$n" "$known" "ordered from the hub chat" ordered
      echo "OK: assigned #$n to $known"; exit 0;;
    release)
      [ $# -eq 1 ] || refuse "release takes only a number"
      ij=$(issue_json "$n") || refuse "could not read #$n on GitHub"
      printf '%s' "$ij" | jq -e '(.pull_request | not) and .state == "open"' >/dev/null || refuse "#$n is not an open issue (a PR cannot be released)"
      cur=$(printf '%s' "$ij" | jq -r '[.assignees[].login] | join(" ")')
      [ -n "$cur" ] || refuse "#$n has no assignee: nothing to release"
      for a in $cur; do gh issue edit "$n" --repo "$REPO" --remove-assignee "$a" >/dev/null 2>&1 || refuse "GitHub would not remove $a from #$n"; done
      ij=$(issue_json "$n") && [ "$(printf '%s' "$ij" | jq '.assignees | length')" = 0 ] || refuse "#$n still has an assignee after the release"
      bash "$HIVE_DIR/hive-msg.sh" send RELEASE "$n" </dev/null >/dev/null 2>&1 || true
      note_set "released #$n (was $cur): ordered in the hub chat"
      echo "OK: released #$n (was $cur)"; exit 0;;
    merge)
      [ $# -eq 1 ] || refuse "merge takes only a number"
      # rule 12, failing closed: every read must succeed and every condition hold, or nothing is merged
      [ "${REQUIRE_REVIEW_PASS:-1}" = 1 ] || refuse "this hive does not require review passes, so an order cannot vouch for one; merge is left to the normal path"
      pj=$(gh pr view "$n" --repo "$REPO" --json state,isDraft,headRefOid,mergeable,labels,statusCheckRollup,commits 2>/dev/null) && printf '%s' "$pj" | jq -e 'type == "object" and has("headRefOid")' >/dev/null 2>&1 || refuse "#$n is not a PR I can read (an issue number, or GitHub failed)"
      printf '%s' "$pj" | jq -e '.state == "OPEN" and (.isDraft | not)' >/dev/null || refuse "PR #$n is not open and ready (closed, merged or a draft)"
      printf '%s' "$pj" | jq -e '[.labels[].name] | (index("review-passed") != null) and (index("review-blocked") == null)' >/dev/null || refuse "PR #$n has not passed the review gate (review-blocked or no review-passed); it is not merged"
      printf '%s' "$pj" | jq -e '.mergeable != "CONFLICTING"' >/dev/null || refuse "PR #$n conflicts with the main branch"
      printf '%s' "$pj" | jq -e '[.statusCheckRollup[]? | (.conclusion // .state // "")] | all(. == "SUCCESS" or . == "NEUTRAL" or . == "SKIPPED")' >/dev/null || refuse "PR #$n's checks are not all green"
      sha=$(printf '%s' "$pj" | jq -r '.headRefOid'); cd_=$(printf '%s' "$pj" | jq -r '.commits[-1].committedDate // empty')
      lab=$(gh api "repos/$REPO/issues/$n/events" --paginate --jq '.[] | select(.event == "labeled" and .label.name == "review-passed") | .created_at' 2>/dev/null | tail -n 1)
      [ -n "$cd_" ] && [ -n "$lab" ] || refuse "cannot tell whether PR #$n's review covers its latest commit"
      [[ $lab > $cd_ || $lab == "$cd_" ]] || refuse "PR #$n changed after its review-passed label (new commit $cd_ is newer than the review $lab); it needs a fresh review"
      hive_review_pass_ok "$REPO" "$n" || refuse "PR #$n's review pass does not count (rule 12 provenance); it is not merged"
      gh pr merge "$n" --repo "$REPO" "$(hive_merge_flag)" --match-head-commit "$sha" >/dev/null 2>&1 || refuse "GitHub would not merge PR #$n (conflicts, failing checks or a new push)"
      note_set "merged PR #$n: ordered in the hub chat"
      echo "OK: merged PR #$n"; exit 0;;
    *) refuse "unknown order '$verb' (assign, release, merge)";;
  esac
fi

# ---- tick ---------------------------------------------------------------------------------------------------------------
hive_is_triagemaster || exit 0
[ "$SINGLE_ACCOUNT" = 1 ] && exit 0
t=$(now)
issues='[]'; prs='[]'; events='[]'
if [ "$TRACKER" = github ] && [ "$PRIVATE" != 1 ]; then
  i=$(gh issue list --repo "$REPO" --state open -L 200 --json number,title,labels,assignees,createdAt 2>/dev/null) && printf '%s' "$i" | jq -e 'type == "array"' >/dev/null 2>&1 && issues=$i
  p=$(gh pr list --repo "$REPO" --state open -L 100 --json number,title,author,createdAt,isDraft,labels,headRefName,body,reviewRequests 2>/dev/null) && printf '%s' "$p" | jq -e 'type == "array"' >/dev/null 2>&1 && prs=$p
  # one call for how long each PR has been in its review state: the newest review-passed / review-blocked label events of the repo
  ev=$(gh api "repos/$REPO/issues/events?per_page=100" --jq '[.[] | select(.event == "labeled" and (.label.name == "review-passed" or .label.name == "review-blocked")) | {n: .issue.number, l: .label.name, at: .created_at}]' 2>/dev/null) && printf '%s' "$ev" | jq -e 'type == "array"' >/dev/null 2>&1 && events=$ev
fi
ptk=$(hive_pr_tickets "$prs")   # tickets an open PR already works on are not waiting for anyone
# ready tickets nobody took, in issue order: number|conflict-risk|urgent (critical or high)|blocked|title (meta tickets and tickets with a PR are left out)
ready=$(printf '%s' "$issues" | jq -r --arg skip " ${META_TICKETS:-} $ptk " '[.[] | select(any(.labels[]; .name == "ready-for-agent")) | select((.assignees | length) == 0)
  | select(. as $i | ($skip | contains(" \($i.number) ")) | not)] | sort_by(.number) | .[] | "\(.number)|\(any(.labels[]; .name == "conflict-risk"))|\(any(.labels[]; .name == "critical" or .name == "high" or .name == "p1"))|\(any(.labels[]; .name | test("blocked"; "i")))|\(.title | gsub("[|\n\r]"; " ") | .[0:80])"')
# per-account worker state, read once per tick: beacon age, stops, the reason an idle one idles, and whether it has headroom
workers='[]'; cand=""; skips=""
touch "$CAPPED" 2>/dev/null; : > "$CAPPED.new"
for h in $(hive_handles); do
  hive_beacon "$h"; out=0; hive_is_out "$h" && out=1
  res=0; hive_is_reserve "$h" && res=1
  pa=$b_age; [ "$pa" -ge 999999 ] && pa=-1
  stale=false; [ "$pa" -lt 0 ] || [ "$b_age" -ge "$BEACON_STALE_SECS" ] && stale=true
  thr=false; hive_dev_throttled "$h" && thr=true   # at its own 5h or weekly stop (returns 0 when throttled)
  ag=$(hive_peer_agents "$h"); [ "$h" = "$HIVE_ACCOUNT" ] && ag=$(hive_live_agents | grep -c .)
  as=$(printf '%s' "$issues" | jq --arg h "$h" '[.[] | select(any(.assignees[]; .login == $h))] | length')
  ra=$(printf '%s' "$issues" | jq --arg h "$h" '[.[] | select(any(.assignees[]; .login == $h)) | select(any(.labels[]; .name == "ready-for-agent"))] | length')
  reason=""; [ "$h" != "$HIVE_ACCOUNT" ] && reason=$(hive_idle_reason "$h" "$ag" "$ra" 2>/dev/null | head -n 1)   # a subshell: b_* stay as read above
  [ -z "$reason" ] && [ "$stale" = true ] && reason="offline: no fresh usage beacon"
  [ "$out" = 1 ] && reason="switched out in the hub"
  idlework=false; case $ag in ''|*[!0-9]*) ;; *) [ "$ag" = 0 ] && [ "$ra" -gt 0 ] && [ "$stale" = false ] && [ "$thr" = false ] && [ "$out" = 0 ] && idlework=true;; esac
  quiet=0; hive_quiet "$h" && quiet=1
  # since when it has been at 100% weekly: a fresh beacon at 100 keeps (or starts) the mark, one below 100 clears it, and an
  # unknown reading (no or stale beacon) keeps the old mark without starting one
  cs=$(awk -F'|' -v h="$h" '$1 == h { print $2; exit }' "$CAPPED")
  case ${b_used:-} in ''|*[!0-9]*) [ "$stale" = true ] || cs="";; *) if [ "$stale" = true ]; then :; elif [ "$b_used" -ge 100 ]; then cs=${cs:-$t}; else cs=""; fi;; esac
  [ -n "$cs" ] && [ "$h" != "$HIVE_ACCOUNT" ] && echo "$h|$cs" >> "$CAPPED.new"
  role=dev; [ "$h" = "$HIVE_ACCOUNT" ] && role=triagemaster; [ "$res" = 1 ] && role=reserve
  workers=$(printf '%s' "$workers" | jq --arg h "$h" --arg role "$role" --argjson out "$out" --argjson pa "$pa" --argjson stale "$stale" --argjson thr "$thr" \
    --arg wu "${b_used:-}" --arg fu "${b_p5:-}" --arg ag "$ag" --argjson as "$as" --argjson ra "$ra" --arg reason "$(clip "$reason" 120)" --argjson iw "$idlework" --arg cs "$cs" \
    '. + [{handle: $h, role: $role, out: ($out == 1), weeklyUsed: ($wu | tonumber? // null), fiveHourUsed: ($fu | tonumber? // null), agents: ($ag | tonumber? // null),
       beaconAgeSec: (if $pa < 0 then null else $pa end), beaconStale: $stale, atStop: $thr, assigned: $as, ready: $ra, idleWithWork: $iw, cappedSince: ($cs | tonumber? // null), reason: (if $reason == "" then null else $reason end)}]')
  # headroom: in, not reserve, a fresh beacon, not at a 5h or weekly stop, fewer ready tickets than PEER_QUEUE_MIN
  if   [ "$out" = 1 ]; then skips="$skips $h switched out;"
  elif [ "$res" = 1 ]; then skips="$skips $h reserve;"
  elif [ "$stale" = true ]; then skips="$skips $h offline (no fresh beacon);"
  elif [ "$thr" = true ]; then skips="$skips $h at its stop;"
  elif [ "$ra" -ge "$PEER_QUEUE_MIN" ]; then skips="$skips $h queue full;"
  else cand="$cand$ra|${b_used:-0}|$quiet|$h
"; fi
done
cand=$(printf '%s' "$cand" | grep . | sort -t'|' -k1,1n -k2,2n)   # fewest ready tickets, then least weekly used
mv "$CAPPED.new" "$CAPPED"

# take back (issue #125): an account at 100% weekly for TM_TAKEBACK_HOURS or more cannot start its tickets before the reset, so the
# TM takes each assigned ready ticket of it that has no branch or PR, works it itself and says why on the ticket. Each ticket is
# taken back from an account at most once, so the owner can hand it back after the reset without the TM taking it again.
touch "$TAKEN" 2>/dev/null
if [ "${HIVE_TM_TAKEBACK:-1}" = 1 ] && [ "$TRACKER" = github ] && [ "$PRIVATE" != 1 ]; then
  while IFS='|' read -r h cs; do
    [ -n "$h" ] && [ $(( t - cs )) -ge $(( TM_TAKEBACK_HOURS * 3600 )) ] || continue
    hrs=$(( (t - cs) / 3600 ))
    for n in $(printf '%s' "$issues" | jq -r --arg h "$h" --arg skip " ${META_TICKETS:-} $ptk " '.[] | select(any(.labels[]; .name == "ready-for-agent"))
        | select(any(.assignees[]; .login == $h)) | select(. as $i | ($skip | contains(" \($i.number) ")) | not) | .number'); do
      hive_ticket_in_progress "$n" "$ptk" && continue
      awk -F'|' -v n="$n" -v h="$h" '$2 == n && $3 == h { f = 1 } END { exit !f }' "$TAKEN" && continue
      gh issue edit "$n" --repo "$REPO" --remove-assignee "$h" --add-assignee "$HIVE_ACCOUNT" >/dev/null 2>&1 || continue
      printf '%s|%s|%s\n' "$t" "$n" "$h" >> "$TAKEN"
      gh issue comment "$n" --repo "$REPO" --body "Taken back by the triagemaster ($HIVE_ACCOUNT): @$h has been at 100% of its weekly usage for ${hrs}h, so it cannot start this before its reset, and nothing was started (no branch or PR). The triagemaster works it now. The owner can hand it back after the reset; it will not be taken again." >/dev/null 2>&1 || true
      printf '%s|%s|%s|%s\n' "$t" "$n" "$HIVE_ACCOUNT" "taken back from $h: at 100% weekly for ${hrs}h, nothing started" >> "$DECISIONS"
      note_set "took back #$n from $h (100% weekly for ${hrs}h, nothing started); working it myself"
    done
  done < "$CAPPED"
fi

touch "$SEEN" "$OFFERS" "$DECISIONS" "$FAILS" 2>/dev/null
waiting=" $(printf '%s\n' "$ready" | cut -d'|' -f1 | tr '\n' ' ')"
: > "$SEEN.new"
while IFS='|' read -r n fs; do [ -n "$n" ] && case $waiting in *" $n "*) echo "$n|$fs" >> "$SEEN.new";; esac; done < "$SEEN"
rows='[]'; nrows=0
while IFS='|' read -r n cr urgent blk title; do
  [ -n "$n" ] || continue
  fs=$(awk -F'|' -v n="$n" '$1 == n { print $2; exit }' "$SEEN.new"); [ -n "$fs" ] || { fs=$t; echo "$n|$t" >> "$SEEN.new"; }
  lo=$(awk -F'|' -v n="$n" '$2 == n { l = $0 } END { print l }' "$OFFERS")   # newest offer of this ticket
  oat=""; oto=""; [ -n "$lo" ] && { oat=${lo%%|*}; oto=$(printf '%s' "$lo" | cut -d'|' -f3); }
  base=$fs; [ -n "$oat" ] && [ "$oat" -gt "$base" ] && base=$oat
  waited=$(( t - base )); reason=""; lf=$(awk -F'|' -v n="$n" '$1 == n { l = $2 } END { print l }' "$FAILS")
  if [ "$blk" = true ]; then reason="blocked: it carries a blocked label, so it is not offered"
  elif [ "$cr" = true ]; then reason="conflict-risk: only the TM orders it (rule 6), so it is never assigned automatically"
  elif hive_ticket_in_progress "$n" "$ptk"; then reason="a branch for it is already pushed but nobody is assigned: not reassigned; the TM checks who owns it"
  elif [ "${HIVE_TM_AUTOASSIGN:-1}" != 1 ]; then reason="auto-assign is off; waiting for the TM session to offer it"
  elif [ $waited -lt $(( TM_NUDGE_MINUTES * 60 )) ]; then reason="waiting for a taker: $(( waited / 60 ))m of the ${TM_NUDGE_MINUTES}m nudge window"
  elif [ -n "$lf" ] && [ $(( t - lf )) -lt 600 ]; then reason="assigning failed $(( (t - lf) / 60 ))m ago; retrying after a 10 minute backoff"
  else
    pick=""; tried=0
    while IFS='|' read -r ra used q h; do   # the next candidate on a failed assignment; in its quiet hours only critical and high
      [ -n "$h" ] || continue
      [ "$q" = 1 ] && [ "$urgent" != true ] && continue
      tried=1
      if gh issue edit "$n" --repo "$REPO" --add-assignee "$h" >/dev/null 2>&1; then pick=$h; break; fi
    done <<EOC
$cand
EOC
    if [ -n "$pick" ]; then
      record_assign "$n" "$pick" "no taker for $(( waited / 60 ))m after the nudge window; $pick has headroom" auto-assigned
      cand=$(printf '%s\n' "$cand" | awk -F'|' -v p="$pick" 'BEGIN{OFS="|"} $4 == p { $1 = $1 + 1 } { print }' | sort -t'|' -k1,1n -k2,2n)   # re-rank for the next ticket
      continue   # assigned: no longer waiting
    fi
    if [ $tried = 1 ]; then reason="assigning failed on every candidate; retrying after a 10 minute backoff"; echo "$n|$t" >> "$FAILS"
    elif [ -n "$cand" ]; then reason="no taker for $(( waited / 60 ))m; the accounts with headroom are in their quiet hours and it is not critical or high"
    else reason="no taker for $(( waited / 60 ))m and no account has headroom:${skips:- none in this hive}"; fi
  fi
  nrows=$((nrows+1)); [ $nrows -gt "$HIVE_TM_MAX_UNASSIGNED" ] && continue
  rows=$(printf '%s' "$rows" | jq --argjson n "$n" --arg title "$title" --arg reason "$(clip "$reason" 200)" --arg oto "$oto" --arg oat "$oat" --argjson fs "$fs" \
    '. + [{number: $n, title: $title, reason: $reason, offeredTo: (if $oto == "" then null else $oto end), offeredAt: ($oat | tonumber? // null), firstSeenAt: $fs}]')
done <<EOT
$ready
EOT
mv "$SEEN.new" "$SEEN"
# the review queue: open non-draft PRs, who must act next (the requested reviewer, else the author when blocked, else the TM), and how long
# the PR has been in its current review state (its last review label), falling back to its age
rq=$(printf '%s' "$prs" | jq --argjson t "$t" --arg me "$HIVE_ACCOUNT" --argjson ev "$events" '[.[] | select(.isDraft | not) | (.labels | map(.name)) as $l | .number as $num
  | (if ($l | index("review-blocked")) then "review blocked" elif ($l | index("review-passed")) then "review passed" else "awaiting review" end) as $st
  | ([$ev[] | select(.n == $num and (($st == "review blocked" and .l == "review-blocked") or ($st == "review passed" and .l == "review-passed"))) | .at] | max) as $since
  | {pr: .number, title: (.title | .[0:80]), author: (.author.login // null), state: $st,
     holder: (if (.reviewRequests // [] | length) > 0 and $st == "awaiting review" then (.reviewRequests[0].login // .reviewRequests[0].name // $me)
              elif $st == "review blocked" then (.author.login // $me) else $me end),
     ageSec: ($t - (($since // .createdAt) | fromdateiso8601? // $t))}] | sort_by(-.ageSec) | .[0:20]')
# open ASKs to the TM: an ASK (@me, @tm or a broadcast) in the last 24h with a [q<id>] tag and no ANSWER of mine carrying it
asks=$(awk -F'|' -v me="$HIVE_ACCOUNT" -v t="$t" '
  $3 == "ASK" && $1 + 0 >= t - 86400 { txt = $0; sub(/^[^|]*\|[^|]*\|[^|]*\|/, "", txt); if (match(txt, /\[q[0-9a-z]+\]/)) { q = substr(txt, RSTART + 1, RLENGTH - 2); if ($2 != me && (txt ~ ("^@" me "[ :,]") || txt ~ /^@[Tt][Mm][ :,]/ || txt !~ /^@/)) { ask[q] = $1 "|" $2 "|" txt } } }
  $3 == "ANSWER" && $2 == me { txt = $0; sub(/^[^|]*\|[^|]*\|[^|]*\|/, "", txt); if (match(txt, /\[q[0-9a-z]+\]/)) done[substr(txt, RSTART + 1, RLENGTH - 2)] = 1 }
  END { for (q in ask) if (!(q in done)) print ask[q] }' "$HIVE_INBOX" 2>/dev/null | sort -t'|' -k1,1n |
  jq -R -s --argjson t "$t" '[split("\n")[] | select(length > 0) | split("|") | {from: .[1], text: (.[2:] | join("|") | .[0:160]), ageSec: ($t - (.[0] | tonumber))}] | .[0:20]')
[ -n "$asks" ] || asks='[]'
dec=$(tail -n 10 "$DECISIONS" | awk -F'|' 'NF >= 4' | jq -R -s '[split("\n")[] | select(length > 0) | split("|") | {at: (.[0] | tonumber), ticket: (.[1] | tonumber), to: .[2], reason: (.[3:] | join("|"))}]')
[ -n "$dec" ] || dec='[]'
note=$(cat "$NOTE" 2>/dev/null); [ -n "$note" ] || note='{}'
hive_tm_mode
jq -n --arg repo "$REPO" --arg holder "$HIVE_ACCOUNT" --argjson t "$t" --argjson note "$note" --argjson un "$rows" --argjson rq "$rq" --argjson asks "$asks" \
  --argjson workers "$workers" --argjson dec "$dec" --arg tmm "$tm_mode" --argjson nudge "$TM_NUDGE_MINUTES" \
  '{v: 1, repo: $repo, holder: $holder, tickAt: $t, ticketMaker: $tmm, nudgeMinutes: $nudge,
    lastAction: (if $note.action then {text: $note.action, at: $note.actionAt} else null end),
    activity: (if $note.activity then {text: $note.activity, at: $note.activityAt} else null end),
    unassigned: $un, decisions: $dec, reviewQueue: $rq, asks: $asks, workers: $workers}' > "$OUT.tmp" 2>>"$HIVE_STATE/beacon.log" && mv "$OUT.tmp" "$OUT"
exit 0
