#!/bin/bash
# Dev-channel failover (docs/agents/hive.md rule 21), zero tokens. When a dev's message in the private dev channel
# (DISCORD_DEV_CHANNEL, "#hive" below) has had no answer for HIVE_FAILOVER_SECS (10 minutes),
# the next live account in succession order takes the triagemaster role. Machines never talk to each other here:
# every decision comes from #hive itself plus this machine's inbox (hive-msg.sh), so all machines reach the same answer.
#   hive-failover.sh check            one pass. Exit 0 and print "HIVE_TAKEOVER <msg id>" when THIS account must take
#                                     over; 1 nothing to do (or this account is the holder, or not the successor);
#                                     2 not set up or Discord unreadable (no discord.conf token: asks the owner once per 6h
#                                     on the private channel); 1 at once when Discord is off (DISCORD=0, SINGLE_ACCOUNT)
#   hive-failover.sh takeover <id>    the woken agent runs it; re-checks the clock and that it is the successor first (exit 3 if not): posts "taking over from <holder> (now <me>)" as a reply
#                                     to <id>, keeps the claim only if that notice is the earliest of the notices posted
#                                     meanwhile (a rival's earlier one wins and ours is deleted: exit 3), then records
#                                     this account as triagemaster and sends TM on the private channel. The agent then
#                                     answers with hive-discord-bugs.sh --dev reply <id> "<text>".
# Rules: a message is ANSWERED by any bot reply that is not a takeover notice (an ack with no reply does not count: in
# #hive always reply). A notice restarts the 10 minute clock and names the new holder, so a taker that dies is failed
# over in turn. Holder = the newest notice's "(now X)", else this machine's triagemaster file. Successor = the first
# live account after the holder by SUCCESSION_RANK, wrapping to the lowest; with the hub's studio file, the next live
# account after it in the studio queue (hive_queue: accounts switched out are never successors), wrapping to the top. Live = TM-eligible
# by the shared rule (issue #185, hive.md "TM liveness"): heard (any channel message or tick) within HIVE_LIVE_SECS (default
# TM_HEARD_SECS, 4500) and not at its 5h or weekly stop; this account always counts as live.
# Env (tests): HIVE_NOW epoch override, HIVE_FAILOVER_SECS (600), HIVE_LIVE_SECS (4500), HIVE_ACCOUNTS_DIR.
. "$(dirname "$0")/hive-env.sh" || exit 1
. "$(dirname "$0")/hive-discord-env.sh"
# off: no Discord, or no other machine to fail over to
{ [ "$DISCORD" = 1 ] && [ "$SINGLE_ACCOUNT" != 1 ] && [ -n "$HIVE_DISCORD_DEV" ]; } || { [ "${1:-}" = check ] && exit 1; echo "hive-failover: off (needs DISCORD=1, DISCORD_DEV_CHANNEL and several accounts)" >&2; exit 2; }
now() { echo "${HIVE_NOW:-$(date -u +%s)}"; }
SECS=${HIVE_FAILOVER_SECS:-600}; LIVE=${HIVE_LIVE_SECS:-$TM_HEARD_SECS}; ACC=${HIVE_ACCOUNTS_DIR:-}
INBOX=$HIVE_STATE/msg-inbox.log; NOTICE='taking over from '
# epoch seconds a Discord snowflake id was created (64-bit shell arithmetic; no jq numbers, they lose precision)
snow() { echo $(( ( ($1 >> 22) + 1420070400000 ) / 1000 )); }
rank_of() { if [ -n "$ACC" ]; then sed -n 's/^SUCCESSION_RANK=\([0-9]*\).*/\1/p' "$ACC/$1.conf" 2>/dev/null | head -n 1; else hive_rank_of "$1"; fi; }
live() {  # live <account>: TM-eligible by the shared rule (hive.md "TM liveness", #185): heard or ticked within the window, not at a stop
  [ "$1" = "$HIVE_ACCOUNT" ] && return 0
  hive_tm_stop "$1" && return 1
  local h t; h=$(hive_tm_heard "$1"); t=$(hive_tm_tick_of "$1"); [ "${t:-0}" -gt "${h:-0}" ] && h=$t
  [ "${h:-0}" -gt 0 ] && [ $(( $(now) - h )) -le "$LIVE" ]
}
successor() {  # successor <holder>: the next live account by rank after it (wraps), never the holder itself
  local hr h r order first="" seen=0
  if hive_studio_on; then   # the studio queue (hive_queue: accounts that are in, in the hub's order)
    order=$(hive_queue)
    for h in $order; do [ "$h" = "$1" ] && { seen=1; continue; }; [ "$seen" = 1 ] && live "$h" && { echo "$h"; return; }; done
    for h in $order; do [ "$h" = "$1" ] && return; live "$h" && { echo "$h"; return; }; done
    return
  fi
  hr=$(rank_of "$1"); hr=${hr:-0}
  order=$(for h in $(if [ -n "$ACC" ]; then for f in "$ACC"/*.conf; do basename "$f" .conf; done; else hive_handles; fi); do
    case $h in (_*|example-*) continue;; esac
    r=$(rank_of "$h"); [ -n "$r" ] && echo "$r $h"; done | sort -n | awk '{print $2}')
  for h in $order; do [ "$h" = "$1" ] && continue
    [ "$(rank_of "$h")" -gt "$hr" ] && live "$h" && { echo "$h"; return; }; done
  for h in $order; do [ "$h" = "$1" ] && continue
    [ "$(rank_of "$h")" -lt "$hr" ] && live "$h" && { echo "$h"; return; }; done
}
fetch() {  # the newest 50 messages of #hive as a JSON array; fails when Discord does
  local p; p=$(dcurl "/channels/$HIVE_DISCORD_DEV/messages?limit=50") || return 2
  echo "$p" | jq -e 'type == "array"' >/dev/null 2>&1 || { echo "hive-failover: Discord said $(echo "$p" | head -c 160)" >&2; return 2; }
  echo "$p"
}
# unanswered <messages json>: "<id> <newest notice id or -> <its new holder or ->" per human message with no real answer, oldest first
unanswered() {
  echo "$1" | jq -r --arg n "$NOTICE" '
    sort_by(.id | [length, .]) as $all
    | $all[] | select(.author.bot != true and (.type // 0 | IN(0, 19)) and ((.content // "") != "")) | .id as $id
    | [$all[] | select(.author.bot == true and .message_reference.message_id == $id)] as $r
    | select(([$r[] | select(.content | startswith($n) | not)] | length) == 0)
    | ([$r[] | select(.content | startswith($n))] | last) as $t
    | "\($id) \($t.id // "-") \($t.content // "" | capture("\\(now (?<w>[^)]+)\\)").w // "-")"'
}
# due <id> <notice id or -> <new holder or ->: 0 when the 10 min clock has run out (from the newest notice, if any), the
# message is under 24h old, this account is not the holder and it is the designated successor. Sets H (the holder).
due() {
  local t0; t0=$(snow "$1"); [ "$2" != - ] && t0=$(snow "$2")
  [ $(( $(now) - t0 )) -ge "$SECS" ] || return 1
  [ $(( $(now) - $(snow "$1") )) -le 86400 ] || return 1
  H=$(holder_for "$3"); [ "$H" = "$HIVE_ACCOUNT" ] && return 1
  [ "$(successor "$H")" = "$HIVE_ACCOUNT" ]
}
holder_for() { [ "${1:--}" != - ] && echo "$1" || hive_triagemaster; }
# finish_claim <old holder>: take the role the way hive-succession.sh reads it: a TM "<me> until failover <expiry>" on the
# private channel plus a local marker, honoured on every machine until it expires. Idempotent: a live marker of ours is kept.
finish_claim() {
  local exp m_who m_exp
  [ -f "$HIVE_STATE/takeover" ] && read -r m_who m_exp _ < "$HIVE_STATE/takeover"
  if [ "$m_who" = "$HIVE_ACCOUNT" ] && [ "${m_exp:-0}" -gt "$(now)" ]; then echo "$HIVE_ACCOUNT" > "$HIVE_STATE/triagemaster"; return 0; fi
  exp=$(( $(now) + ${HIVE_TAKEOVER_SECS:-21600} ))
  echo "$HIVE_ACCOUNT $exp $(now)" > "$HIVE_STATE/takeover"; echo "$HIVE_ACCOUNT" > "$HIVE_STATE/triagemaster"
  bash "$HIVE_DIR/hive-msg.sh" send TM "$HIVE_ACCOUNT until failover $exp (from $1, #hive $2)" >/dev/null 2>&1
}
case "${1:-}" in
  check)
    # retired with hive Discord posting (#273, #283): the takeover is refused, so a check would only wake sessions for nothing
    hive_discord_post_ok || exit 1
    if [ -z "$HIVE_DISCORD_TOKEN" ]; then   # not set up: ask the owner once per 6h, never fail silently
      s=$(hive_mtime "$HIVE_STATE/.hive-noconf-asked" || true); s=${s:-0}
      if [ $(( $(date +%s) - s )) -ge 21600 ]; then
        bash "$HIVE_DIR/hive-msg.sh" send ASK "$HIVE_ACCOUNT has no Discord bot token, so it cannot watch the dev channel for failover (rule 21). Owner: share the bot token out of band; it goes in \$HIVE_STATE/discord.conf as HIVE_DISCORD_TOKEN=..., never in git." >/dev/null 2>&1
        touch "$HIVE_STATE/.hive-noconf-asked"
      fi
      exit 2
    fi
    msgs=$(fetch) || exit 2
    unanswered "$msgs" | while read -r id nid nowh; do
      due "$id" "$nid" "$nowh" || continue
      # debounce: a wake for this message and this notice is not repeated for 5 min (the agent may be mid-takeover)
      st=$HIVE_STATE/.hive-failover-$id-$nid; w=$(hive_mtime "$st" || true); w=${w:-0}
      [ $(( $(date +%s) - w )) -lt 300 ] && continue
      touch "$st"; echo "HIVE_TAKEOVER $id"; exit 10
    done
    [ $? = 10 ] && exit 0; exit 1 ;;
  takeover)
    id=${2:-}; case $id in ""|*[!0-9]*) echo "usage: hive-failover.sh takeover <message id>" >&2; exit 2;; esac
    hive_discord_need_token hive-failover
    hive_discord_post_ok || { echo "hive-failover: Discord posting is off (issue #273); takeover notices are not posted. Succession runs on the hub/beacon rule (hive-succession.sh)" >&2; exit 2; }
    msgs=$(fetch) || exit 2
    line=$(unanswered "$msgs" | awk -v i="$id" '$1==i') || true
    [ -n "$line" ] || { echo "message $id is already answered (or not in #hive)"; exit 3; }
    read -r _ nid nowh <<EOT
$line
EOT
    # re-check right before acting, on fresh data: a stale wake, an earlier takeover (its notice restarts the clock) or
    # a different successor all mean another machine owns this one
    if ! due "$id" "$nid" "$nowh"; then
      if [ "$nowh" = "$HIVE_ACCOUNT" ]; then   # our own notice is already there (a retry after a lost post): finish the claim
        finish_claim "$H" "$id"; echo "TAKEOVER_OK (notice already posted)"; exit 0
      fi
      [ "$H" = "$HIVE_ACCOUNT" ] && { echo "already the holder"; exit 0; }
      echo "not due, or not the successor: another machine owns message $id"; exit 3
    fi
    h=$H
    before=$(echo "$msgs" | jq -r --arg i "$id" '[.[] | select(.message_reference.message_id == $i) | .id] | join(" ")')
    body=$(jq -n --arg t "${NOTICE}${h} (now ${HIVE_ACCOUNT})" --arg id "$id" '{content: $t, message_reference: {message_id: $id}, allowed_mentions: {parse: []}}')
    mine=$(dcurl "/channels/$HIVE_DISCORD_DEV/messages" -X POST -H "Content-Type: application/json" -d "$body" | jq -r '.id // empty')
    after=$(fetch) || exit 2
    # a post that timed out may still have landed: find our own new notice instead of posting a second one
    [ -n "$mine" ] || mine=$(echo "$after" | jq -r --arg i "$id" --arg t "(now ${HIVE_ACCOUNT})" --arg n "$NOTICE" --arg b " $before " '
      [.[] | .id as $mid | select(.message_reference.message_id == $i and (.content | startswith($n)) and (.content | endswith($t)) and ($b | contains(" " + $mid + " ") | not)) | .id]
      | sort_by([length, .]) | first // empty')
    [ -n "$mine" ] || { echo "hive-failover: could not post the notice" >&2; exit 2; }
    # the earliest notice posted since we looked wins; a later one yields (deleting its own message is best effort)
    win=$(echo "$after" | jq -r --arg i "$id" --arg n "$NOTICE" --arg b " $before " '
      [.[] | .id as $mid | select(.message_reference.message_id == $i and (.content | startswith($n)) and ($b | contains(" " + $mid + " ") | not)) | .id]
      | sort_by([length, .]) | first // empty')
    if [ "$win" != "$mine" ]; then
      dcurl "/channels/$HIVE_DISCORD_DEV/messages/$mine" -X DELETE >/dev/null 2>&1
      echo "another machine took over first (notice $win)"; exit 3
    fi
    finish_claim "$h" "$id"
    echo "TAKEOVER_OK from $h"; exit 0 ;;
  *) echo "usage: hive-failover.sh check|takeover <message id>" >&2; exit 2 ;;
esac
