#!/bin/bash
# Sends this account's usage beacon, in the foreground, when it is due: a USAGE message on the private channel (hive-msg.sh),
# the only usage beacon (nothing is posted on GitHub). Built from $HIVE_ACCT_STATE/usage-snapshot.json (saved by statusline.sh or
# hive-usage.sh). Format: "<5h>% <7d>% <7d reset ISO> r5=<5h reset ISO> agents=<n> at=<snapshot ISO> [claude_at=<ISO>]".
# pace=<AHEAD|ON_PACE|BEHIND|BURN|UNKNOWN> [why=<missing|unreadable|stale-3h|stale-20m|no-data>, UNKNOWN only] [win5=<last window's final 5h %> idle=<its idle minutes with ready work>] come from hive-pace.sh (issue #274).
# tmaker=full|suggestions|off from hive_tm_mode (the hub shows it). The old mode=AT|MT field is retired (issue #58): whether an
# account works on its own is the studio's in/out switch, which the hub reads itself.
# claude_at = newest Claude transcript write on this account (hive_claude_at), omitted when unknown; the triagemaster wakes
# DEV_IDLE when it is old while work waits.
# Change-only gate (issue #111, the ntfy daily quota): due when the 5h % or the 7d % moved 5 points or more, the 5h reset
# moved (by over 5 min; the status line and the usage endpoint disagree by seconds), or agents= changed since the last USAGE
# sent; else hourly as a keepalive (BEACON_RESEND_SECS; stale past BEACON_STALE_SECS = resend + 15 min); never within 10 min of the last one. The last sent values are in .usage-last-sent
# ("<epoch> <5h> <7d> <5h reset> <agents>"). Not due: exit 0, sends nothing. HIVE_NOW overrides now (tests).
# Errors go to $HIVE_STATE/beacon.log; exit 1 when a due beacon was not sent. A no-op in SINGLE_ACCOUNT (and PRIVATE) mode.
# Run by statusline.sh, hive-usage.sh, and `windows/hive-supervise.sh beacon`, which outlives the status line: all go
# through this gate, so they only refresh the snapshot as often as they like.
# thr=1 thr_why=<reasons, comma-joined> when this machine is self-throttled (issue #179: $HIVE_ACCT_STATE/throttled exists; thr=0 otherwise); a change
# makes a beacon due, and the sixth field of .usage-last-sent holds the last sent thr. Not why=, which the pace state already uses.
# tmcrash=<n> when the always-on headless session is crash-looping: n consecutive passes ended in under 60 s (issue #215); omitted otherwise.
# drill=fail when the last weekly recovery drill failed (issue #181: $HIVE_ACCT_STATE/drill-last says result=fail); omitted otherwise. A change makes a
# beacon due; the last sent value is in .usage-drill-sent.
# bo=<kind>@<since>,... while a daemon's supervisor is crash-loop backing off for more than BACKOFF_SHOW_SECS (default 180; issue #219): the
# kinds and the epoch each backoff began (windows/hive-supervise.sh writes $HIVE_STATE/backoff-<kind> "<since> <until>"); omitted otherwise.
# The hub shows amber, and red once it has lasted 30 min. A change of the kind set makes a beacon due; the last sent value is in .usage-bo-sent.
# hive=<sha>[-modified]: the claude-hive version of this checkout (tools/agents/MANIFEST), -modified when a tracked hive file is
# hand-edited; none without a MANIFEST. checkout=<owner/repo>: the game this checkout is, so the hub compares it with that game's main. The hub turns a machine off its game's main into amber, then red.
# repo_access=1|0 (issue #242): 1 when this account reads STUDIO_REPO and pushes to every stacked repo, 0 when not (cached an hour, same checks as
# hive-tm-check.sh); omitted when unknown or without STUDIO_REPO. A change makes a beacon due; the last sent value is in .usage-access-sent.
# Fork budget (issue #338): a process spawn costs 6-20 s per call on Git Bash, so this script avoids $(...) in the gate, parses
# the snapshot with one jq call, and gets the pace state and last window from one hive-pace.sh process; its output is unchanged.
_s=$0; case $_s in */*) _s=${_s%/*};; *) _s=.;; esac
. "$_s/hive-env.sh" || exit 1
hive_studio_sync   # the hub's studio settings (ticket limits, in/out and the triagemaster queue), at most every 5 min
# Coverage-gap FIRE (issue #122, zero tokens): on the triagemaster, any hive-tm-check FAIL posts a deduped FIRE to hub chat
# and ntfy (hive-tm-fire.sh). Runs every tick, before the send gate and the SINGLE_ACCOUNT exit; never stops the beacon.
hive_timeout "${HIVE_BEACON_JOB_SECS:-300}" bash "$HIVE_DIR/hive-tm-fire.sh" >/dev/null 2>>"$HIVE_STATE/beacon.log" || true
# TM state record (issue #149, zero tokens): the triagemaster assigns ready tickets nobody took after the nudge window and writes
# $HIVE_STATE/tm-state.json, which the voice runner sends to the hub as the chat's context.tm. Never stops the beacon.
hive_timeout "${HIVE_BEACON_JOB_SECS:-300}" bash "$HIVE_DIR/hive-tm-state.sh" tick >/dev/null 2>>"$HIVE_STATE/beacon.log" || true
# Stall pushes (issue #123, zero tokens): unreviewed PRs, unanswered ASKs, an idle TM with work, capped accounts holding work (on the
# triagemaster) and this machine's stuck workers go to the hub chat once each (hive-stalls.sh). Never stops the beacon.
hive_timeout "${HIVE_BEACON_JOB_SECS:-300}" bash "$HIVE_DIR/hive-stalls.sh" >/dev/null 2>>"$HIVE_STATE/beacon.log" || true
# Daily self-test (issue #134): once per ET day at 09:00+, on the triagemaster only: FIRE on any failed check, digest to hub chat.
hive_timeout "${HIVE_BEACON_JOB_SECS:-300}" bash "$HIVE_DIR/hive-selftest.sh" --daily >/dev/null 2>>"$HIVE_STATE/beacon.log" || true
# Self-throttle sample (issue #179, zero tokens): load, heat and memory -> $HIVE_ACCT_STATE/throttled (hive-throttle.sh). Before the
# SINGLE_ACCOUNT exit (a lone machine overheats too) and before the TM tick, which obeys the file. Never stops the beacon.
( HIVE_THROTTLE_LIB=1; . "$HIVE_DIR/hive-throttle.sh" && cmd_tick ) >/dev/null 2>>"$HIVE_STATE/beacon.log" || true
# Weekly recovery drill (issue #181, zero tokens): cheap gates (week, turn, quiet hours, not busy, not throttled); when due it starts the
# drill DETACHED, so this tick never waits on it. Never stops the beacon. Result: $HIVE_ACCT_STATE/drill-last (hive-drill.sh).
bash "$HIVE_DIR/hive-drill.sh" tick >/dev/null 2>>"$HIVE_STATE/beacon.log" || true
# Ready-count refresh (issue #216): the pace governor's floor reads ready-stack.txt, which only an interactive status line used to refresh.
# Detached, and rate-limited by hive-ready-refresh.sh itself (one stack read per 10 min, GitHub only then); never stops the beacon.
( bash "$HIVE_DIR/hive-ready-refresh.sh" >/dev/null 2>>"$HIVE_STATE/beacon.log" </dev/null & ) 2>/dev/null || true
[ "$SINGLE_ACCOUNT" = 1 ] && exit 0
# TM liveness tick (issue #185, zero tokens): every account writes tm-tick while its TM loop is healthy (the voice runner sends it to
# the hub, free), then re-decides the triagemaster (hive-succession.sh --post). Never stops the beacon.
hive_timeout "${HIVE_BEACON_JOB_SECS:-300}" bash "$HIVE_DIR/hive-tm-tick.sh" >/dev/null 2>>"$HIVE_STATE/beacon.log" || true
log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >> "$HIVE_STATE/beacon.log"; }
snap=$HIVE_ACCT_STATE/usage-snapshot.json
[ -s "$snap" ] || { log "no usage snapshot yet (status line not run?)"; exit 1; }
t=${HIVE_NOW:-}; [ -n "$t" ] || t=$(date -u +%s)
# running worker agents = live worktrees on an issue branch (hive_live_agents; the status line counts them the same way)
agents=0; while read -r _a; do [ -n "$_a" ] && agents=$((agents + 1)); done <<EOT
$(hive_live_agents)
EOT
# Pace telemetry (issue #274, zero tokens): one row per tick in pace-log.csv, and a window close + tuning when the 5h window rolled.
# Runs on every tick, before the send gate and even with no channel, so the log is dense; failures never stop the beacon.
( HIVE_PACE_LIB=1; HIVE_NOW=$t; . "$HIVE_DIR/hive-pace.sh" && cmd_log "$agents" ) >/dev/null 2>>"$HIVE_STATE/beacon.log" || true
[ -f "$HIVE_STATE/msg.conf" ] || { log "no channel configured (hive-msg.sh init); USAGE not sent"; exit 1; }
# one jq call: "<5h> <7d> <5h reset>" and, after a tab, the message head ("<5h>% <7d>% <7d reset ISO> r5=<ISO>"); the snapshot age is added below
cur=$(jq -r '"\(.rate_limits.five_hour.used_percentage // 0|floor) \(.rate_limits.seven_day.used_percentage // 0|floor) \(.rate_limits.five_hour.resets_at // 0|floor)\t\(.rate_limits.five_hour.used_percentage // 0|floor)% \(.rate_limits.seven_day.used_percentage // 0|floor)% \(.rate_limits.seven_day.resets_at // 0|floor|todate) r5=\(.rate_limits.five_hour.resets_at // 0|floor|todate)"' "$snap") \
  || { log "bad snapshot"; exit 1; }
mh=${cur#*$'\t'}; cur=${cur%%$'\t'*}
read -r p5 p7 r5 <<EOT
$cur
EOT
last=$HIVE_STATE/.usage-last-sent
lt=0; l5=0; l7=0; lr=0; la=""; lthr=0
[ -r "$last" ] && read -r lt l5 l7 lr la lthr < "$last"
# throttle state (issue #179): builtins only, no process
thr=0; thr_why=""; if [ -f "$HIVE_ACCT_STATE/throttled" ]; then thr=1; read -r thr_why < "$HIVE_ACCT_STATE/throttled"; thr_why=${thr_why// /,}; fi
case $lthr in 1) ;; *) lthr=0;; esac
# drill state (issue #181): drill=fail while the last weekly recovery drill failed; a change makes a beacon due (.usage-drill-sent holds the last sent)
drill=""; ldrill=""
if [ -r "$HIVE_ACCT_STATE/drill-last" ]; then while IFS= read -r _l; do [ "$_l" = result=fail ] && drill=fail; done < "$HIVE_ACCT_STATE/drill-last"; fi
[ -r "$HIVE_STATE/.usage-drill-sent" ] && read -r ldrill < "$HIVE_STATE/.usage-drill-sent"
# tmcrash=<n> while the headless session is crash-looping (issue #215, hive_tm_crashloop); omitted otherwise. A change makes a beacon due.
tmc=""; ltmc=""; hive_tm_crashloop && tmc=$tm_crash_n
[ -r "$HIVE_STATE/.usage-tmcrash-sent" ] && read -r ltmc < "$HIVE_STATE/.usage-tmcrash-sent"
# backoff state (issue #219): daemons whose backoff marker is live (until + 2 min grace not passed) and began more than BACKOFF_SHOW_SECS ago
bo=""; lbo=""
for _f in "$HIVE_STATE"/backoff-*; do
  [ -f "$_f" ] || continue
  read -r _bs _bu < "$_f" || true
  case $_bs$_bu in ''|*[!0-9]*) continue;; esac
  [ $(( t - _bu )) -le 120 ] && [ $(( t - _bs )) -ge "${BACKOFF_SHOW_SECS:-180}" ] || continue
  _bk=${_f##*/backoff-}; bo="${bo:+$bo,}$_bk@$_bs"
