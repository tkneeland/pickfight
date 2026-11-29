#!/bin/bash
# Who holds the triagemaster role (issue #185): the ONE rule, the scripts' copy. The hub's copy is hub/src/shared/tmliveness.ts;
# both pass tests/tm-liveness-vectors.json. Pure: facts on stdin, the verdict "<holder> <reason>" on stdout. Spec: hive.md
# "TM liveness". hive-env.sh's hive_tm_facts builds the facts; hive-succession.sh and hive-failover.sh read the verdict.
#
# Facts, one per line (unknown words are ignored; "-" = none):
#   now <epoch>
#   takeover <handle> <at> <until>           an unexpired #hive failover counts as a tick at <at>
#   acct <handle> <heard> <tick> <stop_until> <throttled 0|1>   the accounts that are in, queue order (best first)
# heard: newest channel message (any type); tick: newest tick; stop_until: 0 = not at a stop, else when its stop lifts.
# Reasons: takeover | leased | eligible | soonest-free | queue-head | none (see tmliveness.ts).
LEASE=${TM_LEASE_SECS:-1800} HEARD=${TM_HEARD_SECS:-4500}
awk -v lease="$LEASE" -v heardmax="$HEARD" '
  $1 == "now" { now = $2 + 0 }
  $1 == "takeover" { toh = $2; toat = $3 + 0; tou = $4 + 0 }
  $1 == "acct" { n++; h[n] = $2; hd[n] = ($3 == "-" ? "" : $3 + 0); tk[n] = ($4 == "-" ? "" : $4 + 0); st[n] = $5 + 0; th[n] = $6 + 0 }
  function tickof(i,   t) {
    t = tk[i]
    if (tov && tolower(h[i]) == tolower(toh) && (t == "" || toat > t)) t = toat
    return t
  }
  function eligible(i,   t, x) {
    t = tickof(i); x = hd[i]
    if (t != "" && (x == "" || t > x)) x = t
    return x != "" && now - x <= heardmax && st[i] == 0 && th[i] == 0
  }
  function leased(i,   t) { t = tickof(i); return eligible(i) && t != "" && now - t <= lease }
  END {
    tov = (toh != "" && tou > now)
    if (tov) for (i = 1; i <= n; i++) if (tolower(h[i]) == tolower(toh) && leased(i)) { print h[i], "takeover"; exit }
    for (i = 1; i <= n; i++) if (leased(i)) { print h[i], "leased"; exit }
    for (i = 1; i <= n; i++) if (eligible(i)) { print h[i], "eligible"; exit }
    b = 0; for (i = 1; i <= n; i++) if (st[i] > 0 && (!b || st[i] < st[b])) b = i
    if (b) { print h[b], "soonest-free"; exit }
    if (n) { print h[1], "queue-head"; exit }
    print "-", "none"
  }'
