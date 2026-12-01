#!/bin/bash
# Triagemaster self-check (docs/agents/hive.md rule 19). One pass, zero tokens: prints one PASS / WARN / FAIL / INFO line per
# duty, each FAIL with the fix, and exits 1 when anything FAILs. Run it at AT session start, on taking the role
# (succession), and when the watcher wakes with TM_CHECK_FAIL (it runs this every 6h, and wakes within the hour when
# Discord stops answering).
#   hive-tm-check.sh            all checks
#   hive-tm-check.sh --quiet    print only WARN / FAIL lines (the watcher uses this)
# Watchers count as running from their own heartbeat in this account's $HIVE_STATE (portable, per account): the triage
# watcher touches .triage-watch-alive every tick, the msg supervisor rewrites msg-status.json every minute.
# HIVE_TM_CHECK_SKIP_PROCS=1 skips the watcher checks (tests).
. "$(dirname "$0")/hive-env.sh" || exit 1
# Every gh call has a time limit and no stdin (issue #230: a half-open connection hangs gh, and the beacon tick with it).
_gh=$(type -P gh 2>/dev/null)
gh() { hive_timeout "${HIVE_GH_TIMEOUT:-30}" "${_gh:-gh}" "$@" </dev/null; }
QUIET=0; [ "${1:-}" = --quiet ] && QUIET=1
fails=0
say() { local lvl=$1; shift; [ "$lvl" = FAIL ] && fails=$((fails+1))
  [ "$QUIET" = 1 ] && [ "$lvl" != FAIL ] && [ "$lvl" != WARN ] && return 0; echo "$lvl $*"; }
age() { hive_file_age "$1"; }
case $(uname -s) in MINGW*|MSYS*|CYGWIN*) HIVE_WIN=1;; *) HIVE_WIN=0;; esac
start_cmd() {  # how to (re)start one supervised watcher on this platform
  if [ "$HIVE_WIN" = 1 ]; then echo "run tools/agents/windows/hive-start.ps1"
  else echo "screen -dmS $(hive_screen "$1") bash -c 'HIVE_ACCOUNT=$HIVE_ACCOUNT bash tools/agents/windows/hive-supervise.sh $1'"; fi; }

# 1. Role (rule 7). Every other check still runs, so a stand-in can verify itself before taking over.
tm=$(hive_triagemaster)
if hive_is_triagemaster; then say PASS "triagemaster is $HIVE_ACCOUNT"
else say INFO "triagemaster is $tm, not $HIVE_ACCOUNT (checks below are for whoever holds the role)"; fi

# 1b. TM liveness (issue #185, hive.md "TM liveness"): where the verdict came from, the holder's lease, and whether this account's
#     own tick reaches the hub (an account whose ticks never arrive can never hold a lease, so it silently loses the role).
if [ "$SINGLE_ACCOUNT" != 1 ]; then
  now=$(date +%s); src=""; rsn=""; { read -r src rsn _; } 2>/dev/null < "$HIVE_STATE/.tm-verdict"
  ht=$(hive_tm_tick_of "$tm"); hta="never"; [ "${ht:-0}" -gt 0 ] && hta="$(( (now - ht) / 60 )) min ago"
  say INFO "TM verdict from ${src:-unknown} (${rsn:--}); holder $tm last ticked $hta"
  [ -f "$HIVE_STATE/.tm-tick-why" ] && say INFO "this account is not ticking: $(cat "$HIVE_STATE/.tm-tick-why") (it holds no lease until that clears)"
  own=$(age "$HIVE_STATE/tm-tick"); mt=$(hive_tm_tick_of "$HIVE_ACCOUNT")
  if [ "$own" -lt 600 ]; then
    if [ ! -f "$HIVE_STATE/peer-ticks.txt" ]; then
      say WARN "this machine has no peer-ticks.txt: its hub runner is too old to relay ticks (update hive-voice.mjs and restart it, hive.sh voice), so the hive sees its TM lease only through channel TICKs"
    elif [ "${mt:-0}" -le 0 ] || [ $(( now - mt )) -ge 600 ]; then
      if hive_is_triagemaster; then lvl=FAIL; else lvl=WARN; fi
      say $lvl "this account ticks locally but its tick is not reaching the hub or the channel (newest seen $( [ "${mt:-0}" -gt 0 ] && echo "$(( (now - mt) / 60 )) min ago" || echo never)): check the hub runner (hive.sh voice) and msg.conf, or the role moves to the next account within $(( TM_LEASE_SECS / 60 )) min"
    else say PASS "TM tick reaches the hub ($(( (now - mt) / 60 )) min ago)"; fi
  fi
