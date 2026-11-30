#!/bin/bash
# Self-throttle governor (issue #179), zero tokens: samples this machine's load, heat and memory and writes or removes
# $HIVE_ACCT_STATE/throttled (one line: the reason). That file is the whole contract: the pace floor (hive-pace.sh, #184) stops starting
# workers, hive_worker_target goes to 0, and the TM tick (hive-tm-tick.sh, #185) hands the role over. Running workers finish.
#   hive-throttle.sh [tick]   sample once and update the file (the beacon tick runs this, hive-beacon.sh); prints the reason or nothing
#   hive-throttle.sh status   "thr=0" or "thr=1 why=<reason with commas>", for a look by hand
#   hive-throttle.sh crash <kind>   a supervised daemon is about to be restarted (hive-supervise.sh): records it, prints the seconds to
#                             wait first (0 normally; exponential once it restarted more than K times in M minutes), logs the backoff
# Signals (one `sysctl` call on macOS, builtin reads of /proc and /sys on Linux; pmset only on macOS):
#   load  5-minute load average per core >= THROTTLE_LOAD_PER_CORE (default 2.0)       macOS vm.loadavg + hw.ncpu | /proc/loadavg
#   heat  macOS CPU_Speed_Limit (pmset -g therm) < THROTTLE_CPU_SPEED_MIN (default 80) | Linux hottest thermal zone >= THROTTLE_TEMP_C (90)
#   mem   free memory % < THROTTLE_MEM_FREE_PCT (default 10)                           macOS kern.memorystatus_level | MemAvailable
# Hysteresis: throttle on at the first bad sample; off only after THROTTLE_CLEAR_MINS (default 15) of healthy samples in a row
# ($HIVE_ACCT_STATE/.throttle-healthy holds the epoch the healthy streak began). Past THROTTLE_PING_MINS (default 60) of throttling, one
# INFO goes to the channel (once per episode). Crash loop: more than CRASH_MAX_RESTARTS (K, default 5) restarts of one daemon in
# CRASH_WINDOW_MINS (M, default 10) waits CRASH_BACKOFF_SECS (default 60) x 2^(over K - 1), at most CRASH_BACKOFF_MAX_SECS (1800).
# Settings come from the environment or hive.conf. Tests: HIVE_THR_STUB=1 reads only HIVE_THR_LOAD5 (e.g. 3.5), HIVE_THR_NCPU,
# HIVE_THR_SPEED, HIVE_THR_TEMP_C, HIVE_THR_MEMFREE (unset = healthy); HIVE_NOW overrides now.
_s=$0; case $_s in */*) _s=${_s%/*}; [ -n "$_s" ] || _s=/;; *) _s=.;; esac
# HIVE_THROTTLE_LIB=1: sourced by hive-beacon.sh in a subshell (hive-env.sh already loaded): functions only (fork budget, issue #338)
[ -n "${HIVE_THROTTLE_LIB:-}" ] || . "$_s/hive-env.sh" || exit 1
: "${THROTTLE_LOAD_PER_CORE:=2.0}" "${THROTTLE_CPU_SPEED_MIN:=80}" "${THROTTLE_TEMP_C:=90}" "${THROTTLE_MEM_FREE_PCT:=10}"
: "${THROTTLE_CLEAR_MINS:=15}" "${THROTTLE_PING_MINS:=60}"
: "${CRASH_MAX_RESTARTS:=5}" "${CRASH_WINDOW_MINS:=10}" "${CRASH_BACKOFF_SECS:=60}" "${CRASH_BACKOFF_MAX_SECS:=1800}"
THR=$HIVE_ACCT_STATE/throttled; THR_OK=$HIVE_ACCT_STATE/.throttle-healthy; THR_LOG=$HIVE_ACCT_STATE/throttle.log
isint() { case $1 in ''|*[!0-9]*) return 1;; esac; return 0; }
# h100 <decimal>: sets H to the value x 100 as an integer (no subshell); junk becomes 0
h100() { local v=${1:-0} f=""; case $v in *[!0-9.]*|'') H=0; return;; esac
  case $v in *.*) f=${v#*.}; v=${v%%.*};; esac; f=${f}00; f=${f%${f#??}}; v=${v:-0}; H=$(( 10#$v * 100 + 10#$f )); }
thr_log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >> "$THR_LOG" 2>/dev/null; }

# sample: sets bad (a space-separated list of "signal=reading" for every signal over its threshold; empty = healthy)
sample() {
  local load5="" ncpu=1 speed="" temp="" memfree="" out l k v t tot avail z
  bad=""
  if [ -n "${HIVE_THR_STUB:-}" ]; then
    load5=${HIVE_THR_LOAD5:-}; ncpu=${HIVE_THR_NCPU:-1}; speed=${HIVE_THR_SPEED:-}; temp=${HIVE_THR_TEMP_C:-}; memfree=${HIVE_THR_MEMFREE:-}
  elif [ -r /proc/loadavg ]; then
    read -r _ load5 _ < /proc/loadavg
    ncpu=0; while IFS= read -r l; do case $l in processor*) ncpu=$((ncpu + 1));; esac; done < /proc/cpuinfo 2>/dev/null
    tot=""; avail=""
    while read -r k v _; do case $k in MemTotal:) tot=$v;; MemAvailable:) avail=$v;; esac; done < /proc/meminfo 2>/dev/null
    isint "$tot" && isint "$avail" && [ "$tot" -gt 0 ] && memfree=$(( avail * 100 / tot ))
    t=0; for z in /sys/class/thermal/thermal_zone*/temp; do [ -r "$z" ] || continue
      read -r v < "$z" 2>/dev/null; isint "$v" && [ "$v" -gt "$t" ] && t=$v; done
    [ "$t" -gt 0 ] && temp=$(( t / 1000 ))
  else   # macOS: one sysctl for the three numbers, one pmset for the thermal speed limit
    out=$(sysctl -n vm.loadavg hw.ncpu kern.memorystatus_level 2>/dev/null)
    { read -r l; read -r ncpu; read -r memfree; } <<EOT
