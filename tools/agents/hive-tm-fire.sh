#!/bin/bash
# Coverage-gap FIRE (issue #122, grill round 1 decision 3): runs hive-tm-check.sh --quiet (zero tokens, pure shell) and turns
# any FAIL line (a stacked repo with no automerger, the TM session down, main red, ...) into a FIRE: a hive-msg.sh FIRE, which
# is both the hub chat feed and the ntfy push (a FIRE goes to both; WARN lines stay out of it), plus an outbox FIRE for the
# main terminal. Run by hive-beacon.sh on every tick, so a FAIL surfaces within one beacon interval (5 min).
# Deduped: the FAIL set is kept in $HIVE_STATE/.tm-fire-last. An identical set is not posted again; a changed set posts once
# more; a clean run deletes the file, so a failure that clears and then recurs fires again. A send that fails keeps the old
# state (a lost line retries next tick). Only the triagemaster runs it (one account, one FIRE). Always exits 0.
. "$(dirname "$0")/hive-env.sh" || exit 0
hive_is_triagemaster || exit 0
last=$HIVE_STATE/.tm-fire-last
out=$(bash "$HIVE_DIR/hive-tm-check.sh" --quiet 2>/dev/null) || true
fails=$(printf '%s\n' "$out" | tr -d '\r' | grep '^FAIL ' | sort)
if [ -z "$fails" ]; then rm -f "$last"; exit 0; fi
[ "$(tr -d '\r' < "$last" 2>/dev/null)" = "$fails" ] && exit 0
# one line: "tm-check FAIL (n): <text>; <text>", cut to fit an ntfy message (~250 chars with the prefix and send count)
n=$(printf '%s\n' "$fails" | grep -c .)
text=$(printf '%s\n' "$fails" | sed 's/^FAIL //' | tr '\n' ';' | sed 's/;$//; s/;/; /g')
msg="tm-check FAIL ($n): $text"
[ ${#msg} -gt 200 ] && msg="${msg:0:197}..."
bash "$HIVE_DIR/hive-msg.sh" send FIRE "$msg" >/dev/null 2>>"$HIVE_STATE/beacon.log"; send_rc=$?
# exit 5 = the hub delivered it and the ntfy half failed (429 backoff, network): the FIRE is sent, only the phone push is pending. Treating
# it as a failure would resend the same FIRE to every peer on every tick.
if [ "$send_rc" = 0 ] || [ "$send_rc" = 5 ]; then
  [ "$send_rc" = 5 ] && echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) tm-fire: FIRE delivered over the hub; phone push (ntfy) pending" >> "$HIVE_STATE/beacon.log"
  hive_outbox FIRE "$msg"
  printf '%s\n' "$fails" > "$last"
else
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) tm-fire: FIRE not sent, will retry next tick" >> "$HIVE_STATE/beacon.log"
fi
exit 0
