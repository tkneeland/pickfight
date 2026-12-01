#!/bin/bash
# Usage: hive-wake-pending.sh
# Zero-token wake check for headless sessions (claude -p), which nobody can type MSG/TRIAGE wakes into (issue #398).
# Prints what is new since the last call and exits 0; prints nothing and exits 1 when there is nothing. Advances its cursors.
#   triage-wake.txt  the watcher rewrites it on every wake: printed whenever its content differs from the last one seen
#   msg-inbox.log    `epoch|handle|TYPE|text`; only ASK/ANSWER/INFO lines that mention @<this account>, or TM/triagemaster when this
#                    account is the triagemaster, and not sent by this account, and not already delivered (tracked by line content, so
#                    inbox trims/re-sorts cannot cause a replay). Lines older than 30 min before the last call are never delivered.
# Cursors: $HIVE_STATE/wake-pending.seen (wake text), wake-pending.delivered (last 500 delivered inbox lines), wake-pending.last.
. "$(dirname "$0")/hive-env.sh" || exit 1
wake=$HIVE_STATE/triage-wake.txt; inbox=$HIVE_STATE/msg-inbox.log
seen=$HIVE_STATE/wake-pending.seen; delf=$HIVE_STATE/wake-pending.delivered
lastf=$HIVE_STATE/wake-pending.last; offf=$HIVE_STATE/wake-pending.offset  # legacy byte-offset cursor, removed on sight
out=""

if [ -s "$wake" ]; then
  w=$(tr -d '\r' < "$wake" | sed 's/[[:space:]]*$//')
  s=""; [ -f "$seen" ] && s=$(cat "$seen")
  if [ "$w" != "$s" ]; then out="TRIAGE $w"; printf '%s\n' "$w" > "$seen"; fi
fi

if [ -f "$inbox" ]; then
  # Delivered lines are remembered BY CONTENT, not by a byte offset into the inbox (issue #266): hive-msg.sh rewrites the inbox
  # (trims it to its last 2000 lines; backfill merges older lines in and re-sorts by epoch), which moves every byte offset and
  # made the old cursor reset to 0 or land mid-file, replaying the whole backlog. A line is printed only when it is not in the
  # delivered list and is newer than 30 min before the previous call (wake-pending.last); with no such cursor (first call, lost
  # state, upgrade from the old offset cursor) that is 30 min before now, so a lost cursor never replays old history.
  now=$(date +%s)
  touch "$delf"
  last=$(cat "$lastf" 2>/dev/null); case $last in ''|*[!0-9]*) last=$now;; esac   # no/garbled cursor: start 30 min back, not at the dawn of the log
  floor=$((last - 1800))
  re="@$HIVE_ACCOUNT([^A-Za-z0-9_-]|\$)"
  hive_is_triagemaster && re="$re|(^|[^A-Za-z0-9])(TM|triagemaster)([^A-Za-z0-9]|\$)"
  new=$(tr -d '\r' < "$delf" | cat - "$inbox" | tr -d '\r' | awk -F'|' -v me="$HIVE_ACCOUNT" -v re="$re" -v floor="$floor" -v nd="$(wc -l < "$delf" | tr -d ' ')" '
    NR <= nd { done[$0] = 1; next }
    $3 ~ /^(ASK|ANSWER|INFO)$/ && $2 != me {
      if ($1 + 0 < floor) next
      if ($0 in done) next
      t = $0; sub(/^[^|]*\|[^|]*\|[^|]*\|/, "", t)
      if (tolower(t) ~ tolower(re)) { done[$0] = 1; print } }')
  echo "$now" > "$lastf"; rm -f "$offf"
  if [ -n "$new" ]; then
    printf '%s\n' "$new" >> "$delf"
    if [ "$(wc -l < "$delf")" -gt 500 ]; then tail -n 500 "$delf" > "$delf.tmp" && mv "$delf.tmp" "$delf"; fi
    out=${out:+$out$'\n'}"MSG $new"
  fi
fi

[ -n "$out" ] || exit 1
printf '%s\n' "$out"
