#!/bin/bash
# Stall pushes (issue #123, grill round 1 Q4): zero tokens, run by hive-beacon.sh every tick. Each stall below is pushed to the
# hub chat unprompted as one `hive-msg.sh send INFO "stall: ..."` line (the machine channel the hub chat shows; fires keep going
# to ntfy as FIRE through their own scripts). Everything else waits for the daily digest.
#   On the triagemaster (one account, one push), from tm-state.json (hive-tm-state.sh tick, run just before) and the stack:
#     pr       an open PR waiting for a review (HIVE_REVIEW_WAITING_JQ, shared with the self-test: drafts, hold labels and bots are
#              exempt) after STALL_PR_MINUTES (120), in this game or any repo of the project stack (hive-stack.sh list)
#     ask      an ASK to the triagemaster unanswered after STALL_ASK_MINUTES (30)
#     tmidle   the triagemaster's own Claude session idle for STALL_TM_IDLE_MINUTES (45) while ready tickets nobody took or
#              unreviewed PRs exist
#     capped   an account at 100% weekly usage that still holds assigned open tickets
#   On every account, for its own machine:
#     worker   a worktree on an open issue's branch with no open PR and no file change for STALL_WORKER_MINUTES (60)
# Deduped in $HIVE_STATE/stalls-sent.txt (key|epoch): a stall is pushed once while it lasts; when it clears its key is dropped,
# so a recurrence pushes again. When a source cannot be read (gh fails, tm-state.json is missing or bad) the keys it owns are
# carried forward unchanged, so a healthy run after it does not push them again. A send that fails or is dropped by the send
# budget is retried next run. At most STALL_MAX_SENDS (5) pushes per run. Runs at most every STALL_EVERY_SECS (540, under the
# 5 min beacon tick). HIVE_STALLS=0 turns it off. Always exits 0.
. "$(dirname "$0")/hive-env.sh" || exit 0
[ "${HIVE_STALLS:-1}" = 1 ] || exit 0
[ "$SINGLE_ACCOUNT" = 1 ] && exit 0
: "${STALL_PR_MINUTES:=120}" "${STALL_ASK_MINUTES:=30}" "${STALL_TM_IDLE_MINUTES:=45}" "${STALL_WORKER_MINUTES:=60}"
: "${STALL_MAX_SENDS:=5}" "${STALL_EVERY_SECS:=540}"
t=${HIVE_NOW:-$(date -u +%s)}
SENT=$HIVE_STATE/stalls-sent.txt
LAST=$HIVE_STATE/.stalls-last
mkdir -p "$HIVE_STATE" 2>/dev/null
lr=$(cat "$LAST" 2>/dev/null); case $lr in ''|*[!0-9]*) lr=0;; esac
[ $(( t - lr )) -ge "$STALL_EVERY_SECS" ] || exit 0
echo "$t" > "$LAST"
_gh=$(type -P gh 2>/dev/null); _to=$(type -P timeout 2>/dev/null || type -P gtimeout 2>/dev/null)
gh() { if [ -n "$_to" ]; then "$_to" 30 "$_gh" "$@" </dev/null; else "$_gh" "$@" </dev/null; fi; }
items=""   # key<TAB>text, one per stall found this run
failed=""  # key prefixes whose source could not be read this run: their old keys are carried forward
add() { items+="$1"$'\t'"$(printf '%s' "$2" | tr '\n\r\t' '   ' | cut -c1-180)"$'\n'; }
mins() { echo $(( $1 / 60 )); }
ghon() { [ "$TRACKER" = github ] && [ "$PRIVATE" != 1 ] && [ -n "$_gh" ]; }

