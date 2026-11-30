#!/bin/bash
# Refreshes $HIVE_STATE/ready-stack.txt, the stack-wide ready-ticket count behind the pace governor's floor of one worker (issues
# #184, #216). Independent of any status line: run by hive-status-refresh.sh, by the beacon tick (hive-beacon.sh, background) and by
# `hive-pace.sh need` when the file is stale, so a headless-only machine still sees its ready work.
# Bounded GitHub use (zero tokens): hive-stack.sh ready walks every stacked repo, so at most once per READY_REFRESH_TTL_SECS (default
# 600) after a good write, and at most once per READY_REFRESH_TRY_SECS (default 300) after any attempt, good or failed
# ($HIVE_STATE/ready-stack.txt.try). The file's first line is "<epoch> <total>", then "<repo> <n>". A failed read never writes a 0
# over good data. HIVE_DRY_RUN=1 or HIVE_READY_REFRESH=0: no-op. Always exits 0.
. "$(dirname "$0")/hive-env.sh" || exit 0
[ -z "${HIVE_DRY_RUN:-}" ] && [ "${HIVE_READY_REFRESH:-1}" != 0 ] || exit 0
rsf=$HIVE_STATE/ready-stack.txt; t=$(date +%s); rse=0; rtry=0
{ read -r rse _; } 2>/dev/null < "$rsf"; case $rse in ''|*[!0-9]*) rse=0;; esac
{ read -r rtry; } 2>/dev/null < "$rsf.try"; case $rtry in ''|*[!0-9]*) rtry=0;; esac
[ $(( t - rse )) -ge "${READY_REFRESH_TTL_SECS:-600}" ] && [ $(( t - rtry )) -ge "${READY_REFRESH_TRY_SECS:-300}" ] || exit 0
echo "$t" > "$rsf.try"
rs=$(bash "$HIVE_DIR/hive-stack.sh" ready 2>/dev/null </dev/null); rt=0; rbad=0
while read -r _r rn; do case $rn in ''|'?') [ -n "$_r" ] && rbad=1;; *[!0-9]*) ;; *) rt=$((rt + rn));; esac; done <<EOT
$rs
EOT
if [ -n "$rs" ] && { [ "$rt" -gt 0 ] || [ "$rbad" = 0 ]; }; then
  { echo "$(date +%s) $rt"; echo "$rs"; } > "$rsf.tmp.$$" && mv "$rsf.tmp.$$" "$rsf"
fi
exit 0
