#!/bin/bash
# Headless always-on AT/TM session for this machine (a detached screen never gets the interactive TUI): each run is one
# `claude -p` pass of the AT prompt (hive-keepalive.sh --print-prompt); when it exits the next one starts. Started by
# hive-watchdog.sh. A pass ends at PASS_MAX_SECONDS or when hive.md / the session prompt changes (see run_pass). Create ~/.claude/hive/at-headless.pause to hold it between passes. Log: ~/.claude/hive/at-headless.log
export PATH="$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:$PATH" HIVE_SESSION=always-on
for v in $(env | grep -o '^CLAUDE[A-Z_]*'); do unset "$v"; done
. "$(dirname "$0")/hive-env.sh" || exit 1
cd "$ROOT" || exit 1
L=$HOME/.claude/hive/at-headless.log; mkdir -p "${L%/*}"
# Pass cap (issue #124): a pass ends after PASS_MAX_SECONDS (hive.conf, default 7200) or when the fingerprint of hive.md plus
# the session prompt changes after a pull, so a long pass never keeps running on stale rules. Every PASS_CHECK_SECONDS
# (default 60) this wrapper pulls and re-checks (a shell check, no model turn); on a hit it logs one line saying why and
# ends the claude process tree, and the loop below starts a fresh pass. HIVE_HEADLESS_ONCE=1 runs one pass (tests).
# hello_tick: a liveness HELLO between and during claude passes (issue #154). Peers fire peer-silent after 2 h without any message, and a
# headless TM sends nothing of its own while no pass runs. hive-msg.sh hello sends only after HIVE_HELLO_GATE_SECS (60 min) with no send; failures never stop the loop.
# It runs in the background (one at a time) so a hung ntfy never delays the pass cap or the stale-rules check, and never while paused.
hello_pid=""
hello_tick() {
  [ -n "$hello_pid" ] && kill -0 "$hello_pid" 2>/dev/null && return 0
  bash "$HIVE_DIR/hive-msg.sh" hello >/dev/null 2>>"$L" & hello_pid=$!
}
# pull_main: git pull bounded to 60 s (when `timeout` exists) so a hung pull cannot delay the cap
pull_main() { hive_checkout_idle . || return 0; if command -v timeout >/dev/null 2>&1; then timeout 60 git pull -q --ff-only 2>/dev/null; else git pull -q --ff-only 2>/dev/null; fi; return 0; }
# Dead-session accounting (issue #215): a pass that ends by itself in under TM_SHORT_PASS_SECS (60 s) is a short pass (claude exits at
# once: CLI broke, config or 401, API unreachable). The count of consecutive short passes is in $HIVE_STATE/.tm-pass-short; at
# TM_SHORT_PASS_MAX (3) hive-tm-tick.sh stops ticking (the lease drops, the next account takes the role) and the beacon says
# tmcrash=<n>. Each short pass is also a `hive-throttle.sh crash headless` restart, so the wait before the next pass backs off.
# A pass that runs TM_SHORT_PASS_SECS, or ends on the cap or a rules change, resets the count.
pass_why=""
run_pass() {
  local fp0 start pid why="" tick=0 kl up=0
  fp0=$(hive_pass_fingerprint); start=$(date +%s)
  echo "$start" > "$HIVE_STATE/.tm-pass-start"   # hive-selftest.sh: the TM pass is under 2h old
  claude -p "$(bash tools/agents/hive-keepalive.sh --print-prompt)" --dangerously-skip-permissions </dev/null >> "$L" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1; tick=$((tick + 1)); up=$((up + 1))
    [ "$up" = "$TM_SHORT_PASS_SECS" ] && echo 0 > "$HIVE_STATE/.tm-pass-short"   # it ran long enough to be a working session
    [ "$tick" -ge "$PASS_CHECK_SECONDS" ] || continue
    tick=0; hello_tick
    if [ $(( $(date +%s) - start )) -ge "$PASS_MAX_SECONDS" ]; then why="pass reached the ${PASS_MAX_SECONDS}s cap"
    else
      pull_main
      [ "$(hive_pass_fingerprint)" != "$fp0" ] && why="hive.md or the session prompt changed on main"
    fi
    if [ -n "$why" ]; then
      echo "$(date '+%m-%d %I:%M %p') ending pass: $why; starting a fresh one" >> "$L"
      # collect the descendants once: TERM then KILL the same list, so a child that ignores TERM (or was reparented when its
      # parent died) is still killed
      hive_tree_pids "$pid"; kl=$_kt_list
      kill -TERM $kl 2>/dev/null; sleep 2; kill -KILL $kl 2>/dev/null
      break
    fi
  done
  pass_why=$why
  wait "$pid" 2>/dev/null; return $?
}
# note_pass <start epoch>: counts a short pass; prints the seconds to wait before the next pass (backoff from the crash record)
note_pass() {
  local n=0 d=0
  if [ $(( $(date +%s) - $1 )) -lt "$TM_SHORT_PASS_SECS" ] && [ -z "$pass_why" ]; then
    { read -r n; } 2>/dev/null < "$HIVE_STATE/.tm-pass-short"; n=${n//[!0-9]/}; n=$(( ${n:-0} + 1 ))
    echo "$n" > "$HIVE_STATE/.tm-pass-short"
    d=$(bash "$HIVE_DIR/hive-throttle.sh" crash headless 2>/dev/null); d=${d//[!0-9]/}
    echo "$(date '+%m-%d %I:%M %p') short pass #$n (under ${TM_SHORT_PASS_SECS}s): claude is exiting at once$([ "${d:-0}" -gt 0 ] && echo "; backing off ${d}s")" >> "$L"
    [ "$n" -ge "$TM_SHORT_PASS_MAX" ] && echo "$(date '+%m-%d %I:%M %p') crash loop: $n short passes in a row; no TM tick until a pass runs ${TM_SHORT_PASS_SECS}s" >> "$L"
  else echo 0 > "$HIVE_STATE/.tm-pass-short"; fi
  echo "${d:-0}"
}
while true; do
  [ -f "$HOME/.claude/hive/at-headless.pause" ] && { sleep 60; continue; }   # paused on purpose: no heartbeat, so peers see it silent and succession can move on
  pull_main
  echo "$(date '+%m-%d %I:%M %p') start" >> "$L"
  pstart=$(date +%s); run_pass; rc=$?
  echo "$(date '+%m-%d %I:%M %p') exit $rc" >> "$L"
  back=$(note_pass "$pstart")
  hello_tick   # right after a pass, so the gap between passes never starts silent
  [ "${HIVE_HEADLESS_ONCE:-}" = 1 ] && { wait; exit 0; }
  pause=${HEADLESS_PAUSE_SECONDS:-30}; [ "${back:-0}" -gt "$pause" ] && pause=$back
  sleep "$pause"
done
