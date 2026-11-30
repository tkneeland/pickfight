#!/bin/bash
# Daily end-to-end self-test of the hive (issue #134). Zero tokens, pure shell. The duty definitions are the ones
# hive-tm-check.sh uses (hive-env.sh: hive_stack_repos, hive_automerger_up, hive_late_prs, hive_peer_beacon_state, hive_file_age);
# this script adds the pass-age, channel and hub checks and the daily post. Seven checks, one PASS / FAIL (or INFO: skipped) line each:
#   automergers  every stacked repo has an automerger screen on this (the triagemaster's) machine
#   tm-pass      the TM pass started under PASS_MAX_SECONDS (+5 min) ago ($HIVE_STATE/.tm-pass-start, written by hive-at-headless.sh);
#                with no stamp (an interactive TM) the triage watcher's heartbeat must be under 2h old; a paused TM is skipped
#   reviews      no open PR in a stacked repo waited 2h+ for a review (drafts, bots and hold labels exempt)
#   channel      the hive channel answers a ping: PASSIVE, hive-msg.sh ping sends nothing and needs a message in the last 12h
#   hub          HUB_URL/healthz returns HTTP 200
#   bash-crashes fewer than 3 macOS bash crash reports (DiagnosticReports/bash-*.ips) in the last 24h (#176: a runaway bash recursion
#                segfaulted 25+ times before the Mac froze); INFO where the directory does not exist (Linux, Windows)
#   beacons      every in-studio, non-reserve account's USAGE beacon is fresh, or its staleness is explained (hive_idle_reason)
# Configuration states are INFO, never FAIL: single-account or private mode, a non-GitHub tracker, no stacked repo, no HUB_URL, no
# `screen` (Windows), a peer never heard from.
#   hive-selftest.sh            run the checks, print the lines and a summary, exit 1 on any FAIL
#   hive-selftest.sh --daily    the beacon tick's entry: triagemaster only, once per America/New_York day, at or after 09:00 ET.
#                               Claims the day with an atomic lock, runs the checks, and saves the result as a pending post in
#                               $HIVE_STATE/.selftest-pending. A failed check is a FIRE (hive-msg.sh send FIRE + outbox FIRE,
#                               rule 9), then the one-line digest goes to hub chat (send INFO + outbox DIGEST). A send that
#                               fails is retried on later ticks without re-running the checks. Done: $HIVE_STATE/.selftest-day.
# Injectable (tests): HIVE_NOW, HIVE_SCREEN_CMD, HIVE_GH, HIVE_SELFTEST_CURL, HIVE_SELFTEST_PING_CMD, HIVE_SELFTEST_PASS_FILE,
# HIVE_SELFTEST_PASS_MAX, HIVE_SELFTEST_CRASH_DIR, HIVE_SELFTEST_CRASH_MAX, HIVE_SELFTEST_HOUR, HIVE_PAUSE_FILE, HUB_URL.
. "$(dirname "$0")/hive-env.sh" || exit 1
NOW=${HIVE_NOW:-$(date +%s)}
CURL=${HIVE_SELFTEST_CURL:-curl}
PING_CMD=${HIVE_SELFTEST_PING_CMD:-bash "$HIVE_DIR/hive-msg.sh" ping}
PASS_FILE=${HIVE_SELFTEST_PASS_FILE:-$HIVE_STATE/.tm-pass-start}
PASS_MAX=${HIVE_SELFTEST_PASS_MAX:-$(( ${PASS_MAX_SECONDS:-7200} + 300 ))}
fails=0; total=0; skipped=0; lines=""; fail_names=""
# record PASS|FAIL|INFO <check> <text...>: INFO is a skipped check and counts as neither
record() { local lvl=$1 name=$2; shift 2
  case $lvl in FAIL) fails=$((fails+1)); total=$((total+1)); fail_names="${fail_names:+$fail_names, }$name";; PASS) total=$((total+1));; *) skipped=$((skipped+1));; esac
  lines="$lines$lvl $name: $*"$'\n'; }