fi

# 1c. Stale sibling checkouts (issue #239). Every game checkout of this account on this machine runs its own supervisors, and
#     ONE of them runs the account's hub runner for all of them; a checkout whose hive tooling differs from this one (an older
#     hive-voice.mjs with no tick relay, a supervisor without the one-runner lock) can hold the hub slot and lose the TM tick.
#     Each state dir's `checkout` file (hive-join.sh) names its tools/agents folder; the state dirs are this one's siblings
#     (<hive>/<owner__repo>/<handle>, as hive-voice.mjs's projectDirs). Line endings are ignored. WARN only.
same_text() { [ "$(printf '%s' "$1" | tr -d '\r')" = "$(printf '%s' "$2" | tr -d '\r')" ]; }
same_file() { [ ! -e "$1" ] && [ ! -e "$2" ] && return 0; [ -f "$1" ] && [ -f "$2" ] && same_text "$(cat "$1")" "$(cat "$2")"; }
mf_ver() { sed -n 's/^# claude-hive //p' "$1/MANIFEST" 2>/dev/null | head -n 1; }
sroot=${HIVE_STATE%/*}; sroot=${sroot%/*}
for cf in "$sroot"/*__*/"$HIVE_ACCOUNT"/checkout; do
  [ -f "$cf" ] || continue
  co=$(head -n 1 "$cf" 2>/dev/null); co=${co%$'\r'}
  [ -d "$co" ] && [ ! "$co" -ef "$HIVE_DIR" ] || continue
  diff=""
  for f in hive-voice.mjs windows/hive-supervise.sh; do same_file "$HIVE_DIR/$f" "$co/$f" || diff="$diff $f"; done
  [ -f "$HIVE_DIR/MANIFEST" ] && [ -f "$co/MANIFEST" ] && ! same_text "$(grep -v '^#' "$HIVE_DIR/MANIFEST")" "$(grep -v '^#' "$co/MANIFEST")" && diff="$diff MANIFEST"
  [ -n "$diff" ] || continue
  v=$(mf_ver "$co"); vh=$(mf_ver "$HIVE_DIR")
  say WARN "sibling checkout ${co%/tools/agents} runs different hive tooling than this one (differs: ${diff# }${v:+; there claude-hive $v}${vh:+, here $vh}): update it (git -C ${co%/tools/agents} pull, or re-install the hive) and restart its supervisors, or its stale hub runner can hold this account's hub slot and drop the TM tick"
done

# 2. AT mode (rule 1), ticket-maker mode (rule 11), worker target (rule 2).
mode=$(bash "$HIVE_DIR/hive-at-mode.sh" 2>/dev/null)
case $mode in AT*) say PASS "mode $mode";;
  *) if hive_studio_on; then say WARN "mode is ${mode:-unknown}: this account is switched out in the hub, so it does no autonomous work and cannot hold the role (switch it back in on the hub's members tab)"
     else say WARN "mode is ${mode:-unknown}: in MT the triagemaster does nothing on its own (owner turns AT back on)"; fi;;
esac
hive_tm_mode
say INFO "ticket-maker $tm_mode, worker target $(hive_worker_target 2>/dev/null), live agents $(hive_live_agents 2>/dev/null | grep -c .)"

# 3. GitHub access (filing, labels, merges).
if login=$(gh api user -q .login 2>/dev/null) && [ -n "$login" ]; then say PASS "gh signed in as $login"
else say FAIL "gh is not signed in: run gh auth login"; fi