$out
EOT
    l=${l#\{ }; l=${l% \}}; set -- $l; load5=${2:-}
    out=$(pmset -g therm 2>/dev/null)
    while IFS= read -r l; do case $l in *CPU_Speed_Limit*=*) speed=${l##*=}; speed=${speed//[!0-9]/};; esac; done <<EOT
$out
EOT
  fi
  isint "$ncpu" && [ "$ncpu" -ge 1 ] || ncpu=1
  if [ -n "$load5" ]; then h100 "$load5"; local lv=$H; h100 "$THROTTLE_LOAD_PER_CORE"
    [ "$lv" -ge $(( H * ncpu )) ] && bad="$bad load=$load5/${ncpu}cpu"; fi
  isint "$speed" && [ "$speed" -lt "$THROTTLE_CPU_SPEED_MIN" ] && bad="$bad heat=cpu-limit-$speed%"
  isint "$temp" && [ "$temp" -ge "$THROTTLE_TEMP_C" ] && bad="$bad heat=${temp}C"
  isint "$memfree" && [ "$memfree" -lt "$THROTTLE_MEM_FREE_PCT" ] && bad="$bad mem=${memfree}%free"
  bad=${bad# }
  return 0
}

cmd_tick() {
  local t=${HIVE_NOW:-$(date -u +%s)} since=0 hs=0 cur="" mins
  sample
  if [ -n "$bad" ]; then
    rm -f "$THR_OK"
    [ -f "$THR" ] && { read -r cur < "$THR"; }
    if [ "$cur" != "$bad" ]; then
      [ -f "$THR" ] || rm -f "$HIVE_ACCT_STATE/.throttle-pinged"
      echo "$bad" > "$THR.tmp" && mv -f "$THR.tmp" "$THR"; thr_log "throttle on: $bad"
    fi
    # owner ping only when it lasts: the file's own mtime would move on a reason change, so the start epoch is kept apart
    [ -f "$HIVE_ACCT_STATE/.throttle-since" ] || echo "$t" > "$HIVE_ACCT_STATE/.throttle-since"
    read -r since < "$HIVE_ACCT_STATE/.throttle-since"; isint "$since" || since=$t
    mins=$(( (t - since) / 60 ))
    if [ "$mins" -ge "$THROTTLE_PING_MINS" ] && [ ! -f "$HIVE_ACCT_STATE/.throttle-pinged" ] && [ -f "$HIVE_STATE/msg.conf" ]; then
      : > "$HIVE_ACCT_STATE/.throttle-pinged"
      bash "$HIVE_DIR/hive-msg.sh" send INFO "$HIVE_ACCOUNT throttled for ${mins}m: $bad" >/dev/null 2>&1 || true
    fi
    echo "$bad"; return 0
  fi
  [ -f "$THR" ] || { rm -f "$THR_OK" "$HIVE_ACCT_STATE/.throttle-since" "$HIVE_ACCT_STATE/.throttle-pinged"; return 0; }
  [ -f "$THR_OK" ] && read -r hs < "$THR_OK"; isint "$hs" || hs=0
  if [ "$hs" -le 0 ]; then echo "$t" > "$THR_OK"; hs=$t; fi
  if [ $(( t - hs )) -ge $(( THROTTLE_CLEAR_MINS * 60 )) ]; then
    rm -f "$THR" "$THR_OK" "$HIVE_ACCT_STATE/.throttle-since" "$HIVE_ACCT_STATE/.throttle-pinged"; thr_log "throttle off: healthy for ${THROTTLE_CLEAR_MINS}m"
    return 0
  fi
  read -r cur < "$THR"; echo "$cur"; return 0
}

# crash <kind>: records a restart, prints the backoff in seconds
cmd_crash() {
  local kind=${1:-daemon} f t n=0 e keep="" over d i
  t=${HIVE_NOW:-$(date -u +%s)}; f=$HIVE_STATE/.restarts-$kind
  isint "$CRASH_MAX_RESTARTS" || CRASH_MAX_RESTARTS=5
  if [ -r "$f" ]; then while read -r e; do isint "$e" && [ $(( t - e )) -lt $(( CRASH_WINDOW_MINS * 60 )) ] && { keep="$keep$e
"; n=$((n + 1)); }; done < "$f"; fi
  printf '%s%s\n' "$keep" "$t" > "$f"; n=$((n + 1))
  if [ "$n" -le "$CRASH_MAX_RESTARTS" ]; then echo 0; return 0; fi
  over=$(( n - CRASH_MAX_RESTARTS )); d=$CRASH_BACKOFF_SECS; i=1
  while [ "$i" -lt "$over" ] && [ "$d" -lt "$CRASH_BACKOFF_MAX_SECS" ]; do d=$(( d * 2 )); i=$((i + 1)); done
  [ "$d" -gt "$CRASH_BACKOFF_MAX_SECS" ] && d=$CRASH_BACKOFF_MAX_SECS
  thr_log "crash-loop: $kind restarted $n times in ${CRASH_WINDOW_MINS}m; backing off ${d}s"
  echo "$d"
}

cmd_status() { local r=""; if [ -f "$THR" ]; then read -r r < "$THR"; echo "thr=1 why=${r// /,}"; else echo "thr=0"; fi; }

[ -n "${HIVE_THROTTLE_LIB:-}" ] && return 0 2>/dev/null
case ${1:-tick} in
  tick) cmd_tick;; status) cmd_status;; crash) shift; cmd_crash "$@";;
  *) echo "usage: hive-throttle.sh [tick|status|crash <kind>]" >&2; exit 2;;
esac
