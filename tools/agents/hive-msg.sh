#!/bin/bash
# Private account-to-account doorbell. Transport (issue #135): the hub's machine channel first (over the voice runner's socket, shown in
# the Hive log only, never in chat), ntfy as the fallback when the hub is unreachable and as the phone push for FIREs; see "the machine
# channel" below. The channel only nudges; verify everything on GitHub.
#   hive-msg.sh init                  create $HIVE_STATE/msg.conf with a random secret topic (never commit it)
#   hive-msg.sh send <TYPE> <text>    TYPE: CLAIM RELEASE USAGE ASK ANSWER INFO FIRE HELLO TM TICK
#                                   USAGE is the only usage beacon (hive-beacon.sh); TM "<handle> until <reset ISO>" (hive-succession.sh --post)
#   hive-msg.sh claim|release <n>     send CLAIM / RELEASE <n>
#   hive-msg.sh listen                long-lived: appends to msg-inbox.log, writes CLAIM/ASK/FIRE lines to msg-wake.txt, and
#                                   an ANSWER to a hive-ask.sh question that timed out (its [q<id>] in ask-open.txt) too
#   hive-msg.sh backfill              one pass: append the channel's cached last 12h (ntfy poll) to msg-inbox.log, skipping
#                                   lines already there; hive_usage_backfill runs it when the inbox is missing or 6h+ stale
#   hive-msg.sh ping [window]         passive: exit 0 when the channel returns a message in the window (default 12h; hive-selftest.sh); sends nothing
#   hive-msg.sh claimed <n>           exit 0 when another account CLAIMed <n> in the last 24h and has not RELEASEd it
#   hive-msg.sh heartbeat             one pass: send HELLO when this account sent nothing for 60 min; wake (MSG FIRE peer-silent)
#                                   when a peer sent nothing (any type) for 2h+; ASK a peer whose USAGE has no real weekly numbers (7d ? or reset 1970; r5=1970 alone is fine) to
#                                   fix its status line (every 6h at most)
#   hive-msg.sh hello                 send HELLO when this account sent nothing for HIVE_HELLO_GATE_SECS, 60 min (the heartbeat's liveness half alone; the
#                                   headless TM wrapper and keepalive call it between claude passes, issue #154)
#   hive-msg.sh run                   supervisor: keeps `listen` alive and runs `heartbeat` every 60 s (screen/launchd/systemd;
#                                   windows/hive-supervise.sh msg on Windows). hive-join.sh restarts it when it is down.
#   hive-msg.sh status [line]         writes msg-status.json (state running, the line, and quota: the 429 backoff's until ISO or null)
# One listener and one supervisor per $HIVE_STATE: `listen` holds msg-listen.pid and `run` msg-run.pid (hive_pidlock); a second
# one exits 0 at once.
# Send budget (issue #111; ntfy.sh's free tier allows about 250 messages a day per IP): send counts every ntfy send of every type, from
# every repo and account on this machine, per UTC day in one counter (.msg-count-<day> in the state root, issue #230). Once 70% of HIVE_MSG_DAILY_MAX (default 100) is used, USAGE, HELLO and INFO are dropped (exit 4,
# logged to beacon.log once per 30 min per type with a suppressed count), except a HELLO (the liveness signal), which still goes out every
# HIVE_HELLO_GATE_SECS (60 min) up to HIVE_MSG_HELLO_STOP_PCT (default 100) of the budget (issue #155), so a capped `send HELLO` can return 0; CLAIM, RELEASE, ASK, ANSWER, FIRE, TM and TICK (the TM liveness fallback, at most every 20 min and only without the hub, issue #185) always go out. On HTTP 429 sends stop until now +
# retry-after (.msg-backoff-until, exit 3, logged once); other failures are logged with their HTTP code (exit 1).
# Conf $HIVE_STATE/msg.conf: HIVE_MSG_TOPIC=..., optional HIVE_MSG_SERVER (default https://ntfy.sh), optional HIVE_MSG_TOKEN
# (an ntfy access token, sent as Authorization: Bearer through the curl config on stdin, for a paid tier or a self-hosted
# server). Off in SINGLE_ACCOUNT (and so PRIVATE) mode: nothing is sent or read.
# Every line sent ends with " [s<n>/<max>]" (this account's daily send count); the receiver strips it and records it.
# Env: HIVE_MSG_WAKE (path the listener writes wake lines to; default $HIVE_STATE/msg-wake.txt), HIVE_NOW (epoch override for tests), HIVE_MSG_NOSEND=1 (heartbeat sends nothing), HIVE_MSG_DAILY_MAX.
_s=$0; case $_s in */*) _s=${_s%/*}; [ -n "$_s" ] || _s=/;; *) _s=.;; esac
. "$_s/hive-env.sh" || exit 1
CONF=$HIVE_STATE/msg.conf
# Liveness knobs (issue #155): HELLO_GATE_SECS = the one HELLO cadence (heartbeat, hello, and the capped gate; must stay under the
# peer-silent 2 h and HIVE_PEER_LIVE_SECS), HELLO_STOP_PCT = the budget percent where even HELLO stops (default 100),
# DROP_LOG_SECS = how often one refused type is logged.
HELLO_GATE_SECS=${HIVE_HELLO_GATE_SECS:-3600}; HELLO_STOP_PCT=${HIVE_MSG_HELLO_STOP_PCT:-100}; DROP_LOG_SECS=${HIVE_MSG_DROP_LOG_SECS:-1800}
INBOX=$HIVE_STATE/msg-inbox.log
WAKE=${HIVE_MSG_WAKE:-$HIVE_STATE/msg-wake.txt}   # HIVE_MSG_WAKE: a stack repo's listener (hive-watchdog.sh) wakes the TM watcher of the install that runs it
ASK_OPEN=$HIVE_STATE/ask-open.txt
# ask_for_me <rest-of-ASK>: true for a broadcast (no leading @) or an ASK addressed @<me> followed by end, space, : or ,
ask_for_me() { case $1 in "@$HIVE_ACCOUNT"|"@$HIVE_ACCOUNT"[\ :,]*) return 0;; @*) return 1;; esac; return 0; }
# 0 when <answer text> starts with the [q<id>] of a hive-ask.sh question from <account> that timed out: the
# question is closed so it wakes once. Open questions older than 24h are dropped.

late_answer() {  # late_answer <account> <answer text>
  local id hit t; t=$(date -u +%s)
  case $2 in "[q"*"]"*) id=${2#[}; id=${id%%]*};; *) return 1;; esac
  [ -f "$ASK_OPEN" ] || return 1
  hit=$(awk -F'|' -v id="$id" -v a="$1" -v t="$t" '$1 == id && $2 == a && $3 + 86400 >= t' "$ASK_OPEN")
  awk -F'|' -v id="$id" -v a="$1" -v t="$t" '!($1 == id && $2 == a) && $3 + 86400 >= t' "$ASK_OPEN" > "$ASK_OPEN.tmp"     && mv "$ASK_OPEN.tmp" "$ASK_OPEN"
  [ -n "$hit" ]
}
now() { echo "${HIVE_NOW:-$(date -u +%s)}"; }
iso() { TZ=UTC hive_fmt "$1" +%Y-%m-%dT%H:%M:%SZ; }
log() { echo "$(iso "$(now)") hive-msg: $*" >> "$HIVE_STATE/beacon.log"; }
conf_val() { sed -n "s/^$1=//p" "$CONF" | tr -d '\r"'"'"' ' | head -n 1; }
load_conf() {
  HIVE_MSG_TOPIC=""; HIVE_MSG_SERVER=""; HIVE_MSG_TOKEN=""
  # read the conf without sourcing it, tolerating CRLF (Windows editors) and quotes
  # one pass over the conf, no sed|tr|head per key (issue #338); the first line of each key wins, CR, quotes and spaces dropped
  local l v t_=0 s_=0 k_=0 _strip=$'\r"\' '
  [ -f "$CONF" ] && while IFS= read -r l || [ -n "$l" ]; do
    case $l in
      HIVE_MSG_TOPIC=*) [ $t_ = 1 ] && continue; t_=1; v=${l#*=}; v=${v//[$_strip]/}; HIVE_MSG_TOPIC=$v;;
      HIVE_MSG_SERVER=*) [ $s_ = 1 ] && continue; s_=1; v=${l#*=}; v=${v//[$_strip]/}; HIVE_MSG_SERVER=$v;;
      HIVE_MSG_TOKEN=*) [ $k_ = 1 ] && continue; k_=1; v=${l#*=}; v=${v//[$_strip]/}; HIVE_MSG_TOKEN=$v;;
    esac
  done < "$CONF"
  HIVE_MSG_SERVER=${HIVE_MSG_SERVER:-https://ntfy.sh}
  [ -n "$HIVE_MSG_TOPIC" ]
}
# The topic URL (and the access token, if any) as curl config lines, fed on stdin (`curl -K -`): in argv the secrets show in
# `ps`. Optional $1 is appended to the URL (a path and query). load_conf has stripped quotes and spaces from all parts.
topic_url_conf() {
  printf 'url = "%s/%s%s"\n' "$HIVE_MSG_SERVER" "$HIVE_MSG_TOPIC" "${1:-}"
  [ -z "$HIVE_MSG_TOKEN" ] || printf 'header = "Authorization: Bearer %s"\n' "$HIVE_MSG_TOKEN"
}
# Send count suffix (issue #34): every line carries this account's daily send count, " [s<n>/<max>]" (short: the ntfy message
# limit is ~250 chars). The receiver (listen, backfill) strips it before anything reads the text and records the newest count per
# account in $HIVE_STATE/.msg-sends-<account> ("<epoch> <n> <max>"; hive.sh status reads it to say "beacon held: send cap").
# strip_sends <from> <epoch> <text>: sets SENDS_REST to the text without the suffix and records the count when it is newer.
strip_sends() {
  local suf=${3##* } n mx; SENDS_REST=$3
  case $suf in "[s"[0-9]*/[0-9]*"]") ;; *) return 0;; esac
  n=${suf#"[s"}; n=${n%%/*}; mx=${suf#*/}; mx=${mx%"]"}
  case $n$mx in *[!0-9]*) return 0;; esac
  if [ "$suf" = "$3" ]; then SENDS_REST=""; else SENDS_REST=${3% *}; fi
  local f=$HIVE_STATE/.msg-sends-$1 old=0; { read -r old _; } 2>/dev/null < "$f"; old=${old%.*}
  case $old in ''|*[!0-9]*) old=0;; esac
  [ "${2%.*}" -ge "$old" ] 2>/dev/null && echo "${2%.*} $n $mx" > "$f"
  return 0
}
# log_throttled <key> <secs> <msg>: log <msg> at most once per <secs> per key (.msg-throttle-<key> = "<epoch> <suppressed>"); the next
# line says how many were suppressed. A clock that went backwards (now earlier than the stamp) counts as expired.
log_throttled() {
  local f=$HIVE_STATE/.msg-throttle-$1 dl=0 sup=0 t; t=$(now); { read -r dl sup; } 2>/dev/null < "$f"
  case $dl in ''|*[!0-9]*) dl=0;; esac; case $sup in ''|*[!0-9]*) sup=0;; esac
  if [ "$t" -lt "$dl" ] || [ $((t - dl)) -ge "$2" ]; then
    if [ "$sup" -gt 0 ]; then log "$3 ($sup more suppressed)"; else log "$3"; fi
    echo "$t 0" > "$f"
  else echo "$dl $((sup + 1))" > "$f"; fi
}
# ---- the machine channel (issue #135) ------------------------------------------------------------------------------------
# Transport: the hub first, ntfy as the fallback and the phone push. The voice runner (hive-voice.mjs) holds the hub socket; this
# script talks to it through files in $HIVE_STATE (docs/hub/voice-protocol.md, "Machine channel").
#   hub-link          the runner rewrites it every 10 s: "up <epoch>" while connected, "down <epoch>" after a disconnect
#   hub-outbox/       send writes <id>.msg here; the runner forwards it and writes <id>.ack ("ok <legacy>" | "no <why>")
#   hub-inbox.log     the runner appends what other machines sent: "<id>|<epoch>|<from>|<TYPE>|<text>"; `listen` follows it
# Rollout scheme (old machines only read ntfy): CLAIM RELEASE ASK ANSWER FIRE TM go to BOTH, always (FIRE is also the phone push; TICK
# is the dead-hub fallback and goes to ntfy only). The beacons USAGE HELLO INFO go hub-only, which is what saves the ntfy quota, but only
# once the hub reports `legacy 0` in its ack (every roster account has a listener that reads the hub channel); until then they go to
# both. HIVE_MSG_TRANSPORT (env or msg.conf): auto (default), dual (beacons always both), hub (beacons hub-only whatever legacy says),
# ntfy (the hub is not used). A receiver reads both paths and delivers a message that arrives by both once (twin_seen): both copies carry
# the sender's message id (the outbox id; on ntfy as a "m-<id>" tag, which old receivers ignore), and the text is cut once, in send.
# Exit codes of send: 0 sent, 1 failed, 2 bad type, 3 ntfy 429 backoff, 4 over the budget, 5 the hub delivered it and ntfy failed.
TRANSPORT=${HIVE_MSG_TRANSPORT:-}
hub_link_up() {  # the runner says it is connected, and said so within 30 s (real clock: the runner writes real time)
  local st="" at=""; { read -r st at; } 2>/dev/null < "$HIVE_STATE/hub-link"
  [ "$st" = up ] || return 1
  case $at in ''|*[!0-9]*) return 1;; esac
  [ $(( $(date -u +%s) - at )) -le 30 ]
}
# hub_send <TYPE> <id> <text>: 0 when the hub accepted it (HUB_LEGACY = accounts not yet reading the hub channel for this repo; also
# kept in .msg-hub-legacy for hub_blind); else 1 at once (no link, refused) or after HIVE_MSG_HUB_WAIT_DS tenths of a second (default
# 40, so never more than 4 s) without an answer. <id> is the sender's message id: it names the outbox file and rides on the ntfy copy
# too (a "m-<id>" tag), which is how a receiver knows the two copies are one message. <text> is already clean and capped (send).
hub_send() {
  HUB_LEGACY=""
  [ "$TRANSPORT" = ntfy ] && return 1
  local type=$1 id=$2 text=$3 box ack st="" leg="" i=0 w=${HIVE_MSG_HUB_WAIT_DS:-40}
  # hub-blocked: the marker of the recovery drill (hive-drill.sh hubblock, #181) and nothing else writes it. While it exists the hub is
  # skipped, so the send goes over ntfy; each skipped send is counted in .msg-hub-blocked-hits (the drill's proof). A marker older than
  # 10 min is a crashed drill's: removed here and never honoured, so a leftover marker cannot keep the hub off.
  if [ -f "$HIVE_STATE/hub-blocked" ]; then
    if [ -n "$(find "$HIVE_STATE/hub-blocked" -mmin +10 2>/dev/null)" ]; then rm -f "$HIVE_STATE/hub-blocked"
    else echo "$id" >> "$HIVE_STATE/.msg-hub-blocked-hits"; return 1; fi
  fi
  [ -f "$HIVE_STATE/hub-link" ] || return 1   # no runner ever ran for this state folder: plain ntfy, silently
  hub_link_up || { log_throttled hub-down 1800 "hub link is down: $type goes over ntfy"; return 1; }
  box=$HIVE_STATE/hub-outbox
  mkdir -p "$box" 2>/dev/null || return 1
  find "$box" -type f -mmin +5 -exec rm -f {} + 2>/dev/null
  printf '%s\t%s\t%s\n' "${HIVE_SLUG/__//}" "$type" "$text" > "$box/$id.tmp" && mv -f "$box/$id.tmp" "$box/$id.msg" || return 1
  ack=$box/$id.ack
  while [ "$i" -lt "$w" ] && [ ! -f "$ack" ]; do sleep 0.1; i=$((i + 1)); done
  if [ -f "$ack" ]; then
    { read -r st leg; } 2>/dev/null < "$ack"; rm -f "$ack" "$box/$id.msg"
    [ "$st" = ok ] || { log_throttled hub-refused 1800 "hub refused $type ($leg): using ntfy"; return 1; }
    case $leg in ''|*[!0-9]*) leg=1;; esac
    HUB_LEGACY=$leg; echo "$leg" > "$HIVE_STATE/.msg-hub-legacy"; echo "$id" > "$HIVE_STATE/.msg-hub-ok"; return 0   # .msg-hub-ok: the last id the hub took (the drill's proof)
  fi
  rm -f "$box/$id.msg"
  log_throttled hub-silent 1800 "hub did not answer a $type in $((w / 10)) s: using ntfy"
  return 1
}
send() {  # send <TYPE> <text...>   exit 0 sent, 1 failed or refused, 2 bad type, 3 quota backoff (429), 4 over the budget,
          # 5 the hub delivered it but the ntfy half failed (a FIRE's phone push is pending; callers treat it as sent)
  local type=$1 hub=0 rc cut; shift
  case $type in CLAIM|RELEASE|USAGE|ASK|ANSWER|INFO|FIRE|HELLO|TM|TICK) ;; *) echo "hive-msg: bad type '$type'" >&2; return 2;; esac
  [ "$type" = CLAIM ] && { hive_guard claim || return 1; }
  load_conf || { echo "hive-msg: no topic configured (run hive-msg.sh init); not sent" >&2; return 0; }
  case "$*" in *"$HIVE_MSG_TOPIC"*) echo "hive-msg: refusing to send text containing the topic" >&2; return 1;; esac
  if [ -n "$HIVE_MSG_TOKEN" ]; then case "$*" in *"$HIVE_MSG_TOKEN"*) echo "hive-msg: refusing to send text containing the access token" >&2; return 1;; esac; fi
  [ -n "$TRANSPORT" ] || TRANSPORT=$(conf_val HIVE_MSG_TRANSPORT); TRANSPORT=${TRANSPORT:-auto}
  # One text for both paths, cut here and not later: the ntfy listener cuts the whole line "<from> <TYPE> <text> [sN/M]" at 300 characters
  # and the hub cuts the text at 300, so a long text would reach the receiver as two different strings (twice delivered, a wake each).
  # The 14 is the longest " [s<n>/<max>]" suffix; control characters become spaces and the ends are trimmed, as every receiver does.
  cut=$((300 - ${#HIVE_ACCOUNT} - ${#type} - 2 - 14)); [ "$cut" -ge 20 ] || cut=20
  set -- "$(printf '%s' "$*" | tr '[:cntrl:]' ' ' | cut -c1-"$cut" | sed 's/^ *//; s/ *$//')"
  MID=$(date -u +%s)-$$-$RANDOM
  if [ "$type" != TICK ] && hub_send "$type" "$MID" "$1"; then
    hub=1; echo "$(now)" > "$HIVE_STATE/.msg-last-sent"; touch "$HIVE_STATE/.msg-sent-ok"
    case $type in USAGE|HELLO|INFO)   # beacons: hub-only once nobody is left on ntfy
      { [ "$HUB_LEGACY" = 0 ] && [ "$TRANSPORT" != dual ]; } || [ "$TRANSPORT" = hub ] && return 0;; esac
  fi
  send_ntfy "$type" "$@"; rc=$?
  # the hub took a beacon, so the log has it even when ntfy is capped or backing off; a dual type returns ntfy's own result
  [ "$hub" = 1 ] && case $type in USAGE|HELLO|INFO) return 0;; esac
  [ "$hub" = 1 ] && [ "$rc" != 0 ] && return 5
  return $rc
}
send_ntfy() {  # send_ntfy <TYPE> <text...>: the ntfy half (budget, 429 backoff); same exit codes as send
  local type=$1 t day n code hdr ra u max=${HIVE_MSG_DAILY_MAX:-100}; shift
  t=$(now)
  hive_msg_quota_until >/dev/null && return 3   # paused after a 429 (logged once, when it started)
  day=$(TZ=UTC hive_fmt "$t" +%Y-%m-%d)
  # one counter per machine (issue #230): a line per ntfy send in $HIVE_MSG_COUNT_DIR/.msg-count-<UTC day>, shared by every repo and account
  n=0; while read -r _; do n=$((n + 1)); done 2>/dev/null < "$HIVE_MSG_COUNT_DIR/.msg-count-$day"
  case $type in USAGE|HELLO|INFO)
    if [ $((n * 100)) -ge $((max * 70)) ]; then
      # Capped (issue #155). A HELLO is the liveness signal peers read (peer-silent fires at 2 h, a peer counts as live for
      # HIVE_PEER_LIVE_SECS): it keeps going at the normal cadence, one per HELLO_GATE_SECS, until HELLO_STOP_PCT of the budget
      # (default 100: about 24 a day, the budget is reserved for it). Every other drop, and a HELLO held back, is logged once per
      # DROP_LOG_SECS per type with a suppressed count (the callers retry every minute and learn nothing from the repeats).
      if [ "$type" = HELLO ] && [ $((n * 100)) -lt $((max * HELLO_STOP_PCT)) ] && [ $((t - $(last_sent))) -ge "$HELLO_GATE_SECS" ]; then :
      else
        log_throttled "dropped-$type" "$DROP_LOG_SECS" "dropped $type: $n of $max daily sends used (USAGE/HELLO/INFO stop at 70%; HELLO goes on every ${HELLO_GATE_SECS}s to ${HELLO_STOP_PCT}%)"
        return 4
      fi
    fi;; esac
  hdr=$HIVE_STATE/.msg-hdr.$$
  code=$({ topic_url_conf; [ -z "${MID:-}" ] || printf 'header = "Tags: m-%s"\n' "$MID"; } | curl -s -m 5 -K - -D "$hdr" -o /dev/null -w '%{http_code}' -d "$HIVE_ACCOUNT $type $* [s$((n + 1))/$max]" 2>/dev/null)
  ra=$(tr -d '\r' 2>/dev/null < "$hdr" | sed -n 's/^[Rr][Ee][Tt][Rr][Yy]-[Aa][Ff][Tt][Ee][Rr]:[[:space:]]*//p' | tail -n 1); rm -f "$hdr"
  case $code in
    2[0-9][0-9]) ;;
    429) case $ra in ''|*[!0-9]*) ra=3600;; esac; [ "$ra" -gt 86400 ] && ra=86400
         u=$((t + ra)); echo "$u" > "$HIVE_STATE/.msg-backoff-until"
         log "$type failed: HTTP 429 (daily quota); all sends paused until $(iso "$u")"; return 3;;
    *) log "$type failed: HTTP ${code:-000}"; return 1;;
  esac
  # an O_APPEND write of one short line is atomic, so concurrent senders never lose a count (a read-modify-write would)
  mkdir -p "$HIVE_MSG_COUNT_DIR" 2>/dev/null; echo x >> "$HIVE_MSG_COUNT_DIR/.msg-count-$day"
  for u in "$HIVE_MSG_COUNT_DIR"/.msg-count-*; do [ "$u" = "$HIVE_MSG_COUNT_DIR/.msg-count-$day" ] || rm -f "$u"; done   # earlier days
  echo "$t" > "$HIVE_STATE/.msg-last-sent"; touch "$HIVE_STATE/.msg-sent-ok"
  [ "$type" = TICK ] && echo "$t" > "$HIVE_STATE/.msg-last-tick"   # hive_tm_tick_of: our own channel tick, as peers see it
  return 0
}
# epoch of this account's last successful send (.msg-last-sent; .msg-sent-ok's mtime from older versions); 0 when none
last_sent() {
  local s=""; { read -r s; } 2>/dev/null < "$HIVE_STATE/.msg-last-sent"; s=${s//$'\r'/}; s=${s// /}
  case $s in ''|*[!0-9]*) s=$(hive_mtime "$HIVE_STATE/.msg-sent-ok" || true);; esac
  echo "${s:-0}"
}
# hello_due: this account sent nothing for HIVE_HELLO_GATE_SECS (default 60 min; the one HELLO cadence, hive-env.sh): heartbeat and hello
hello_due() { [ $(( $(now) - $(last_sent) )) -ge "$HIVE_HELLO_GATE_SECS" ]; }
write_status() {  # write_status <line>: msg-status.json, the liveness signal hive-join.sh and hive-tm-check.sh read
  local q qi=""; q=$(hive_msg_quota_until) && qi=$(iso "$q")
  jq -n --arg a "$HIVE_ACCOUNT" --arg l "${1:-}" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg q "$qi" \
    '{account:$a,state:"running",line:$l,at:$t,quota:(if $q == "" then null else $q end)}' > "$HIVE_STATE/msg-status.json"
}
# ---- receiving: one delivery path for ntfy and the hub (issue #135) -------------------------------------------------------
# twin_seen <ntfy|hub> <from> <type> <text> <mid|-> <epoch>: 0 when the OTHER path already delivered this message (the pending copy is
# consumed, so two genuine identical sends still deliver twice), else records this one as pending and returns 1. Two copies are one
# message when they carry the same sender id (mid: the hub id's tail, the ntfy "m-<id>" tag); two different ids are never twins, however
# alike the words. A copy without an id (an older sender's ntfy line) pairs by from|type|text only when the message times are within
# 300 s, so "RELEASE 42" an hour later is its own message. Ledger .msg-twin ("<path>\t<arrived>\t<msg epoch>\t<mid>\t<from|type|text>")
# keeps 3 h, longer than the hub's 2 h replay, so a replay never double-delivers.
twin_seen() {
  local other=hub l=$HIVE_STATE/.msg-twin; [ "$1" = hub ] && other=ntfy
  [ -f "$l" ] || : > "$l"
  K="$2|$3|$4" P=$1 O=$other N=$(date -u +%s) M=${5:--} T=${6%.*} awk -F'\t' 'BEGIN { k = ENVIRON["K"]; p = ENVIRON["P"]; o = ENVIRON["O"]; n = ENVIRON["N"] + 0; m = ENVIRON["M"]; t = ENVIRON["T"] + 0 }
    n - $2 > 10800 { next }
    !f && $1 == o {
      if (m != "-" && $4 != "-") hit = (m == $4)
      else { d = t - $3; hit = ($5 == k && d <= 300 && d >= -300) }
      if (hit) { f = 1; next }
    }
    { print }
    END { if (!f) printf "%s\t%d\t%d\t%s\t%s\n", p, n, t, m, k; exit !f }' "$l" > "$l.tmp"
  local rc=$?
  tail -n 3000 "$l.tmp" > "$l" 2>/dev/null; rm -f "$l.tmp"
  return $rc
}
LOCKD=$HIVE_STATE/.msg-deliver.lock
lock_take() {  # a mkdir lock around the inbox append (two readers: ntfy and hub); 0 held, 1 gave up (deliver anyway: never lose a message)
  local i=0
  while ! mkdir "$LOCKD" 2>/dev/null; do
    i=$((i + 1)); [ "$i" -ge 30 ] && { rmdir "$LOCKD" 2>/dev/null; mkdir "$LOCKD" 2>/dev/null && return 0; return 1; }
    sleep 0.1
  done
  return 0
}
DELIVERED=0
# deliver <ntfy|hub> <epoch> <from> <type> <text> [mid]: append to the inbox unless it is the twin of one already delivered, then wake
# for fresh events only (a reconnect replaying older history must not re-wake the triage watcher). 1 = dropped as a duplicate.
deliver() {
  local path=$1 t=$2 from=$3 type=$4 rest=$5 mid=${6:--} held=0 dup=1
  lock_take && held=1
  if ! twin_seen "$path" "$from" "$type" "$rest" "$mid" "$t"; then
    dup=0; echo "$t|$from|$type|$rest" >> "$INBOX"
    DELIVERED=$((DELIVERED + 1))
    if [ $((DELIVERED % 100)) -eq 0 ] && [ "$(wc -l < "$INBOX")" -gt 2000 ]; then
      tail -n 2000 "$INBOX" > "$INBOX.tmp" && mv "$INBOX.tmp" "$INBOX"
    fi
  fi
  [ "$held" = 1 ] && rmdir "$LOCKD" 2>/dev/null
  [ "$dup" = 0 ] || return 1
  case $type in
    # an ASK addressed `@other` is not ours to wake on; `@me ...` and an unaddressed broadcast are
    ASK) ask_for_me "$rest" && [ $(( $(date -u +%s) - ${t%.*} )) -le 600 ] && echo "MSG $type $from $rest" > "$WAKE";;
    CLAIM|FIRE) [ $(( $(date -u +%s) - ${t%.*} )) -le 600 ] && echo "MSG $type $from $rest" > "$WAKE";;
    ANSWER) [ $(( $(date -u +%s) - ${t%.*} )) -le 600 ] && late_answer "$from" "$rest" && echo "MSG $type $from $rest" > "$WAKE";; esac
  return 0
}
# hub_follow: the listener's second reader. Follows hub-inbox.log (the runner appends; a smaller file than our offset means it was
# trimmed, so start over: ids already delivered are skipped via .msg-hub-ids). hub-listen-alive tells the runner a listener reads
# the channel (its `cap` frame to the hub). Only whole lines are consumed.
hub_follow() {
  local f=$HIVE_STATE/hub-inbox.log ids=$HIVE_STATE/.msg-hub-ids off=0 size n tmp=$HIVE_STATE/.hub-chunk.$$ id t from type rest mid lf nowh
  trap 'rm -f "$tmp" "$tmp.c"' EXIT
  touch "$ids"
  while true; do
    touch "$HIVE_STATE/hub-listen-alive"
    size=0; [ -f "$f" ] && size=$(wc -c < "$f" 2>/dev/null | tr -d ' \r'); size=${size:-0}
    [ "$size" -lt "$off" ] && off=0
    if [ "$size" -gt "$off" ]; then
      tail -c +$((off + 1)) "$f" > "$tmp" 2>/dev/null
      n=$(wc -l < "$tmp" | tr -d ' \r')
      if [ "${n:-0}" -gt 0 ]; then
        head -n "$n" "$tmp" > "$tmp.c"
        off=$((off + $(wc -c < "$tmp.c" | tr -d ' \r')))
        nowh=$(date -u +%s)
        while IFS='|' read -r id t from type rest; do
          [ -n "$id" ] && [ -n "$from" ] && [ -n "$type" ] || continue
          case $t in ''|*[!0-9]*) continue;; esac
          # a listener (re)start reads the file from the top: what is older than the 3 h dedupe ledger is history, not news. It is
          # also what keeps a re-read of weeks of lines from pushing real recent CLAIM/USAGE lines out of the 2000-line inbox.
          [ $((nowh - t)) -gt 10800 ] && continue
          grep -qxF -- "$id" "$ids" && continue
          echo "$id" >> "$ids"
          [ "$(wc -l < "$ids")" -gt 3000 ] && { tail -n 2000 "$ids" > "$ids.tmp" && mv "$ids.tmp" "$ids"; }
          [ "$from" = "$HIVE_ACCOUNT" ] && continue
          strip_sends "$from" "$t" "$rest"
          lf=$(printf '%s' "$from" | tr '[:upper:]' '[:lower:]'); mid=${id#hv-"$lf"-}; [ "$mid" != "$id" ] || mid=-   # the hub id is hv-<sender>-<sender's id>
          deliver hub "$t" "$from" "$type" "$SENDS_REST" "$mid"
        done < "$tmp.c"
      fi
    fi
    sleep 1
  done
}
# win_secs <12h|30m|90s|2d|secs>: seconds, 43200 when unreadable
win_secs() { local n=${1%[smhd]}; case $n in ''|*[!0-9]*) echo 43200; return;; esac; case $1 in *m) echo $((n * 60));; *h) echo $((n * 3600));; *d) echo $((n * 86400));; *) echo "$n";; esac; }
# hub_blind: this machine once had a runner (hub-link exists) but it has not been connected for 10 min, AND the hub's last ack said legacy 0
# (every beacon goes hub-only), so beacons are not reaching it: the heartbeat's peer-silent alert holds off (a false FIRE) until the
# link is back. While legacy is above 0 every beacon is also on ntfy, and a dead runner must not switch the alarm off.
hub_blind() {
  local st="" at="" leg=""; [ -f "$HIVE_STATE/hub-link" ] || return 1
  { read -r leg; } 2>/dev/null < "$HIVE_STATE/.msg-hub-legacy"; [ "$leg" = 0 ] || return 1
  { read -r st at; } 2>/dev/null < "$HIVE_STATE/hub-link"
  case $at in ''|*[!0-9]*) return 0;; esac
  [ "$st" = up ] && [ $(( $(date -u +%s) - at )) -le 600 ] && return 1
  return 0
}
cmd=${1:-}; [ $# -gt 0 ] && shift
if [ "$SINGLE_ACCOUNT" = 1 ]; then case $cmd in claimed) exit 1;; listen|run|backfill) echo "hive-msg: single-account mode, no channel" >&2; exit 3;; *) exit 0;; esac; fi
case $cmd in
  init)
    if [ ! -f "$CONF" ]; then
      (umask 077; echo "HIVE_MSG_TOPIC=hive-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')" > "$CONF")
    fi
    load_conf
    echo "topic: $HIVE_MSG_TOPIC"
    echo "Share it out of band; never commit it. The other machine puts HIVE_MSG_TOPIC=<topic> in its $CONF.";;
  send)
    [ $# -ge 2 ] || { echo "usage: hive-msg.sh send <TYPE> <text...>" >&2; exit 2; }
    send "$@"; exit $?;;
  claim|release)   # issue number only: "#793" -> 793
    n=${1#\#}; case $n in ''|*[!0-9]*) echo "usage: hive-msg.sh $cmd <issue number>" >&2; exit 2;; esac
    if [ "$cmd" = claim ]; then send CLAIM "$n"; else send RELEASE "$n"; fi; exit $?;;
  listen)
    load_conf || { echo "hive-msg: no topic configured; run: bash $HIVE_DIR/hive-msg.sh init" >&2; exit 3; }
    LOCK=$HIVE_STATE/msg-listen.pid
    hive_pidlock "$LOCK" || { echo "hive-msg: listener already running (pid $(cat "$LOCK" 2>/dev/null)); not starting a second" >&2; exit 0; }
    hf=""
    trap 'exit 0' INT TERM; trap '[ -n "$hf" ] && kill "$hf" 2>/dev/null; hive_pidunlock "$LOCK"' EXIT
    hub_follow & hf=$!
    delay=5
    while true; do
      since=$(cat "$HIVE_STATE/.msg-last-id" 2>/dev/null); since=${since:-24h}
      began=$(date -u +%s)
      topic_url_conf "/json?since=$since" | curl -sN -m 0 -K - 2>/dev/null | {
        while IFS= read -r line; do
          rec=$(printf '%s' "$line" | jq -r 'select(.event=="message") | "\(.id)\t\(.time)\t\([.tags[]? | select(type == "string" and startswith("m-"))][0] // "m--" | .[2:])\t\(.message|gsub("[[:cntrl:]]";" ")|.[0:300])"' 2>/dev/null) || continue
          [ -n "$rec" ] || continue
          IFS=$'\t' read -r id t mid msg <<EOT
$rec
EOT
          echo "$id" > "$HIVE_STATE/.msg-last-id"
          from=${msg%% *}; rest=${msg#* }; type=${rest%% *}; rest=${rest#"$type"}; rest=${rest# }
          [ "$from" = "$HIVE_ACCOUNT" ] && continue
          strip_sends "$from" "$t" "$rest"; rest=$SENDS_REST
          deliver ntfy "$t" "$from" "$type" "$rest" "$mid"
        done
      }
      [ $(( $(date -u +%s) - began )) -gt 60 ] && delay=5
      sleep "$delay"; delay=$((delay*2)); [ "$delay" -gt 60 ] && delay=60
    done;;
  backfill)
    load_conf || { echo "hive-msg: no topic configured; nothing to backfill" >&2; exit 3; }
    got=$(topic_url_conf "/json?poll=1&since=12h" | curl -sf -m 15 -K - 2>/dev/null) || { echo "hive-msg: backfill poll failed" >&2; exit 1; }
    touch "$INBOX"; : > "$INBOX.new"; : > "$INBOX.cand"
    # candidates: "<path>|<sender id or ->|<epoch>|<from>|<TYPE>|<text>", the ntfy poll first, then the hub's log
    printf '%s\n' "$got" | jq -r --arg me "$HIVE_ACCOUNT" 'select(.event=="message") | (.message|gsub("[[:cntrl:]]";" ")|.[0:300]) as $m
      | ($m|split(" ")) as $w | select($w[0] != $me and ($w|length) >= 2)
      | "\(.time)|\([.tags[]? | select(type == "string" and startswith("m-"))][0] // "m--" | .[2:])|\($w[0])|\($w[1])|\($w[2:]|join(" "))"' 2>/dev/null |
      while IFS='|' read -r bt bm bf bty brest; do
        strip_sends "$bf" "$bt" "$brest"; echo "ntfy|$bm|$bt|$bf|$bty|$SENDS_REST" >> "$INBOX.cand"
      done
    # What other machines sent over the hub (hub-only beacons are not on ntfy), 12 h like the poll. Their ids go into the listener's
    # ledger (.msg-hub-ids) so the next listener start does not deliver them again.
    if [ -f "$HIVE_STATE/hub-inbox.log" ]; then
      ids=$HIVE_STATE/.msg-hub-ids; touch "$ids"; hmin=$(( $(date -u +%s) - 43200 ))
      while IFS='|' read -r hid ht hf_ hty hrest; do
        case $ht in ''|*[!0-9]*) continue;; esac
        [ "$hf_" = "$HIVE_ACCOUNT" ] && continue
        [ "$ht" -ge "$hmin" ] || continue
        echo "$hid" >> "$ids"
        hl=$(printf '%s' "$hf_" | tr '[:upper:]' '[:lower:]'); hm=${hid#hv-"$hl"-}; [ "$hm" != "$hid" ] || hm=-
        strip_sends "$hf_" "$ht" "$hrest"; echo "hub|$hm|$ht|$hf_|$hty|$SENDS_REST" >> "$INBOX.cand"
      done < "$HIVE_STATE/hub-inbox.log"
      awk '!s[$0]++' "$ids" | tail -n 2000 > "$ids.tmp" && mv "$ids.tmp" "$ids"
    fi
    # A candidate is new unless (1) it is the twin of an earlier candidate from the other path (same sender id, or no id on one side and
    # the same from|type|text within 300 s: the ntfy copy and the hub copy of one message count once), or (2) the inbox already holds a
    # copy: same from|type|text within 300 s (the hub's clock and ntfy's differ by seconds). Each inbox line and each candidate is
    # matched at most once, so two genuine identical sends both stay.
    awk -F'|' 'function ab(x) { return x < 0 ? -x : x }
      function txt(  t) { t = $0; sub(/^[^|]*\|[^|]*\|[^|]*\|[^|]*\|[^|]*\|/, "", t); return t }
      function itxt(  t) { t = $0; sub(/^[^|]*\|[^|]*\|[^|]*\|/, "", t); return t }
      FILENAME == ARGV[1] { k = $2 "|" $3 "|" itxt(); ic[k]++; its[k, ic[k]] = $1 + 0; iu[k, ic[k]] = 0; next }
      { p = $1; m = $2; tt = $3 + 0; k = $4 "|" $5 "|" txt(); hit = 0
        if (p == "hub") for (j = 1; j <= nt; j++) {
          if (tu[j] || tp[j] != "ntfy") continue
          if ((m != "-" && tm[j] != "-") ? (m == tm[j]) : (tk[j] == k && ab(tt - tts[j]) <= 300)) { tu[j] = 1; hit = 1; break }
        }
        if (hit) next
        for (j = 1; j <= ic[k]; j++) if (!iu[k, j] && ab(tt - its[k, j]) <= 300) { iu[k, j] = 1; hit = 1; break }
        if (!hit) print tt "|" $4 "|" $5 "|" txt()
        nt++; tp[nt] = p; tm[nt] = m; tk[nt] = k; tts[nt] = tt; tu[nt] = 0 }' "$INBOX" "$INBOX.cand" >> "$INBOX.new"
    rm -f "$INBOX.cand"
    # merge keeping the inbox time-ordered (claimed/heartbeat read it in file order); stable, so ties keep their order
    if [ -s "$INBOX.new" ]; then
      cat "$INBOX" "$INBOX.new" | sort -s -t'|' -k1,1n > "$INBOX.tmp" && mv "$INBOX.tmp" "$INBOX"
    fi
    rm -f "$INBOX.new"
    exit 0;;
  ping)   # [window, default 12h] passive: the topic returns at least one message in the window (any account's HELLO/USAGE counts). Sends nothing.
    load_conf || { echo "hive-msg: no topic configured" >&2; exit 3; }
    # the hub's machine channel counts too: a hub-only beacon leaves ntfy quiet (hub-inbox.log written within the window)
    hub_recent() { local m; m=$(hive_mtime "$HIVE_STATE/hub-inbox.log" 2>/dev/null) || return 1; [ $(( $(date -u +%s) - ${m:-0} )) -le "$(win_secs "${1:-12h}")" ]; }
    # the hub is the fallback only for a poll that worked and came back empty: a failed poll (auth, network, 5xx) means ntfy itself is broken,
    # which is exactly what the self-test's ping must report (the FIRE phone push goes over it)
    got=$(topic_url_conf "/json?poll=1&since=${1:-12h}" | curl -sf -m 15 -K - 2>/dev/null) || { echo "hive-msg: ping poll failed" >&2; exit 1; }
    printf '%s\n' "$got" | jq -e 'select(.event=="message")' >/dev/null 2>&1 || { hub_recent "${1:-}" && exit 0; echo "hive-msg: channel returned no message in ${1:-12h}" >&2; exit 1; }
    exit 0;;
  claimed)
    n=${1:?usage: hive-msg.sh claimed <n>}; n=${n#\#}
    [ -f "$INBOX" ] || exit 1
    awk -F'|' -v now="$(now)" -v n="$n" -v me="$HIVE_ACCOUNT" '
      { split($4, w, " "); if (w[1] != n || $2 == me) next
        if ($3 == "CLAIM") c[$2] = $1
        else if ($3 == "RELEASE") delete c[$2] }
      END { for (a in c) if (now - c[a] <= 86400) exit 0; exit 1 }' "$INBOX"
    exit $?;;
  hello)
    [ -z "${HIVE_MSG_NOSEND:-}" ] && hello_due && send HELLO "$HIVE_ACCOUNT"
    exit 0;;
  heartbeat)
    t=$(now)
    # HELLO only when nothing else went out for 60 min: any send proves this account is alive
    if [ -z "${HIVE_MSG_NOSEND:-}" ] && hello_due; then send HELLO "$HIVE_ACCOUNT"; fi
    ok=$(last_sent)
    for peer in $(hive_peers); do
      [ -f "$INBOX" ] || break
      # A peer whose USAGE has no real WEEKLY numbers (7d % "?", or the 7d reset 1970) has a broken status line: ask it to fix,
      # every 6h at most. r5=1970 alone is NOT broken: no 5h window has started yet (0% used); 21 of 25 ASKs in one day were that (#274).
      u=$(awk -F'|' -v p="$peer" '$2==p && $3=="USAGE" {l=$4} END {print l}' "$INBOX")
      read -r _ uw7 ur7 _ <<EOT
