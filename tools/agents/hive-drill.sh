#!/bin/bash
# Weekly recovery drill (issue #181, grill round 7 item 3), zero tokens. Once a week, at a quiet time, on ONE machine chosen in rotation,
# the hive breaks one small thing on purpose and checks that it heals on its own before a deadline. A failed drill files one ticket.
#   hive-drill.sh list                    the drill set, one line each: name, deadline, what it breaks
#   hive-drill.sh due [drill]             "due <drill>" (exit 0) when the schedule says run now, else "not due: <why>" (exit 1). Read-only.
#   hive-drill.sh run [--dry-run] [drill] run one drill, or every drill with none named. --dry-run prints each drill's skip check and its
#                                         inject / check / cleanup plan and touches nothing (no inject, no log, no ticket).
#   hive-drill.sh tick                    (first: a failed drill whose ticket is now closed re-runs at the next quiet, idle moment: retry_check)
#                                         the beacon's entry (hive-beacon.sh, every tick): when due, claims the week and starts the drill
#                                         DETACHED, so the beacon never waits on it. Cheap gates first; always exits 0.
# Schedule (all must hold; `due` says which one did not):
#   weekly      one run per machine per week; the week is the Monday-based week of the date in HIVE_TZ (ET), the same on every machine
#   my turn     rotation over the studio queue minus reserve accounts (hive_queue): this account runs when week % N == its position.
#               The drill is the (week / N) % <drills>-th of the set, so machines and drills both cycle with no repeats in lockstep.
#   quiet       the owner is outside their active hours: inside DRILL_QUIET_START..DRILL_QUIET_END (hive.conf), else the QUIET_START..
#               QUIET_END of the OWNER account (hive.conf OWNER, else this account), read in that account's TZ (the hive's ET)
#   not busy    no live worker (hive_live_agents: a worktree on an open issue branch written to in the last 30 min) = nobody mid-PR
#   not throttled  $HIVE_ACCT_STATE/throttled absent (hive-throttle.sh, #179)
#   DRILL=0 in hive.conf or the environment turns the whole schedule off (manual `run` still works).
# A drill is three parts, all in THIS FILE (rule 31: a new incident fix adds a drill by adding one block, see "THE DRILL SET"):
#   inject   break the thing                       drill_<name>_inject
#   check    healed? polled every DRILL_POLL_SECS until the drill's deadline   drill_<name>_check
#   cleanup  put it back; ALWAYS runs (EXIT/INT/TERM trap), even after a failed inject, a failed check or a kill   drill_<name>_cleanup
#   plus drill_<name>_skip (set SKIP_WHY when the drill cannot run here: it is then recorded as a skip, never a failure),
#   drill_<name>_deadline (seconds) and drill_<name>_what (one line).
# Results: every result is a line in $HIVE_ACCT_STATE/drill.log; a pass or a fail also goes to the Hive log (hive-msg.sh send INFO, hub chat);
# skips stay local (they would be noise every week on a machine without the target). $HIVE_ACCT_STATE/drill-last is key=value, one per line:
#   drill=<name> result=pass|fail|skip at=<epoch> iso=<ISO UTC> secs=<n> week=<n> account=<handle> detail=<text> ticket=<url|none|...>
# (after a multi-drill run: the first failure, else the last result). The beacon carries drill=fail while it says result=fail, and the
# hub health light's `drills` hook reads the same file. A fail files ONE ticket in TOOL_REPO labelled critical, else high, else p1 (the
# same order as hive-tool-issue.sh; labels that do not exist are never created) unless an open "Hive drill failed: <drill>" ticket exists.
# Injectable (tests): HIVE_NOW, HIVE_DRILL_SCREEN, HIVE_DRILL_PS, HIVE_DRILL_KILL, DRILL_POLL_SECS, DRILL_DEADLINE_<NAME> (seconds),
# HIVE_DRILL_LIB=1 (source the functions only), gh and hive-msg.sh on PATH / in HIVE_DIR.
_s=${BASH_SOURCE[0]:-$0}; case $_s in */*) _s=${_s%/*};; *) _s=.;; esac
. "$_s/hive-env.sh" || exit 1
: "${TOOL_REPO:=tkneeland/claude-hive}" "${DRILL_POLL_SECS:=5}"
NAME=${HIVE_SLUG#*__}
SCREEN=${HIVE_DRILL_SCREEN:-screen}; PSC=${HIVE_DRILL_PS:-ps}; KILL=${HIVE_DRILL_KILL:-kill}
DRILL_LAST=$HIVE_ACCT_STATE/drill-last; DRILL_LOG=$HIVE_ACCT_STATE/drill.log; DRILL_WEEKF=$HIVE_ACCT_STATE/.drill-week
now() { echo "${HIVE_NOW:-$(date +%s)}"; }
isint() { case ${1:-} in ''|*[!0-9]*) return 1;; esac; return 0; }
dlog() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >> "$DRILL_LOG" 2>/dev/null; }
oneline() { printf '%s' "$*" | tr '\r\n' '  ' | tr -s ' '; }

# ---- screen helpers -------------------------------------------------------------------------------------------------------------
# scr_pid <screen name>: prints the pid of that detached screen and returns 0, else returns 1
scr_pid() {
  local l
  while IFS= read -r l; do
    l=${l#"${l%%[![:space:]]*}"}
    case $l in [0-9]*."$1"|[0-9]*."$1"[[:space:]]*) echo "${l%%.*}"; return 0;; esac
  done <<EOT
$($SCREEN -ls 2>/dev/null </dev/null | tr -d '\r')
EOT
  return 1
}
have_screen() { command -v "${SCREEN%% *}" >/dev/null 2>&1 && case ${HIVE_OS:-$(uname -s)} in MINGW*|MSYS*|CYGWIN*) return 1;; esac; }
# first_up <names...>: sets UP_NAME and UP_PID of the first listed screen
first_up() { local n p; for n in "$@"; do p=$(scr_pid "$n") && { UP_NAME=$n; UP_PID=$p; return 0; }; done; return 1; }
# screen_inject: quit the screen named by T_NAMES' first live one and remember it in OLDSIG (name:pid). A screen that will not quit is killed.
screen_inject() {
  local i
  first_up $T_NAMES || { echo "no screen of $T_NAMES to break"; return 1; }
  OLDSIG=$UP_NAME:$UP_PID
  # the window's command too: on macOS a quit screen leaves it running under `login` (hive_screen_stop in hive-env.sh)
  hive_tree_pids "$UP_PID"; local _kl=""; for i in $_kt_list; do [ "$i" = "$UP_PID" ] || _kl="$_kl $i"; done
  [ -n "$_kl" ] && $KILL -TERM $_kl >/dev/null 2>&1
  $SCREEN -S "$UP_NAME" -X quit >/dev/null 2>&1
  for i in 1 2 3 4 5; do [ "$(scr_pid "$UP_NAME")" = "$UP_PID" ] || return 0; sleep 0.2; done
  $KILL -TERM "$UP_PID" >/dev/null 2>&1; return 0
}
# screen_healed: some screen of T_NAMES is up, is not the one broken, and its process is alive (ps)
screen_healed() {
  local n p
  for n in $T_NAMES; do
    p=$(scr_pid "$n") || continue
    [ "$n:$p" = "${OLDSIG:-}" ] && continue
    $PSC -p "$p" >/dev/null 2>&1 && return 0
  done
  return 1
}
# watchdog_once: start whatever is missing (the watchdog's own idempotent tick); stubbable by replacing hive-watchdog.sh
watchdog_once() { bash "$HIVE_DIR/hive-watchdog.sh" --once >/dev/null 2>&1 || true; }

# ====================================== THE DRILL SET ==========================================================================
# To add a drill (rule 31): append its name to DRILLS and add drill_<name>_what / _deadline / _skip / _inject / _check / _cleanup here.
# Nothing else changes: list, due, run, the schedule, logging, drill-last, the beacon and the auto-filed ticket all read this set.
# _skip sets SKIP_WHY to "skipped: <reason>" (and may set T_NAMES for the other parts), or leaves it empty when the drill can run. _inject returns non-zero
# (printing why) when it could not break the thing. _check returns 0 when healed. _cleanup must be safe to run any number of times.
DRILLS="watchdog worker automerge hubblock lock"

# --- watchdog: quit the per-machine watchdog screen; the boot supervisor (#196, every 300 s) starts it again
drill_watchdog_what() { echo "quit the watchdog screen (hive-watchdog-$NAME-$HIVE_ACCOUNT); the boot supervisor must restart it"; }
drill_watchdog_deadline() { echo 420; }
drill_watchdog_skip() {
  have_screen || { SKIP_WHY="skipped: no screen here"; return; }
  T_NAMES=hive-watchdog-$NAME-$HIVE_ACCOUNT
  scr_pid "$T_NAMES" >/dev/null || { SKIP_WHY="skipped: no watchdog screen on this machine"; return; }
  scr_pid "hive-boot-$NAME-$HIVE_ACCOUNT" >/dev/null || SKIP_WHY="skipped: no boot supervisor (hive-install-macos.sh, #196) to restart the watchdog"
}
drill_watchdog_inject() { screen_inject; }
drill_watchdog_check() { screen_healed; }
drill_watchdog_cleanup() {   # a watchdog that did not come back is started by hand, never left dead
  [ -n "${OLDSIG:-}" ] || return 0
  screen_healed && return 0
  local w=$HOME/.claude/hive/hive-watchdog-$NAME-$HIVE_ACCOUNT.sh
  if [ -f "$w" ]; then $SCREEN -dmS "$T_NAMES" bash "$w"; else $SCREEN -dmS "$T_NAMES" bash "$HIVE_DIR/hive-watchdog.sh"; fi
}

# --- worker: quit the always-on headless session (the machine's worker); the watchdog must start it again within its minute
drill_worker_what() { echo "quit the always-on headless session (hive-at-$NAME-$HIVE_ACCOUNT); the watchdog must start it again"; }
drill_worker_deadline() { echo 240; }
drill_worker_skip() {
  have_screen || { SKIP_WHY="skipped: no screen here"; return; }
  hive_tm_paused && { SKIP_WHY="skipped: the session is paused on purpose (at-headless.pause)"; return; }
  T_NAMES="hive-at-$NAME-$HIVE_ACCOUNT hive-at-$HIVE_ACCOUNT hive-$NAME-$HIVE_ACCOUNT"
  first_up $T_NAMES || SKIP_WHY="skipped: no always-on session on this machine"
}
drill_worker_inject() { screen_inject; }
drill_worker_check() { screen_healed; }
drill_worker_cleanup() { [ -n "${OLDSIG:-}" ] || return 0; screen_healed || watchdog_once; }

# --- automerge: quit this repo's automerger screen (the triagemaster's machine only); the watchdog must start it again
drill_automerge_what() { echo "quit the automerger screen of $REPO; the watchdog must start it again"; }
drill_automerge_deadline() { echo 240; }
drill_automerge_skip() {
  have_screen || { SKIP_WHY="skipped: no screen here"; return; }
  hive_is_triagemaster || { SKIP_WHY="skipped: only the triagemaster runs the automerger"; return; }
  T_NAMES=$(hive_automerger_screen "$REPO")
  scr_pid "$T_NAMES" >/dev/null || SKIP_WHY="skipped: no automerger screen on this machine"
}
drill_automerge_inject() { screen_inject; }
drill_automerge_check() { screen_healed; }
drill_automerge_cleanup() { [ -n "${OLDSIG:-}" ] || return 0; screen_healed || watchdog_once; }

# --- hubblock: block the hub link for up to 5 minutes (the marker $HIVE_STATE/hub-blocked, honoured by hub_send in hive-msg.sh, #135); a send
# must still get through on the ntfy fallback, and once the marker is gone the next send must go through the hub again. Proof comes from
# two files hive-msg.sh writes: .msg-hub-blocked-hits (a send skipped the hub because of the marker) and .msg-hub-ok (the id of the last
# message the hub took). Skips when the hub link is already down (nothing to prove). ntfy 429 backoff or a spent budget (send exit 3, 4)
# is not a failure: the hub was skipped and the message is held back by the quota, not lost. Any other send failure is: it was lost.
hubblock_sweep() {   # a marker older than 10 min is a crashed drill's: remove it (hive-msg.sh does the same on every send)
  [ -f "$HIVE_STATE/hub-blocked" ] || return 0
  [ -z "$(find "$HIVE_STATE/hub-blocked" -mmin +10 2>/dev/null)" ] || rm -f "$HIVE_STATE/hub-blocked"
}
hubblock_link_up() {   # the runner's own words, in real time: "up <epoch>" written within 30 s (the same rule as hive-msg.sh)
  local st="" at=""; { read -r st at; } 2>/dev/null < "$HIVE_STATE/hub-link"; at=${at//$'\r'/}
  [ "$st" = up ] && isint "$at" && [ $(( $(date -u +%s) - at )) -le 30 ]
}
hubblock_hits() { local n=0; [ -f "$HIVE_STATE/.msg-hub-blocked-hits" ] && n=$(wc -l < "$HIVE_STATE/.msg-hub-blocked-hits" | tr -d ' \r'); echo "${n:-0}"; }
hubblock_ok() { local i=""; { read -r i; } 2>/dev/null < "$HIVE_STATE/.msg-hub-ok"; echo "${i//$'\r'/}"; }
drill_hubblock_what() { echo "block the hub link for 5 min (\$HIVE_STATE/hub-blocked); a message must go out over ntfy, and over the hub again once it is lifted"; }
drill_hubblock_deadline() { echo 300; }
drill_hubblock_skip() {
  hubblock_sweep
  grep -q hub-blocked "$HIVE_DIR/hive-msg.sh" 2>/dev/null || { SKIP_WHY="skipped: needs #135 (hive-msg.sh has no hub-blocked switch)"; return; }
  [ -f "$HIVE_STATE/msg.conf" ] || { SKIP_WHY="skipped: no channel configured (hive-msg.sh init)"; return; }
  [ -f "$HIVE_STATE/hub-link" ] || { SKIP_WHY="skipped: no hub runner on this machine"; return; }
  case ${HIVE_MSG_TRANSPORT:-$(sed -n 's/^HIVE_MSG_TRANSPORT=//p' "$HIVE_STATE/msg.conf" 2>/dev/null | tail -n 1 | tr -d '\r')} in ntfy) SKIP_WHY="skipped: the hub is not used (HIVE_MSG_TRANSPORT=ntfy)"; return;; esac
  hubblock_link_up || SKIP_WHY="skipped: the hub link is already down"
}
drill_hubblock_inject() {
  HB_PHASE=1; HB_OK0=$(hubblock_ok)
  : > "$HIVE_STATE/.msg-hub-blocked-hits"
  date -u +%s > "$HIVE_STATE/hub-blocked"
}
drill_hubblock_check() {   # called once, then final: a definitive answer sets CHECK_FATAL so the run stops polling (no ntfy spam)
  local rc
  if [ "${HB_PHASE:-1}" = 1 ]; then
    bash "$HIVE_DIR/hive-msg.sh" send INFO "drill: hub link blocked, probing the ntfy fallback" >/dev/null 2>&1; rc=$?
    CHECK_FATAL=1
    [ "$(hubblock_hits)" -ge 1 ] || { CHECK_WHY="the send ignored the hub-blocked marker"; return 1; }
    case $rc in 0|3|4) ;; *) CHECK_WHY="blocked hub, and ntfy did not carry the message (send exit $rc)"; return 1;; esac
    rm -f "$HIVE_STATE/hub-blocked"; HB_PHASE=2
  fi
  if hubblock_link_up; then
    bash "$HIVE_DIR/hive-msg.sh" send INFO "drill: hub link restored, probing the hub path" >/dev/null 2>&1
    [ "$(hubblock_ok)" != "$HB_OK0" ] || { CHECK_WHY="the marker is gone and the hub link is up, but the next send did not go through the hub"; return 1; }
  fi
  CHECK_FATAL=""; return 0
}
drill_hubblock_cleanup() { rm -f "$HIVE_STATE/hub-blocked"; }

# --- lock: a pidfile naming a dead process must be taken over by hive_pidlock (the supervisors' lock), never block a start forever
drill_lock_what() { echo "plant a pidfile naming a dead process; hive_pidlock must take it over"; }
drill_lock_deadline() { echo 10; }
drill_lock_skip() { :; }
drill_lock_inject() {
  local p=999000 i=0
  while $KILL -0 "$p" >/dev/null 2>&1; do p=$((p + 1)); i=$((i + 1)); [ $i -lt 200 ] || { echo "no dead pid found"; return 1; }; done
  echo "$p" > "$HIVE_STATE/drill-fake.pid"
}
drill_lock_check() { ( hive_pidlock "$HIVE_STATE/drill-fake.pid" && hive_pidunlock "$HIVE_STATE/drill-fake.pid" ) >/dev/null 2>&1; }
drill_lock_cleanup() { rm -f "$HIVE_STATE/drill-fake.pid"; }
# ================================================================================================================================

known() { case " $DRILLS " in *" $1 "*) return 0;; esac; return 1; }
ndrills() { set -- $DRILLS; echo $#; }
nth_drill() { local i=0 d; for d in $DRILLS; do [ "$i" = "$1" ] && { echo "$d"; return; }; i=$((i + 1)); done; }
deadline_of() { local v u; u=$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]'); eval "v=\${DRILL_DEADLINE_$u:-}"; isint "$v" && { echo "$v"; return; }; drill_"$1"_deadline; }

# ---- schedule -------------------------------------------------------------------------------------------------------------------
# week_of <epoch>: Monday-based week number of the date in HIVE_TZ (days since the epoch, 1970-01-01 was a Thursday)
week_of() {
  local d e; d=$(TZ=${HIVE_TZ:-${TZ:-}} hive_fmt "$1" +%Y-%m-%d); e=$(hive_iso_to_epoch "${d}T00:00:00Z") || return 1
  echo $(( (e / 86400 + 3) / 7 ))
}
# rotation_pos: sets R_N (accounts in the rotation) and R_POS (this account's 0-based place, empty when not in it)
rotation_pos() {
  local h i=0; R_N=0; R_POS=""
  for h in $(hive_queue); do
    hive_is_reserve "$h" && continue
    [ "$h" = "$HIVE_ACCOUNT" ] && R_POS=$i
    i=$((i + 1))
  done
  R_N=$i
}
# quiet_now <epoch>: 0 when the owner is outside their active hours
quiet_now() {
  local o=${OWNER:-$HIVE_ACCOUNT} tz qs qe h
  tz=${HIVE_TZ:-${TZ:-}}
  qs=${DRILL_QUIET_START:-}; qe=${DRILL_QUIET_END:-}
  if [ -z "$qs" ] || [ -z "$qe" ]; then
    [ -n "$(hive_conf_of "$o" TZ)" ] && tz=$(hive_conf_of "$o" TZ)
    qs=$(hive_conf_of "$o" QUIET_START); qs=${qs:-$(hive_conf_of "$o" NIGHT_START)}; qs=${qs:-$QUIET_START}
    qe=$(hive_conf_of "$o" QUIET_END); qe=${qe:-$(hive_conf_of "$o" NIGHT_END)}; qe=${qe:-$QUIET_END}
  fi
  isint "$qs" && isint "$qe" || { qs=20; qe=9; }
  h=$(TZ=$tz hive_fmt "$1" +%H); h=$((10#$h))
  if [ "$qs" -gt "$qe" ]; then [ "$h" -ge "$qs" ] || [ "$h" -lt "$qe" ]; else [ "$h" -ge "$qs" ] && [ "$h" -lt "$qe" ]; fi
}
# schedule_check: prints "due <drill>" and returns 0, or "not due: <why>" and returns 1. Cheapest gates first (no network until the last).
schedule_check() {
  local t wk done_wk=0 idx n
  [ "${DRILL:-1}" = 0 ] && { echo "not due: DRILL=0 (the schedule is switched off)"; return 1; }
  t=$(now); wk=$(week_of "$t") || { echo "not due: cannot read the date"; return 1; }
  [ -r "$DRILL_WEEKF" ] && read -r done_wk < "$DRILL_WEEKF"
  [ "$done_wk" = "$wk" ] && { echo "not due: already ran this week (week $wk)"; return 1; }
  [ -f "$HIVE_ACCT_STATE/throttled" ] && { echo "not due: this machine is throttled"; return 1; }
  rotation_pos
  [ -n "$R_POS" ] && [ "$R_N" -gt 0 ] && [ $(( wk % R_N )) = "$R_POS" ] || { echo "not due: not this machine's turn (week $wk, turn of position $(( wk % ${R_N:-1} )) of ${R_N:-0})"; return 1; }
  quiet_now "$t" || { echo "not due: inside the owner's active hours"; return 1; }
  [ -n "$(hive_live_agents)" ] && { echo "not due: a worker is busy (mid-ticket)"; return 1; }
  n=$(ndrills); idx=$(( (wk / R_N) % n ))
  echo "due $(nth_drill "$idx")"
}

# ---- running --------------------------------------------------------------------------------------------------------------------
CUR=""
cleanup_cur() {   # the EXIT/INT/TERM trap: the running drill's cleanup, once
  local c=$CUR; CUR=""
  [ -n "$c" ] || return 0
  drill_"$c"_cleanup >/dev/null 2>&1
  dlog "cleanup $c done"
  return 0
}
# one_drill <name>: sets D_RESULT (pass|fail|skip), D_DETAIL, D_SECS
one_drill() {
  local d=$1 dl start deadline_at healed=0 out
  D_RESULT=fail; D_DETAIL=""; D_SECS=0; T_NAMES=""; OLDSIG=""; CHECK_WHY=""; CHECK_FATAL=""
  SKIP_WHY=""; drill_"$d"_skip
  if [ -n "$SKIP_WHY" ]; then D_RESULT=skip; D_DETAIL=$SKIP_WHY; return 0; fi
  dl=$(deadline_of "$d"); start=$SECONDS
  CUR=$d   # armed before inject: a half-done inject is cleaned up too
  out=$HIVE_STATE/.drill-inject-out   # a file, not $(...): inject sets variables (OLDSIG) that the check and cleanup need
  if ! drill_"$d"_inject > "$out" 2>&1; then
    D_DETAIL="inject failed: $(oneline "$(cat "$out" 2>/dev/null)")"
  else
    deadline_at=$(( SECONDS + dl ))
    while :; do
      if drill_"$d"_check >/dev/null 2>&1; then healed=1; break; fi
      [ "$SECONDS" -ge "$deadline_at" ] && break
      [ -n "$CHECK_FATAL" ] && break   # a check that has its final answer (and must not be repeated) says so
      sleep "$DRILL_POLL_SECS"
    done
    if [ $healed = 1 ]; then D_RESULT=pass; D_DETAIL="healed in $(( SECONDS - start ))s (deadline ${dl}s)"
    else D_DETAIL="not healed within ${dl}s${CHECK_WHY:+: $CHECK_WHY}"; fi
  fi
  cleanup_cur
  D_SECS=$(( SECONDS - start ))
}
# file_ticket <drill> <detail>: prints the ticket url, or "none (...)" saying why not; never fails
file_ticket() {
  local d=$1 title labels l lab=() open body url
  title="Hive drill failed: $d"
  [ "$PRIVATE" = 1 ] && { echo "none (private mode)"; return 0; }
  command -v gh >/dev/null 2>&1 || { echo "none (no gh)"; return 0; }
  # dedupe: an OPEN ticket for this drill (closed ones do not count: a recurrence after a fix is news)
  open=$(gh issue list -R "$TOOL_REPO" --state open --search "\"$title\" in:title" -L 30 --json number,title,url 2>/dev/null) \
    || { echo "none (could not check for an open ticket)"; return 0; }
  open=$(printf '%s' "$open" | jq -r --arg t "$title" '[.[]|select(.title==$t or (.title|startswith($t+" ")))][0].url // empty' 2>/dev/null)
  [ -n "$open" ] && { echo "$open (already open)"; return 0; }
  labels=$(gh label list -R "$TOOL_REPO" -L 200 --json name -q '.[].name' 2>/dev/null)
  for l in critical high p1; do printf '%s\n' "$labels" | grep -qx "$l" && { lab=(--label "$l"); break; }; done
  printf '%s\n' "$labels" | grep -qx drill-failure && lab+=(--label drill-failure)
  body="$HIVE_STATE/.drill-ticket-body"
  {
    printf 'The weekly recovery drill (hive.md rule 32, `hive-drill.sh`) broke one thing on purpose and the hive did not heal it.\n\n'
    printf -- '- Drill: `%s` (%s)\n- Machine: %s (%s)\n- Result: %s\n- When: %s\n\n' "$d" "$(drill_"$d"_what)" "$HIVE_ACCOUNT" "${REPO:-$PROJECT_NAME}" "$2" "$(hive_tzfmt "$(now)" '+%Y-%m-%d %H:%M %Z')"
    printf 'Last log lines (`%s`):\n\n```\n%s\n```\n\n' "$DRILL_LOG" "$(tail -n 8 "$DRILL_LOG" 2>/dev/null)"
    printf 'Find the root cause and fix it; add the regression test or drill in the same PR (rule 31). One open ticket per drill: this one is not refiled while it is open.\n'
  } > "$body"
  url=$(gh issue create -R "$TOOL_REPO" --title "$title" --body-file "$body" "${lab[@]}" 2>/dev/null); rc=$?
  rm -f "$body"
  [ $rc = 0 ] && [ -n "$url" ] && { echo "$url"; return 0; }
  echo "none (gh issue create failed)"
}
# write_last <drill> <result> <secs> <detail> <ticket>
write_last() {
  local t; t=$(now)
  { printf 'drill=%s\nresult=%s\nat=%s\niso=%s\nsecs=%s\nweek=%s\naccount=%s\ndetail=%s\nticket=%s\n' \
      "$1" "$2" "$t" "$(TZ=UTC hive_fmt "$t" +%Y-%m-%dT%H:%M:%SZ)" "$3" "$(week_of "$t")" "$HIVE_ACCOUNT" "$(oneline "$4")" "$5"; } > "$DRILL_LAST.tmp" \
    && mv -f "$DRILL_LAST.tmp" "$DRILL_LAST"
}
# record <drill>: logs, posts, files and remembers one finished drill (D_* set by one_drill); sets REC_TICKET
record() {
  local d=$1 line
  REC_TICKET=none
  line="drill $d: $D_RESULT: $D_DETAIL"
  dlog "$line"
  [ "$D_RESULT" = fail ] && REC_TICKET=$(file_ticket "$d" "$D_DETAIL")
  [ "$D_RESULT" = fail ] && dlog "ticket for $d: $REC_TICKET"
  if [ "$D_RESULT" != skip ] && [ -f "$HIVE_STATE/msg.conf" ] && [ "$SINGLE_ACCOUNT" != 1 ] && [ "$PRIVATE" != 1 ]; then
    bash "$HIVE_DIR/hive-msg.sh" send INFO "$HIVE_ACCOUNT $line (${D_SECS}s)${REC_TICKET:+ ticket: ${REC_TICKET}}" >/dev/null 2>&1 || true
  fi
}
cmd_run() {
  local dry=0 scheduled=0 only="" d set first_fail="" ff_detail="" ff_secs=0 ff_ticket="" rc=0 ld="" lr="" ls=0 lt="" lk=""
  while [ $# -gt 0 ]; do
    case $1 in --dry-run) dry=1;; --scheduled) scheduled=1;; -*) echo "usage: hive-drill.sh run [--dry-run] [drill]" >&2; exit 2;; *) only=$1;; esac
    shift
  done
  if [ -n "$only" ]; then known "$only" || { echo "hive-drill: unknown drill '$only' (hive-drill.sh list)" >&2; exit 2; }; set=$only; else set=$DRILLS; fi
  if [ $dry = 1 ]; then
    for d in $set; do
      T_NAMES=""; OLDSIG=""
      SKIP_WHY=""; drill_"$d"_skip
      echo "drill $d (dry run): $(drill_"$d"_what)"
      if [ -n "$SKIP_WHY" ]; then echo "  $SKIP_WHY"; continue; fi
      echo "  inject:  drill_${d}_inject"
      echo "  check:   drill_${d}_check every ${DRILL_POLL_SECS}s for up to $(deadline_of "$d")s"
      echo "  cleanup: drill_${d}_cleanup (always runs)"
    done
    return 0
  fi
  hive_pidlock "$HIVE_STATE/drill.pid" || { echo "hive-drill: a drill is already running (pid $(cat "$HIVE_STATE/drill.pid" 2>/dev/null))" >&2; exit 1; }
  trap 'cleanup_cur; hive_pidunlock "$HIVE_STATE/drill.pid"' EXIT
  trap 'exit 143' INT TERM HUP
  [ $scheduled = 1 ] && { week_of "$(now)" > "$DRILL_WEEKF.tmp" && mv -f "$DRILL_WEEKF.tmp" "$DRILL_WEEKF"; }
  for d in $set; do
    one_drill "$d"
    record "$d"
    echo "drill $d: $D_RESULT: $D_DETAIL${REC_TICKET:+ (ticket: $REC_TICKET)}"
    if [ "$D_RESULT" = fail ]; then
      [ -n "$first_fail" ] || { first_fail=$d; ff_detail=$D_DETAIL; ff_secs=$D_SECS; ff_ticket=$REC_TICKET; }
      rc=1
    fi
    ld=$d; lr=$D_RESULT; ls=$D_SECS; lt=$D_DETAIL; lk=$REC_TICKET
  done
  if [ -n "$first_fail" ]; then write_last "$first_fail" fail "$ff_secs" "$ff_detail" "$ff_ticket"
  else write_last "$ld" "$lr" "$ls" "$lt" "$lk"; fi
  return $rc
}
# retry_check: prints "retry <drill>" and returns 0 when the last drill FAILED, its auto-filed ticket is now closed (the fix landed) and the
# machine is quiet, idle and not throttled: the same drill re-runs at once, outside the rotation, so a pass clears drill=fail instead of
# leaving the health light red until this machine's next turn. The ticket state is asked of gh at most every DRILL_RECHECK_MINS (30) and
# cached in .drill-ticket-check ("<epoch> <state>"): a closed ticket keeps counting from the cache while the gates wait.
retry_check() {
  local r="" d="" tk="" k t st="" at=0 cf=$HIVE_STATE/.drill-ticket-check
  [ "${DRILL:-1}" = 0 ] && return 1
  [ -r "$DRILL_LAST" ] || return 1
  while IFS='=' read -r k t; do case $k in result) r=$t;; drill) d=$t;; ticket) tk=${t%% *};; esac; done < "$DRILL_LAST"
  [ "$r" = fail ] && known "$d" && case $tk in http*) ;; *) false;; esac || return 1
  t=$(now)
  [ -r "$cf" ] && read -r at st < "$cf"
  isint "$at" || at=0
  if [ $(( t - at )) -ge $(( ${DRILL_RECHECK_MINS:-30} * 60 )) ] || [ "${st%% *}" = "" ]; then
    command -v gh >/dev/null 2>&1 || return 1
    st=$(gh issue view "$tk" --json state -q .state 2>/dev/null) || return 1
    echo "$t $st" > "$cf"
  fi
  [ "$st" = CLOSED ] || return 1
  [ -f "$HIVE_ACCT_STATE/throttled" ] && return 1
  quiet_now "$t" || return 1
  [ -n "$(hive_live_agents)" ] && return 1
  echo "retry $d"
}
cmd_tick() {
  local out d
  hubblock_sweep   # a crashed hubblock drill's marker never outlives 10 min, even on a machine where the drill never runs again
  if out=$(retry_check); then d=${out#retry }; rm -f "$HIVE_STATE/.drill-ticket-check"; dlog "retry $d: its ticket is closed"
    ( exec </dev/null >/dev/null 2>&1; bash "$HIVE_DIR/hive-drill.sh" run "$d" ) &
    disown $! 2>/dev/null; return 0; fi
  out=$(schedule_check) || return 0
  d=${out#due }
  # claim the week before starting (a crash must not retry every 5 minutes); the run itself holds drill.pid
  ( exec </dev/null >/dev/null 2>&1; bash "$HIVE_DIR/hive-drill.sh" run --scheduled "$d" ) &
  disown $! 2>/dev/null
  return 0
}
cmd_list() { local d; for d in $DRILLS; do printf '%-10s %4ss  %s\n' "$d" "$(deadline_of "$d")" "$(drill_"$d"_what)"; done; }
cmd_due() {
  local out rc
  out=$(schedule_check); rc=$?
  if [ -n "${1:-}" ] && [ $rc = 0 ]; then
    known "$1" || { echo "hive-drill: unknown drill '$1'" >&2; exit 2; }
    [ "$out" = "due $1" ] || { echo "not due: this week's drill is ${out#due }, not $1"; exit 1; }
  fi
  echo "$out"; return $rc
}

[ -n "${HIVE_DRILL_LIB:-}" ] && return 0 2>/dev/null
case ${1:-} in
  list) cmd_list;;
  due) shift; cmd_due "$@"; exit $?;;
  run) shift; cmd_run "$@"; exit $?;;
  tick) cmd_tick; exit 0;;
  *) echo "usage: hive-drill.sh list | due [drill] | run [--dry-run] [drill] | tick" >&2; exit 2;;
esac