solo() { [ "$SINGLE_ACCOUNT" = 1 ] || [ "$PRIVATE" = 1 ]; }   # no private channel, no peers, no stacked GitHub repos

check_automergers() {
  local repos r cnt=0 missing="" unknown=0
  if solo || [ "$TRACKER" != github ]; then record INFO automergers "skipped: single-account, private or non-GitHub install"; return; fi
  repos=$(hive_stack_repos)
  while read -r r; do
    [ -n "$r" ] || continue; cnt=$((cnt+1))
    hive_automerger_up "$r"; case $? in 0) ;; 2) unknown=1;; *) missing="$missing $r";; esac
  done <<EOT
$repos
EOT
  if [ $cnt = 0 ]; then record INFO automergers "skipped: no stacked repo"
  elif [ -n "$missing" ]; then record FAIL automergers "no automerger screen for:$missing (hive-watchdog.sh starts it)"
  elif [ $unknown = 1 ]; then record INFO automergers "skipped: cannot list screens here (Windows or no screen)"
  else record PASS automergers "$cnt repo(s) each have an automerger"; fi
}

check_tm_pass() {
  local s a
  if hive_tm_paused; then record INFO tm-pass "skipped: the TM session is paused on purpose (at-headless.pause)"; return; fi
  s=$(tr -d '\r \n' < "$PASS_FILE" 2>/dev/null)
  case $s in
    ''|*[!0-9]*)   # no stamp: an interactive TM. hive-tm-check.sh's liveness evidence: the triage watcher's heartbeat
      a=$(hive_file_age "$HIVE_STATE/.triage-watch-alive")
      if [ "$a" -lt "$PASS_MAX" ]; then record PASS tm-pass "no pass stamp (interactive TM); triage watcher heartbeat $(( a / 60 )) min ago"
      else record FAIL tm-pass "no TM pass stamp and no triage watcher heartbeat in $(( PASS_MAX / 60 )) min: the TM session is down"; fi;;
    *) a=$(( NOW - s ))
      if [ "$a" -lt "$PASS_MAX" ]; then record PASS tm-pass "current pass started $(( a / 60 )) min ago"
      else record FAIL tm-pass "TM pass is $(( a / 60 )) min old (cap $(( PASS_MAX / 60 )) min): the always-on session is stuck or down"; fi;;
  esac
}

check_reviews() {
  local repos r n cnt=0 late="" bad=""
  if solo || [ "$TRACKER" != github ]; then record INFO reviews "skipped: single-account, private or non-GitHub install"; return; fi
  repos=$(hive_stack_repos)
  while read -r r; do
    [ -n "$r" ] || continue; cnt=$((cnt+1))
    if out=$(hive_late_prs "$r"); then for n in $out; do late="$late $r#$n"; done; else bad="$bad $r"; fi
  done <<EOT
$repos
EOT
  if [ $cnt = 0 ]; then record INFO reviews "skipped: no stacked repo"
  elif [ -n "$late" ]; then record FAIL reviews "PR(s) unreviewed 2h+:$late"
  elif [ -n "$bad" ]; then record FAIL reviews "could not list PRs of:$bad"
  else record PASS reviews "no PR unreviewed past 2h"; fi
}

check_channel() {
  local out
  if solo; then record INFO channel "skipped: single-account or private install has no channel"; return; fi
  if out=$($PING_CMD 2>&1 </dev/null); then record PASS channel "answered a (passive) ping"
  else record FAIL channel "no answer: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-100)"; fi
}