done
[ -r "$HIVE_STATE/.usage-bo-sent" ] && read -r lbo < "$HIVE_STATE/.usage-bo-sent"
# repo access (issue #242): repo_access=1|0 = this account reads STUDIO_REPO and pushes to every stacked repo (hive_repo_access: cached
# an hour, so it costs a few gh calls per hour); the one TM rule treats 0 as not eligible. Omitted when unknown. A change makes a beacon due.
ra=""; lra=""; hive_repo_access "$t" 2>>"$HIVE_STATE/beacon.log" || true; ra=$ra_v
[ -r "$HIVE_STATE/.usage-access-sent" ] && read -r lra < "$HIVE_STATE/.usage-access-sent"
# hive=<claude-hive sha>[-modified] (hive_code_version): the hive code this machine runs. The hub flags a machine that is not on its
# game's main, or whose hive files were hand-edited (an edited checkout cannot fast-forward, so it silently stops updating). A change
# makes a beacon due.
hv=""; lhv=""; hive_code_version; hv=$hv_v
[ -r "$HIVE_STATE/.usage-hive-sent" ] && read -r lhv < "$HIVE_STATE/.usage-hive-sent"
# num <var>: a non-number becomes 0 (no subshell)
num() { eval "case \${$1:-} in ''|*[!0-9]*) $1=0;; esac"; }
num lt; num l5; num l7; num lr
# absdiff <a> <b>: sets D (no subshell)
absdiff() { D=$(( $1 - $2 )); [ $D -lt 0 ] && D=$(( -D )); return 0; }
age=$(( t - lt ))
[ "$age" -ge 600 ] || exit 0
due=0
[ "$age" -ge "$BEACON_RESEND_SECS" ] && due=1
[ "$agents" != "$la" ] && due=1
[ "$thr" != "$lthr" ] && due=1
[ "$drill" != "$ldrill" ] && due=1
[ "$tmc" != "$ltmc" ] && due=1
[ "$bo" != "$lbo" ] && due=1
[ "$ra" != "$lra" ] && due=1
[ "$hv" != "$lhv" ] && due=1
if [ $due = 0 ]; then
  absdiff "$p5" "$l5"; [ "$D" -ge 5 ] && due=1
  absdiff "$p7" "$l7"; [ "$D" -ge 5 ] && due=1
  absdiff "$r5" "$lr"; [ "$D" -gt 300 ] && due=1