# 4. Watchers alive. The triage watcher is the only thing that wakes the session for untriaged tickets, peer
#    messages and Discord reports; after handling a wake line it must be restarted at once.
if [ "${HIVE_TM_CHECK_SKIP_PROCS:-0}" != 1 ]; then
  a=$(age "$HIVE_STATE/.triage-watch-alive")
  if [ "$a" -lt 900 ]; then say PASS "triage watcher alive (heartbeat ${a}s ago)"
  else say FAIL "triage watcher not running (no heartbeat for 15 min+): restart it, bash tools/agents/hive-triage-watch.sh in the background, or $(start_cmd triage)"; fi
  a=$(age "$HIVE_STATE/msg-status.json")
  if [ "$SINGLE_ACCOUNT" = 1 ]; then :
  elif [ "$a" -lt 300 ]; then say PASS "private channel listener alive (supervisor ${a}s ago)"
  else say FAIL "private channel listener not supervised (msg-status.json stale): $(start_cmd msg) (rule 17: never stays down)"; fi
  if hive_automerger_up "$REPO" || LC_ALL=C pgrep -f "HIVE_ACCOUNT=$HIVE_ACCOUNT.*hive-automerge" >/dev/null 2>&1 || [ "$(age "$HIVE_STATE/automerge-status.json")" -lt 86400 ]; then say PASS "automerge supervised"
  else say WARN "automerge not seen: green review-passed PRs wait ($(start_cmd automerge))"; fi
fi
if [ "$SINGLE_ACCOUNT" = 1 ]; then say INFO "single-account mode: no private channel or peers"
elif hive_channel_fresh 2>/dev/null; then say PASS "peer beacons fresh on the private channel"
else
  nu=$(hive_newest_usage)
  if [ -n "$nu" ]; then say WARN "no peer USAGE beacon under ${BEACON_FRESH_HOURS}h old (newest: ${nu#* }, $(( ($(date +%s) - ${nu%% *}) / 60 )) min ago): peers may be offline, or this listener is deaf (check msg.conf)"
  else say WARN "no peer USAGE beacon in the inbox at all: peers may be offline, or this listener is deaf (check msg.conf)"; fi
fi

# 4b. Peers (rule 27, issue #34): a peer with agents 0 or a stale beacon is ASKed only when nothing explains it. Its reason
#     (hive.sh status prints the same words: held: AHEAD / weekly floor / 5h stop / weekly guard, beacon held: send cap,
#     session down?, no ready tickets) makes it an INFO line, not a WARN; reserve accounts sit idle by design.
if [ "$SINGLE_ACCOUNT" != 1 ]; then
  for p in $(hive_peers); do
    hive_is_reserve "$p" && continue
    hive_peer_beacon_state "$p"; ag=$pb_ag; rsn=$pb_reason
    if [ -n "$rsn" ]; then say INFO "peer $p: $rsn"
    elif [ "$ag" = 0 ] || [ "$b_age" -ge "$BEACON_STALE_SECS" ]; then
      say WARN "peer $p: agents $ag, beacon $(( b_age / 60 )) min old, and no reason on its line: hive-ask.sh $p \"why?\" (rule 27)"
    fi
  done
fi

# 5. Discord bug channel (rule 18): token, channel, history, message text, permissions. Only with DISCORD=1.
if [ "$DISCORD" != 1 ]; then say INFO "Discord off (DISCORD=0): reports come from GitHub only"
elif [ ! -f "$HIVE_STATE/discord.conf" ]; then
  say FAIL "no $HIVE_STATE/discord.conf: Discord #$DISCORD_BUGS_NAME is NOT being watched. Write HIVE_DISCORD_TOKEN=<bot token> there (ask the owner out of band; never commit it)"
else
  out=$(bash "$HIVE_DIR/hive-discord-bugs.sh" status 2>&1); rc=$?
  while read -r lvl rest; do [ -n "$lvl" ] && say "$lvl" "$rest"; done <<EOT