check_hub() {
  local url=${HUB_URL:-} code
  [ -n "$url" ] || url=$(sed -n 's/^[[:space:]]*\(export[[:space:]]*\)\{0,1\}HUB_URL=//p' "$HIVE_STATE/hub.conf" 2>/dev/null | head -n 1 | tr -d '\r"'"'"' ')
  if [ -z "$url" ]; then record INFO hub "skipped: no HUB_URL (hive.conf or $HIVE_STATE/hub.conf)"; return; fi
  code=$($CURL -s -o /dev/null -m 15 -w '%{http_code}' "${url%/}/healthz" </dev/null 2>/dev/null)
  if [ "$code" = 200 ]; then record PASS hub "/healthz 200"; else record FAIL hub "/healthz returned ${code:-no response}"; fi
}

check_bash_crashes() {
  local d=${HIVE_SELFTEST_CRASH_DIR:-$HOME/Library/Logs/DiagnosticReports} max=${HIVE_SELFTEST_CRASH_MAX:-3} n
  if [ ! -d "$d" ]; then record INFO bash-crashes "skipped: no $d here"; return; fi
  n=$(find "$d" -maxdepth 1 -name 'bash-*.ips' -mtime -1 2>/dev/null | grep -c .)
  if [ "${n:-0}" -ge "$max" ]; then record FAIL bash-crashes "$n bash crash reports in $d in the last 24h (runaway recursion? see #176; macOS keeps only 25, so the real count may be higher)"
  else record PASS bash-crashes "${n:-0} bash crash report(s) in the last 24h"; fi
}

check_beacons() {
  local h cnt=0 stale="" unseen=""
  if solo; then record INFO beacons "skipped: single-account or private install sends no beacons"; return; fi
  for h in $HIVE_ACCOUNT $(hive_peers); do
    hive_is_reserve "$h" && continue                       # reserve accounts idle by design
    if [ "$h" = "$HIVE_ACCOUNT" ]; then
      hive_is_out && continue; hive_tm_paused && continue    # switched out, or the TM session is paused on purpose
      hive_beacon "$h"; pb_reason=""
    else hive_peer_beacon_state "$h"; fi                     # hive_peers already drops accounts that are out
    if [ "$b_age" -ge 999999 ]; then unseen="$unseen $h"; continue; fi
    cnt=$((cnt+1))
    # a held account (send cap, switched out, 5h or weekly stop) explains its quiet beacon; "session down?" is the very thing to catch
    if [ "$b_age" -ge "$BEACON_STALE_SECS" ]; then case $pb_reason in ""|"session down?"*) stale="$stale $h($(( b_age / 60 ))m)";; esac; fi
  done
  if [ -n "$stale" ]; then record FAIL beacons "stale beacon, no reason on its line:$stale"
  elif [ "$cnt" = 0 ]; then record INFO beacons "skipped: no beacon on record yet${unseen:+ ($unseen )}"
  else record PASS beacons "$cnt account(s) fresh or explained${unseen:+; never heard from:$unseen}"; fi
}

run_checks() { check_automergers; check_tm_pass; check_reviews; check_channel; check_hub; check_bash_crashes; check_beacons
  printf '%s' "$lines"
  local sk=""; [ "$skipped" -gt 0 ] && sk=", $skipped skipped"
  echo "selftest: $((total - fails))/$total PASS, $fails FAIL$sk"; }