fi
[ $due = 1 ] || exit 0
# Stamp the beacon with when the snapshot was taken, not now: if the status line stops running, the
# beacon must look stale instead of republishing old numbers as fresh.
sat=$(hive_mtime "$snap"); sat=${sat:-0}
msg="$mh agents=$agents at=$(TZ=UTC hive_fmt "$sat" +%Y-%m-%dT%H:%M:%SZ)"
# pace=<state> and the last closed window's final used5 and idle minutes (win5=, idle=): the triagemaster sees who paces well
pace=$( exec 2>/dev/null; HIVE_PACE_LIB=1; HIVE_NOW=$t; . "$HIVE_DIR/hive-pace.sh" && cmd_statewin ) || pace=UNKNOWN
ps=${pace%%$'\n'*}; lw=""; case $pace in *$'\n'*) lw=${pace#*$'\n'};; esac
pw=""; case $ps in *" "*) pw=${ps#* }; ps=${ps%% *};; esac   # "UNKNOWN <why>": parameter expansion only, no extra process (issue #338)
msg="$msg pace=${ps:-UNKNOWN}"; [ -n "$pw" ] && msg="$msg why=$pw"
[ -n "$lw" ] && msg="$msg win5=${lw% *} idle=${lw#* }"
ca=$(hive_claude_at)
[ -n "$ca" ] && msg="$msg claude_at=$(TZ=UTC hive_fmt "$ca" +%Y-%m-%dT%H:%M:%SZ)"
hive_tm_mode; msg="$msg tmaker=$tm_mode"
[ "$thr" = 1 ] && msg="$msg thr=1 thr_why=${thr_why:-unknown}"
[ -n "$drill" ] && msg="$msg drill=$drill"
[ -n "$tmc" ] && msg="$msg tmcrash=$tmc"
[ -n "$bo" ] && msg="$msg bo=$bo"
[ -n "$ra" ] && msg="$msg repo_access=$ra"
[ -n "$hv" ] && msg="$msg hive=$hv"
case $hv_repo in */*) msg="$msg checkout=$hv_repo";; esac
# hive-msg.sh logs its own failures (budget drop, 429 backoff, HTTP code) to beacon.log
bash "$HIVE_DIR/hive-msg.sh" send USAGE "$msg" >/dev/null 2>>"$HIVE_STATE/beacon.log" || exit 1
echo "$t $p5 $p7 $r5 $agents $thr" > "$last"
echo "$drill" > "$HIVE_STATE/.usage-drill-sent"
echo "$tmc" > "$HIVE_STATE/.usage-tmcrash-sent"
echo "$bo" > "$HIVE_STATE/.usage-bo-sent"
echo "$ra" > "$HIVE_STATE/.usage-access-sent"
echo "$hv" > "$HIVE_STATE/.usage-hive-sent"