$out
EOT
  [ "$rc" = 0 ] || say FAIL "Discord #$DISCORD_BUGS_NAME is NOT being watched: fix the line above (bot removed: the owner adds it to the server again)"
  case $out in *"unread reports: "[1-9]*) say WARN "Discord reports waiting: run hive-discord-bugs.sh read and triage them now";; esac
fi

# 6-8 read GitHub; a local tracker or private install has none of these duties.
if [ "$TRACKER" != github ] || [ "$PRIVATE" = 1 ]; then
  [ "$fails" = 0 ] && { say INFO "tm-check: all duties covered"; exit 0; }; say INFO "tm-check: $fails FAIL(s)"; exit 1
fi
# 5b. Repo access (issue #238): the holder triages, reviews and merges for the studio repo and every stacked repo, so it must read
#     STUDIO_REPO and push to each stacked repo. A role that passes to an account without that access fails silently (the studio
#     sync cannot run, hive-stack.sh list shows only this game). A 404/403 is a missing grant; any other gh error (a network blip)
#     is not judged, so the check stays quiet rather than stripping the role. Skipped when gh is not signed in (check 3 already
#     FAILed), so a hanging gh costs no extra timeout per repo.
if [ -n "$STUDIO_REPO" ] && [ -n "$login" ]; then
  noaccess=""; nopush=""
  while read -r r; do
    [ -z "$r" ] && continue
    out=$(gh api "repos/$r" -q .permissions.push 2>&1); rc=$?
    if [ "$rc" != 0 ]; then case $out in *"Not Found"*|*"HTTP 404"*|*"HTTP 403"*) noaccess="$noaccess $r";; esac
    elif [ "$r" != "$STUDIO_REPO" ] && [ "$out" = false ]; then nopush="$nopush $r"; fi
  done <<EOT
$STUDIO_REPO
$(hive_stack_repos)
EOT
  if [ -n "$noaccess$nopush" ]; then
    if hive_is_triagemaster; then lvl=FAIL; else lvl=WARN; fi
    [ -n "$noaccess" ] && say $lvl "$HIVE_ACCOUNT cannot read:$noaccess: it cannot triage, review or merge there, so the studio sync and hive-stack.sh list come up short. Ask the owner to add it as a collaborator (or hand the role on)"
    [ -n "$nopush" ] && say $lvl "$HIVE_ACCOUNT has no push access to:$nopush: it cannot merge or label there. Ask the owner for write access"
  else say PASS "$HIVE_ACCOUNT can read the studio repo and reach every stacked repo"; fi
fi

# 6. Untriaged backlog (the UNTRIAGED wake should keep this at zero). The beacon, decisions and meta issues are never untriaged work
# (the same skip list as hive-triage-watch.sh), so they never count here.
skip=" ${BEACON_ISSUE:-} ${DECISIONS_ISSUE:-} ${META_TICKETS:-} "
iss=$(gh api --paginate "repos/$REPO/issues?state=open&per_page=100" 2>/dev/null | jq -s 'add // []' 2>/dev/null)
if [ -z "$iss" ]; then u=""; else u=$(hive_untriaged "$iss" "$skip" | grep -c .); fi
if [ -z "$u" ]; then say WARN "could not count untriaged issues"
elif [ "$u" = 0 ]; then say PASS "no untriaged issues"
else say WARN "$u open issue(s) missing a priority label (critical/high/medium/low) or an assignee: triage them"; fi

# 7. Review gate (rule 12): open PRs 2h+ old with no review label; review-blocked PRs idle 2h+ (stale re-check).
if prs=$(gh pr list --repo "$REPO" --state open -L 200 --json number,updatedAt,createdAt,isDraft,labels 2>/dev/null) && [ -n "$prs" ]; then
  now=$(date +%s); unrev=""; stale=""
  while IFS='|' read -r n created updated labels draft; do
    [ -z "$n" ] && continue; c=$(hive_iso_to_epoch "$created"); up=$(hive_iso_to_epoch "$updated")
    case ",$labels," in
      *,review-blocked,*) [ -n "$up" ] && [ $((now - up)) -ge $HIVE_REVIEW_LIMIT_SECS ] && stale="$stale #$n";;
      *,review-passed,*) ;;
      *) [ "$draft" = false ] && [ -n "$c" ] && [ $((now - c)) -ge $HIVE_REVIEW_LIMIT_SECS ] && unrev="$unrev #$n";;
    esac
  done <<EOT