# ---- the triagemaster's stalls ---------------------------------------------------------------------------------------
if hive_is_triagemaster; then
  st=$HIVE_STATE/tm-state.json
  if [ -s "$st" ] && jq -e 'type == "object"' "$st" >/dev/null 2>&1 &&
     a=$(jq -r --argjson am $((STALL_ASK_MINUTES * 60)) '
      (.asks // [])[] | (.ageSec // 0) as $age | select($age >= $am)
      | ((.text // "") | (capture("\\[(?<q>q[0-9a-z]+)\\]").q // (.[0:40] | gsub("[^A-Za-z0-9]"; "")))) as $q
      | "ask:\($q)\tASK from \(.from // "?") unanswered for \(($age / 60) | floor)m: \(.text // "" | .[0:100])"' "$st" 2>/dev/null) &&
     c=$(jq -r '
      (.workers // [])[] | select(.role != "triagemaster" and (.weeklyUsed // 0) >= 100 and (.assigned // 0) > 0)
      | "capped:\(.handle)\t\(.handle) is at 100% weekly usage and still holds \(.assigned) assigned ticket(s)"' "$st" 2>/dev/null) &&
     waiting=$(jq -r '[(.unassigned // [])[]] | length' "$st" 2>/dev/null) &&
     unrev=$(jq -r '[(.reviewQueue // [])[] | select(.state == "awaiting review")] | length' "$st" 2>/dev/null); then
    while IFS=$'\t' read -r k txt; do [ -n "$k" ] && add "$k" "$txt"; done <<<"$a"$'\n'"$c"
    ca=$(hive_claude_at)
    if [ -z "$ca" ]; then failed+=" tmidle"
    elif [ $(( t - ca )) -ge $(( STALL_TM_IDLE_MINUTES * 60 )) ] && [ $(( ${waiting:-0} + ${unrev:-0} )) -gt 0 ]; then
      add tmidle "the triagemaster ($HIVE_ACCOUNT) has been idle $(mins $(( t - ca )))m with ${waiting:-0} ready ticket(s) nobody took and ${unrev:-0} unreviewed PR(s)"
    fi
  else
    failed+=" ask: capped: tmidle"
  fi
  if ghon; then
    repos=$(bash "$HIVE_DIR/hive-stack.sh" list 2>/dev/null </dev/null); [ -n "$repos" ] || repos=$REPO
    while read -r repo; do
      [ -n "$repo" ] || continue
      if pl=$(gh pr list -R "$repo" -s open -L 100 --json number,title,createdAt,isDraft,labels,author 2>/dev/null) &&
         out=$(printf '%s' "$pl" | jq -er --arg r "$repo" --argjson t "$t" --argjson pm $((STALL_PR_MINUTES * 60)) '
           if type != "array" then error("not a list") else . end
           | [.[] | '"$HIVE_REVIEW_WAITING_JQ"' | ($t - (.createdAt | fromdateiso8601? // $t)) as $age | select($age >= $pm)
              | "pr:\($r)#\(.number)\tPR \($r)#\(.number) has no review label after \(($age / 3600) | floor)h: \(.title // "" | .[0:80])"] | join("\n")' 2>/dev/null); then
        while IFS=$'\t' read -r k txt; do [ -n "$k" ] && add "$k" "$txt"; done <<<"$out"
      else
        failed+=" pr:$repo#"
      fi
    done <<<"$repos"
  fi
fi

# ---- this machine's workers ------------------------------------------------------------------------------------------
if ghon && ol=$(gh issue list -R "$REPO" --state open -L 300 --json number -q '.[].number' 2>/dev/null) &&
   hl=$(gh pr list -R "$REPO" --state open -L 100 --json headRefName -q '.[].headRefName' 2>/dev/null); then
  open=" $(printf '%s' "$ol" | tr '\n' ' ') "; heads=" $(printf '%s' "$hl" | tr '\n' ' ') "
  re1='.*issue-([0-9]+)' re2='^[a-z]+/([0-9]+)-'
  wt=""
  while IFS= read -r line; do
    case $line in "worktree "*) wt=${line#worktree }; continue;; "branch refs/heads/"*) b=${line#branch refs/heads/};; *) continue;; esac
    [ -n "$wt" ] && [ -d "$wt" ] || continue           # a prunable worktree whose directory is gone is not a worker
    i=""; if [[ $b =~ $re1 ]]; then i=${BASH_REMATCH[1]}; elif [[ $b =~ $re2 ]]; then i=${BASH_REMATCH[1]}; fi
    [ -n "$i" ] || continue
    case $open in *" $i "*) ;; *) continue;; esac     # the ticket is closed: nothing to wait for
    case $heads in *" $b "*) continue;; esac          # a PR is open: it waits on review, not on the worker
    [ -n "$(find "$wt" -path "$wt/.git" -prune -o -path "$wt/node_modules" -prune -o -type f -mmin "-$STALL_WORKER_MINUTES" -print 2>/dev/null | head -n 1)" ] && continue
    gd=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null)
    [ -n "$gd" ] && [ -n "$(find "$gd/index" "$gd/HEAD" -mmin "-$STALL_WORKER_MINUTES" 2>/dev/null)" ] && continue
    add "worker:$HIVE_ACCOUNT:$i" "$HIVE_ACCOUNT's worker on #$i ($b) has made no progress for ${STALL_WORKER_MINUTES}m+ and has no PR"
  done < <(git -C "$ROOT" worktree list --porcelain 2>/dev/null)
elif ghon; then
  failed+=" worker:$HIVE_ACCOUNT:"
fi

# ---- push what is new, forget what cleared -----------------------------------------------------------------------------
touch "$SENT" 2>/dev/null
: > "$SENT.new"; sends=0
while IFS=$'\t' read -r k txt; do
  [ -n "$k" ] || continue
  awk -F'|' -v k="$k" '$1 == k { f = 1 } END { exit !f }' "$SENT.new" && continue   # the same stall twice in one run
  old=$(awk -F'|' -v k="$k" '$1 == k { print $2; exit }' "$SENT")
  if [ -n "$old" ]; then echo "$k|$old" >> "$SENT.new"; continue; fi
  [ "$sends" -lt "$STALL_MAX_SENDS" ] || continue
  sends=$((sends + 1))
  if bash "$HIVE_DIR/hive-msg.sh" send INFO "stall: $txt" </dev/null >/dev/null 2>>"$HIVE_STATE/beacon.log"; then
    echo "$k|$t" >> "$SENT.new"
  else
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) stalls: push for $k not sent, will retry next run" >> "$HIVE_STATE/beacon.log"
  fi
done <<<"$items"
# a source that could not be read this run keeps its old keys, so the next healthy run does not push them again
for pre in $failed; do
  while IFS='|' read -r k e; do
    [ -n "$k" ] || continue
    case $k in "$pre"*) awk -F'|' -v k="$k" '$1 == k { f = 1 } END { exit !f }' "$SENT.new" || echo "$k|$e" >> "$SENT.new";; esac
  done < "$SENT"
done
mv "$SENT.new" "$SENT"
exit 0