$u
EOT
      nl=$(hive_mtime "$HIVE_STATE/.msg-usage-nudge-$peer" || true); nl=${nl:-0}
      if [ -z "${HIVE_MSG_NOSEND:-}" ] && [ -n "$u" ] && { [ "$uw7" = "?%" ] || [ "$uw7" = "?" ] || [[ "$ur7" == 1970-01-01* ]]; } && [ $(( $(date -u +%s) - nl )) -gt 21600 ]; then
        send ASK "@$peer your USAGE reports no real numbers ($u). Point your Claude statusLine at tools/agents/statusline.sh with HIVE_ACCOUNT=$peer (Windows: the Git Bash command in tools/agents/windows/README.md), restart Claude, then reply ANSWER."
        _nr=$?; { [ $_nr = 0 ] || [ $_nr = 5 ]; } && touch "$HIVE_STATE/.msg-usage-nudge-$peer"   # 5: hub delivered, ntfy push failed
      fi
      # silent = no message of any type for 2 h (HELLO goes out only after an hour with no other send). Not while our own hub link is
      # down: hub-only beacons cannot reach us then, and a peer would look silent (hub_blind, issue #135)
      hub_blind && continue
      last=$(hive_peer_heard "$peer")
      [ "$last" -gt 0 ] || continue
      [ $(( t - last )) -gt 7200 ] || continue
      # our own sends work (one goes out at least hourly), so the network is up; not while we are quota-blocked
      [ $(( t - ok )) -lt 4200 ] || continue
      [ "$(cat "$HIVE_STATE/.msg-silent-$peer" 2>/dev/null)" != "$last" ] || continue
      line="MSG FIRE peer-silent $peer (last message $(iso "$last"))"
      echo "$line" > "$WAKE"; echo "$last" > "$HIVE_STATE/.msg-silent-$peer"; echo "$line"
    done
    exit 0;;
  run)
    load_conf || { echo "hive-msg: no topic configured; run: bash $HIVE_DIR/hive-msg.sh init" >&2; exit 3; }
    LOCK=$HIVE_STATE/msg-run.pid   # shared with windows/hive-supervise.sh msg
    hive_pidlock "$LOCK" || { echo "hive-msg: channel supervisor already running (pid $(cat "$LOCK" 2>/dev/null)); not starting a second" >&2; exit 0; }
    lp=""
    # the listener runs in its own process group (set -m) so stopping it also stops its curl | reader pipeline
    stop_listener() { [ -n "$lp" ] && kill -- -"$lp" 2>/dev/null; kill "$lp" 2>/dev/null; }
    trap 'stop_listener; exit 0' INT TERM
    trap 'stop_listener; hive_pidunlock "$LOCK"' EXIT
    while true; do
      if [ -z "$lp" ] || ! kill -0 "$lp" 2>/dev/null; then
        [ -n "$lp" ] && kill -- -"$lp" 2>/dev/null
        set -m; bash "$HIVE_DIR/hive-msg.sh" listen >> "$HIVE_STATE/msg-listen.log" 2>&1 & lp=$!; set +m
      fi
      bash "$HIVE_DIR/hive-msg.sh" heartbeat >> "$HIVE_STATE/msg-heartbeat.log" 2>&1 || true
      # the liveness signal hive-join.sh and hive-tm-check.sh read (windows/hive-supervise.sh msg writes the same file)
      write_status "listener pid $lp"
      sleep 60 & wait $!
    done;;
  status) write_status "${1:-}"; exit 0;;
  *) echo "usage: hive-msg.sh init|send <TYPE> <text>|claim <n>|release <n>|listen|backfill|claimed <n>|heartbeat|hello|run|status [line]" >&2; exit 2;;
esac