$(echo "$prs" | jq -r '.[] | "\(.number)|\(.createdAt)|\(.updatedAt)|\([.labels[].name] | join(","))|\(.isDraft)"')
EOT
  if [ "$REQUIRE_REVIEW_PASS" != 1 ]; then :
  elif [ -n "$unrev" ]; then say WARN "PR(s) open 2h+ with no reviewer pass:$unrev (rule 12)"; else say PASS "every PR 2h+ old has a review label"; fi
  [ -n "$stale" ] && say WARN "review-blocked PR(s) idle 2h+:$stale (rule 12 stale re-check)" || say PASS "no stale review-blocked PRs"
else say WARN "could not list open PRs"; fi

# 7b. Studio-wide review gate (rules 7, 12, 28): one triagemaster for every stacked repo, so an open non-draft PR in another
#     stacked repo with no review label 2h+ after it opened is a stall (its own PRs included: it never waits on itself).
if hive_is_triagemaster && [ -n "$STUDIO_REPO" ]; then
  late=""
  while read -r r; do
    [ -z "$r" ] && continue
    [ "$(printf '%s' "$r" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "${REPO:-}" | tr '[:upper:]' '[:lower:]')" ] && continue
    for n in $(hive_late_prs "$r"); do late="$late $r#$n"; done
  done <<EOT
$(hive_stack_repos)
EOT
  if [ -n "$late" ]; then say WARN "stacked-repo PR(s) open 2h+ with no review label:$late: review them now with your reviewer subagent (hive-stack.sh review; rules 12, 28)"
  else say PASS "no stacked-repo PR waits 2h+ for review"; fi
fi

# 8. Main green (rule 9: main red 30 min+ is a fire): the latest finished run of each workflow on MAIN_BRANCH.
red=$(gh run list --repo "$REPO" --branch "$MAIN_BRANCH" -L 30 --json conclusion,status,createdAt,workflowName,databaseId 2>/dev/null |
  jq -r '[.[] | select(.status == "completed")] | group_by(.workflowName) | map(max_by(.createdAt)) |
    .[] | select(.conclusion == "failure" or .conclusion == "timed_out") | "\(.createdAt)|\(.workflowName)|\(.databaseId)"' 2>/dev/null)
# A run that failed only because GitHub refused to start the job (billing / spending limit, #244): the job has no steps and
# its annotation names the payment problem. Agents cannot fix or revert that: an owner action, never a "fire".
run_billing_blocked() {
  local jobs j
  jobs=$(gh run view "$1" --repo "$REPO" --json jobs 2>/dev/null | jq -r '.jobs[]? | select((.steps | length) == 0) | .databaseId' 2>/dev/null)
  for j in $jobs; do
    gh api "repos/$REPO/check-runs/$j/annotations" 2>/dev/null | grep -qi 'payments have failed\|spending limit' && return 0
  done
  return 1
}
if [ -z "$red" ]; then say PASS "$MAIN_BRANCH green (latest run of every workflow)"
else
  while IFS='|' read -r rt rw rid; do
    t=$(hive_iso_to_epoch "$rt")
    if [ -n "$rid" ] && run_billing_blocked "$rid"; then say WARN "BILLING $MAIN_BRANCH CI blocked by GitHub billing ($rw): owner must fix Billing & plans (not a code fire, nothing to roll back)"
    elif [ -n "$t" ] && [ $(( $(date +%s) - t )) -ge 1800 ]; then say FAIL "$MAIN_BRANCH is red for 30 min+ ($rw): fire (rule 9), fix or revert"
    else say WARN "$MAIN_BRANCH just went red ($rw): watch it"; fi
  done <<EOT
$red
EOT
fi

[ "$fails" = 0 ] && { say INFO "tm-check: all duties covered"; exit 0; }
say INFO "tm-check: $fails FAIL(s)"; exit 1