# ---- --daily ----
# clip <text>: at most 200 chars (an ntfy message is short); the failing check names come first, so a cut never hides the cause
clip() { local t=$1; [ ${#t} -gt 200 ] && t="${t:0:197}..."; printf '%s' "$t"; }
note() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) selftest: $*" >> "$HIVE_STATE/beacon.log"; }

# send_pending: post what .selftest-pending holds (line 1 day, 2 FIRE text or empty, 3 digest). Sends only; never re-runs checks.
send_pending() {
  local pending=$HIVE_STATE/.selftest-pending day fire digest send_rc
  { IFS= read -r day; IFS= read -r fire; IFS= read -r digest; } < "$pending"
  if [ -n "$fire" ]; then
    bash "$HIVE_DIR/hive-msg.sh" send FIRE "$fire" >/dev/null 2>>"$HIVE_STATE/beacon.log"; send_rc=$?
    # 5 = the hub delivered it, only the ntfy phone push failed: sent (a retry would FIRE every peer again)
    if [ "$send_rc" = 0 ] || [ "$send_rc" = 5 ]; then
      [ "$send_rc" = 5 ] && note "FIRE delivered over the hub; phone push (ntfy) pending"
      hive_outbox FIRE "$fire"; printf '%s\n\n%s\n' "$day" "$digest" > "$pending"   # the FIRE is out: only the digest is left
    else note "FIRE not sent, will retry next tick"; return 1; fi
  fi
  bash "$HIVE_DIR/hive-msg.sh" send INFO "$digest" >/dev/null 2>>"$HIVE_STATE/beacon.log"; send_rc=$?
  # hive-msg.sh send exits 4 when it dropped the INFO over its daily send budget (hive-msg.sh header): deliberate, not a
  # failure, so the digest counts as posted (the outbox DIGEST below still carries it). Any other non-zero retries next tick.
  if [ "$send_rc" = 0 ] || [ "$send_rc" = 4 ]; then
    hive_outbox DIGEST "$digest"; printf '%s\n' "$day" > "$HIVE_STATE/.selftest-day"; rm -f "$pending"
  else note "digest not sent, will retry next tick"; return 1; fi
}

run_daily() {
  local day hr lock=$HIVE_STATE/.selftest-lock pending=$HIVE_STATE/.selftest-pending out details fire="" digest summary
  hive_is_triagemaster || return 0
  solo && return 0   # no channel to post to
  day=$(TZ=America/New_York hive_fmt "$NOW" +%Y-%m-%d); hr=$(TZ=America/New_York hive_fmt "$NOW" +%H)
  [ $(( 10#${hr:-0} )) -ge "${HIVE_SELFTEST_HOUR:-9}" ] || return 0
  done_today() { [ "$(tr -d '\r \n' < "$HIVE_STATE/.selftest-day" 2>/dev/null)" = "$day" ]; }
  done_today && return 0
  # Claim the day before running anything: mkdir is atomic, so two ticks cannot both post. A lock older than 10 min is a
  # crashed tick's; it is reclaimed.
  if ! mkdir "$lock" 2>/dev/null; then
    [ "$(hive_file_age "$lock")" -gt 600 ] || return 0
    rmdir "$lock" 2>/dev/null; mkdir "$lock" 2>/dev/null || return 0
  fi
  trap "rmdir '$lock' 2>/dev/null" EXIT
  done_today && return 0
  if [ "$(head -n 1 "$pending" 2>/dev/null)" != "$day" ]; then   # no result saved for today yet: run the checks once
    out=$(run_checks); summary=$(printf '%s\n' "$out" | tail -n 1); summary=${summary#selftest: }
    # (run_checks ran in a subshell: its counters are gone, so read the failed names from its lines)
    fail_names=$(printf '%s\n' "$out" | sed -n 's/^FAIL \([a-z-]*\):.*/\1/p' | tr '\n' ',' | sed 's/,$//; s/,/, /g')
    if [ -n "$fail_names" ]; then
      details=$(printf '%s\n' "$out" | grep '^FAIL ' | sed 's/^FAIL //' | tr '\n' ';' | sed 's/;$//; s/;/; /g')
      fire=$(clip "selftest FAIL $day [$fail_names]: $details")
      digest=$(clip "selftest $day: $summary; FAIL [$fail_names]: $details")
    else digest=$(clip "selftest $day: $summary"); fi
    printf '%s\n%s\n%s\n' "$day" "$fire" "$digest" > "$pending"
  fi
  send_pending
  return 0
}

if [ "${1:-}" = --daily ]; then run_daily; exit 0; fi
run_checks; [ "$fails" = 0 ]
