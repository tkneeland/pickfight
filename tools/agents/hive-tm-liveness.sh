#!/bin/bash
# Who holds the triagemaster role (issue #185): the ONE rule, the scripts' copy. The hub's copy is hub/src/shared/tmliveness.ts;
# both pass tests/tm-liveness-vectors.json. Pure: facts on stdin, the verdict "<holder> <reason>" on stdout. Spec: hive.md
# "TM liveness". hive-env.sh's hive_tm_facts builds the facts; hive-succession.sh and hive-failover.sh read the verdict.
#
# Facts, one per line (unknown words are ignored; "-" = none):
#   now <epoch>
#   takeover <handle> <at> <until>           an unexpired #hive failover counts as a tick at <at>
#   incumbent <handle>                       (#214) only from a machine whose hub relay went stale: the previous holder, kept while it is
#                                            eligible against a LOWER-ranked leased or eligible pick, because a stale relay cannot refresh its lease
#   acct <handle> <heard> <tick> <stop_until> <throttled 0|1> [<repo_access 0|1>]   the accounts that are in, queue order (best first)
#                                            (#242) repo_access 0 (its beacon says it cannot read the studio repo or push to a stacked repo) = not
#                                            eligible; 1 or absent (an old install, no fact) = eligible
# heard: newest channel message (any type); tick: newest tick; stop_until: 0 = not at a stop, else when its stop lifts.
# Reasons: takeover | leased | eligible | incumbent | soonest-free | queue-head | none (see tmliveness.ts).
LEASE=${TM_LEASE_SECS:-1800} HEARD=${TM_HEARD_SECS:-4500}
awk -v lease="$LEASE" -v heardmax="$HEARD" '
  $1 == "now" { now = $2 + 0 }
  $1 == "takeover" { toh = $2; toat = $3 + 0; tou = $4 + 0 }
  $1 == "incumbent" { inc = $2 }
  $1 == "acct" { n++; h[n] = $2; hd[n] = ($3 == "-" ? "" : $3 + 0); tk[n] = ($4 == "-" ? "" : $4 + 0); st[n] = $5 + 0; th[n] = $6 + 0; na[n] = ($7 == "0") }
  function tickof(i,   t) {
    t = tk[i]
    if (tov && tolower(h[i]) == tolower(toh) && (t == "" || toat > t)) t = toat
    return t
  }
  function eligible(i,   t, x) {
    t = tickof(i); x = hd[i]
    if (t != "" && (x == "" || t > x)) x = t
    return x != "" && now - x <= heardmax && st[i] == 0 && th[i] == 0 && !na[i]
  }
  function leased(i,   t) { t = tickof(i); return eligible(i) && t != "" && now - t <= lease }
  function out(i, r) { print h[i], r; exit }
  END {
    tov = (toh != "" && tou > now)
    if (tov) for (i = 1; i <= n; i++) if (tolower(h[i]) == tolower(toh) && leased(i)) out(i, "takeover")
    for (i = 1; i <= n; i++) if (leased(i)) { pi = i; pr = "leased"; break }
    if (!pi) for (i = 1; i <= n; i++) if (eligible(i)) { pi = i; pr = "eligible"; break }
    if (pi) {
      # (#214) the incumbent ranks above the pick and is eligible: a stale relay hides its lease, so it stays
      if (inc != "") for (i = 1; i < pi; i++) if (tolower(h[i]) == tolower(inc) && eligible(i)) out(i, "incumbent")
      out(pi, pr)
    }
    b = 0; for (i = 1; i <= n; i++) if (st[i] > 0 && (!b || st[i] < st[b])) b = i
    if (b) out(b, "soonest-free")
    if (n) out(1, "queue-head")
    print "-", "none"
  }'
