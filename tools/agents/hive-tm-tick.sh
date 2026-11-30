#!/bin/bash
# The TM liveness tick (issue #185, hive.md "TM liveness"). Run by hive-beacon.sh every beacon tick, on EVERY account (not only
# the holder: every healthy account holds a lease, so the role returns to a higher account on its own and a dead holder is
# replaced within its 30-min lease plus one tick). Zero tokens, no GitHub call.
# 1 Writes $HIVE_STATE/tm-tick (the epoch) only when this machine's TM loop is healthy:
#   - the triage watcher's heartbeat (.triage-watch-alive) is under TM_TICK_WATCH_SECS (15 min) old, or a headless pass
#     (.tm-pass-start, hive-at-headless.sh) started within its cap (PASS_MAX_SECONDS + 5 min);
#   - the headless session is not crash-looping (#215: under TM_SHORT_PASS_MAX consecutive passes that ended in under 60 s; the
#     watcher is a bash daemon and the wrapper refreshes .tm-pass-start, so neither proves claude works);
#   - the channel supervisor is running (msg-status.json under 5 min old);
#   - the session is not parked on a limit (hive_limit_stalled), not logged out (hive_login_expired), not paused on purpose
#     (hive_tm_paused), not switched out (hive_mt);
#   - this account is not at its own 5h or weekly stop (its usage snapshot; hive_tm_stop);
#   - this machine is not throttled ($HIVE_ACCT_STATE/throttled, written by the #179 load governor).
#   hive-voice.mjs sends a fresh tm-tick to the hub over its socket (free); the hub stamps and stores it and relays every
#   account's newest tick back in peer-ticks.txt, and its verdict in hub-tm.txt.
# 2 Runs hive-succession.sh --post, so the role is re-decided every tick even on a headless machine with no status line.
# 3 Channel fallback: while this machine's hub relay is stale (peer-ticks.txt over TM_RELAY_FRESH_SECS old), a healthy account
#   sends a channel TICK, at most every TM_TICK_CHANNEL_SECS (20 min), when it holds the role here, or nobody holds a lease, or a
#   lower account sent a channel TICK in that window (answering its challenge, so a hub outage never splits the hive).
#   #214: with a fresh relay the holder alone sends one every TM_TICK_HOLDER_SECS (25 min), so an ntfy-only machine sees its lease.
# Prints the reason when no tick was written (--why). A no-op in SINGLE_ACCOUNT (and PRIVATE) mode.
. "$(dirname "$0")/hive-env.sh" || exit 1
[ "$SINGLE_ACCOUNT" = 1 ] && exit 0
: "${TM_TICK_WATCH_SECS:=900}"
why=""
pass_max=$(( ${PASS_MAX_SECONDS:-7200} + 300 ))
if hive_mt; then why="switched out"
elif hive_tm_paused; then why="the TM session is paused on purpose"
elif [ -f "$HIVE_ACCT_STATE/throttled" ]; then why="this machine is throttled (#179)"
elif hive_tm_crashloop; then why="the headless session is crash-looping ($tm_crash_n passes in a row ended in under ${TM_SHORT_PASS_SECS}s)"
elif [ "$(hive_file_age "$HIVE_STATE/.triage-watch-alive")" -ge "$TM_TICK_WATCH_SECS" ] && [ "$(hive_file_age "$HIVE_STATE/.tm-pass-start")" -ge "$pass_max" ]; then
  why="no triage watcher heartbeat in $(( TM_TICK_WATCH_SECS / 60 )) min and no headless pass running"
elif [ "$(hive_file_age "$HIVE_STATE/msg-status.json")" -ge 300 ]; then why="the channel supervisor is not running (msg-status.json stale)"
elif hive_limit_stalled; then why="the session is parked on a usage limit"
elif hive_login_expired; then why="the session's login expired"
elif hive_tm_stop "$HIVE_ACCOUNT"; then why="at its own 5h or weekly stop"
fi
if [ -n "$why" ]; then
  [ "${1:-}" = --why ] && echo "no tick: $why"
  echo "$why" > "$HIVE_STATE/.tm-tick-why"
else
  rm -f "$HIVE_STATE/.tm-tick-why"
  date +%s > "$HIVE_STATE/tm-tick.tmp" && mv -f "$HIVE_STATE/tm-tick.tmp" "$HIVE_STATE/tm-tick"
fi
holder=$(bash "$HIVE_DIR/hive-succession.sh" --post 2>/dev/null)
[ -z "$why" ] || exit 0
# 3 the channel TICK. Without a fresh hub relay: a fallback, at most every TM_TICK_CHANNEL_SECS. With one: only the holder, at most
#   every TM_TICK_HOLDER_SECS (#214: a machine that lost its hub relay must still see the live holder's lease on the channel)
[ -f "$HIVE_STATE/msg.conf" ] || exit 0
now=$(date +%s); last=0; { read -r last; } 2>/dev/null < "$HIVE_STATE/.msg-last-tick"; last=${last//[!0-9]/}
need=0
if hive_tm_relay_fresh; then
  # ...and only while some queue peer is ntfy-only: stale on the hub relay (peer-ticks.txt) yet heard on the channel within
  # TM_HEARD_SECS. Every peer fresh on the hub (it sees the lease there) or silent everywhere (offline): no ntfy message (quota).
  if [ "$holder" = "$HIVE_ACCOUNT" ] && [ $(( now - ${last:-0} )) -ge "$TM_TICK_HOLDER_SECS" ]; then
    for h in $(hive_queue); do
      [ "$h" = "$HIVE_ACCOUNT" ] && continue
      ht=$(awk -v h="$h" '$1 == h { print int($2) }' "$HIVE_STATE/peer-ticks.txt" 2>/dev/null | tail -n 1)
      [ $(( now - ${ht:-0} )) -gt "$TM_RELAY_FRESH_SECS" ] || continue
      ct=$(awk -F'|' -v h="$h" '$2 == h && $1 + 0 > m { m = $1 + 0 } END { print int(m) }' "$HIVE_INBOX" 2>/dev/null)
      [ $(( now - ${ct:-0} )) -lt "$TM_HEARD_SECS" ] && { need=1; break; }
    done
  fi
else
  [ $(( now - ${last:-0} )) -ge "$TM_TICK_CHANNEL_SECS" ] || exit 0
  if [ "$holder" = "$HIVE_ACCOUNT" ]; then need=1
  else
    hive_tm_eval; [ "$tm_reason" = leased ] || [ "$tm_reason" = takeover ] || [ "$tm_reason" = incumbent ] || need=1
    if [ "$need" = 0 ]; then   # a lower account challenging: it ticked on the channel within the window
      below=0
      for h in $(hive_queue); do
        [ "$h" = "$HIVE_ACCOUNT" ] && { below=1; continue; }
        [ "$below" = 1 ] || continue
        t=$(awk -F'|' -v h="$h" '$3 == "TICK" && $2 == h && $1 + 0 > m { m = $1 + 0 } END { print int(m) }' "$HIVE_INBOX" 2>/dev/null)
        [ $(( now - ${t:-0} )) -lt "$TM_TICK_CHANNEL_SECS" ] && { need=1; break; }
      done
    fi
  fi
fi
[ "$need" = 1 ] && bash "$HIVE_DIR/hive-msg.sh" send TICK "ok" >/dev/null 2>&1
exit 0
