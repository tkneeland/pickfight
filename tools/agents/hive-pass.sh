#!/bin/bash
# Headless TM pass bookkeeping (issues #215, #227), shared by hive-at-headless.sh and windows/hive-keepalive.ps1 so both write the
# records hive_tm_crashloop and hive-selftest.sh read. State: $HIVE_STATE/.tm-pass-start (epoch of the last pass start) and
# $HIVE_STATE/.tm-pass-short (consecutive passes that ended by themselves in under TM_SHORT_PASS_SECS).
#   hive-pass.sh start                        a pass starts now
#   hive-pass.sh alive                        the running pass reached TM_SHORT_PASS_SECS: it is a working session, reset the count
#   hive-pass.sh done                         the session itself says this pass worked (the session prompt ends every pass with it)
#   hive-pass.sh end <start epoch> [why] [log]  the pass ended; <why> non-empty (and not "-") = the wrapper ended it (cap / rules change, not a crash).
#                                             Counts a short pass, logs it to [log], prints the seconds to wait before the next pass.
# A short pass is a crash only when the session left no sign it worked: no `done` and no hive-tm-state.sh note during the pass
# (2026-12-02: a healthy idle pass, "nothing to do", ends in under 60 s; three in a row dropped a working machine's TM lease). A
# claude that exits at once, or whose every hive script is refused (no permissions in the headless run), can do neither.
. "$(dirname "$0")/hive-env.sh" || exit 1
case "${1:-}" in
  start) date +%s > "$HIVE_STATE/.tm-pass-start"; rm -f "$HIVE_STATE/.tm-pass-done" ;;
  done) date +%s > "$HIVE_STATE/.tm-pass-done" ;;
  alive) echo 0 > "$HIVE_STATE/.tm-pass-short" ;;
  end)
    n=0; d=0; why=${3:-}; [ "$why" = - ] && why=""; L=${4:-/dev/null}
    worked=0
    for f in .tm-pass-done tm-note.json; do
      m=$(hive_mtime "$HIVE_STATE/$f" 2>/dev/null) && [ -n "$m" ] && [ "$m" -ge "${2:-0}" ] && worked=1
    done
    if [ $(( $(date +%s) - ${2:-0} )) -lt "$TM_SHORT_PASS_SECS" ] && [ -z "$why" ] && [ "$worked" = 0 ]; then
      { read -r n; } 2>/dev/null < "$HIVE_STATE/.tm-pass-short"; n=${n//[!0-9]/}; n=$(( ${n:-0} + 1 ))
      echo "$n" > "$HIVE_STATE/.tm-pass-short"
      d=$(bash "$HIVE_DIR/hive-throttle.sh" crash headless 2>/dev/null); d=${d//[!0-9]/}
      echo "$(date '+%m-%d %I:%M %p') short pass #$n (under ${TM_SHORT_PASS_SECS}s): claude is exiting at once$([ "${d:-0}" -gt 0 ] && echo "; backing off ${d}s")" >> "$L"
      [ "$n" -ge "$TM_SHORT_PASS_MAX" ] && echo "$(date '+%m-%d %I:%M %p') crash loop: $n short passes in a row; no TM tick until a pass runs ${TM_SHORT_PASS_SECS}s" >> "$L"
    else echo 0 > "$HIVE_STATE/.tm-pass-short"; fi
    echo "${d:-0}" ;;
  *) echo "usage: hive-pass.sh start | alive | done | end <start epoch> [why] [log]" >&2; exit 2 ;;
esac
