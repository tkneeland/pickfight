#!/bin/bash
# Offline tests for the pace governor (issue #274): hive-pace.sh states (AHEAD / ON_PACE / BEHIND at several points of the
# window, the weekly guard, a missing or stale snapshot), the zero-token pace log, window close, tuning bounds, the report
# table, the beacon fields, the false "no real numbers" ASK, and that nothing here can invoke claude.
# Scratch HIVE_STATE_DIR, curl and claude shims first on PATH, HIVE_NOW pins the clock. No network. macOS, Linux, Git Bash.
#   bash tools/agents/tests/pace-governor.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-pace-test.XXXXXX") || exit 1; trap 'rm -rf "$T"' EXIT
hive_fixture "$T" || exit 1
mkdir -p "$T/bin" "$T/state"
printf '#!/bin/bash\necho "claude $*" >> "%s/claude-calls.log"\nexit 0\n' "$T" > "$T/bin/claude"
cp "$T/bin/claude" "$T/bin/claude.exe"
cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
cfg=$(cat | tr '\n' ' '); echo "curl $* | $cfg" >> "$HIVE_TEST_LOG"
code=${HIVE_TEST_CODE:-200}; hdr=""; w=""
while [ $# -gt 0 ]; do case $1 in -D) hdr=$2; shift;; -w) w=$2; shift;; esac; shift; done
if [ -n "$hdr" ]; then
  { printf 'HTTP/1.1 %s X\r\n' "$code"; [ -n "${HIVE_TEST_RA:-}" ] && printf 'retry-after: %s\r\n' "$HIVE_TEST_RA"; printf '\r\n'; } > "$hdr"
fi
[ -n "$w" ] && printf '%s' "$code"
exit 0
STUB
printf '#!/bin/bash\nexit 0\n' > "$T/bin/gh"
chmod +x "$T/bin/claude" "$T/bin/claude.exe" "$T/bin/curl" "$T/bin/gh"
git init -q "$T/repo"
export HIVE_TEST_LOG=$T/state/curl.log PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state REPO_PATH=$T/repo HIVE_ACCOUNT=alice WATCH_PEERS=bob
S=$T/state; PACE="$AG/hive-pace.sh"; SNAP=$S/usage-snapshot.json
now=$(date -u +%s); export HIVE_NOW=$now
pass=0; fail=0
fmt_e() { ( . "$AG/hive-env.sh" && hive_fmt "$1" "$2" ); }
# set_mtime <file> <epoch>: exact mtime. hive-env.sh re-exports TZ from the account conf, so formatting through fmt_e and handing
# the stamp to `touch -t` (which reads it in THIS shell's TZ) shifts the age by the zone difference on a runner whose TZ differs.
# GNU touch takes an epoch (-d @N); BSD touch has no epoch form, so format with this shell's own TZ via hive_fmt (portable
# date), restoring the TZ that hive-env.sh overwrote.
if date --version >/dev/null 2>&1; then set_mtime() { touch -d "@${2%.*}" "$1"; }
else set_mtime() {
  local tz=${TZ-} had=${TZ+1} stamp
  stamp=$( . "$AG/hive-env.sh"; if [ -n "$had" ]; then TZ=$tz; else unset TZ; fi; hive_fmt "${2%.*}" +%Y%m%d%H%M.%S )
  touch -t "$stamp" "$1"
}; fi
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
# snap <used5> <secs left in the 5h window | 0 = none> <used7|?> <secs left in the week | 0 = none>; fresh unless a 5th arg (age s)
snap() {
  local r5=0 r7=0 u7=$3
  [ "$2" -gt 0 ] && r5=$((now + $2)); [ "$4" -gt 0 ] && r7=$((now + $4))
  [ "$u7" = "?" ] && u7=null
  printf '{"rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":%s},"seven_day":{"used_percentage":%s,"resets_at":%s}}}' "$1" "$r5" "$u7" "$r7" > "$SNAP"
  [ -n "${5:-}" ] && set_mtime "$SNAP" $((now - $5))
  return 0
}
st() { bash "$PACE" state; }
WK=604800; HALFWK=302400
# weekly fixture: used7 40 at half the week: under the weekly line but inside the 15-point weekly BEHIND margin, so only the 5h pace decides
W7="40 $HALFWK"

# 1 early in the window (10% elapsed, target 10): used 0 is on pace, 30 is ahead
snap 0 16200 $W7;  check "early 0% ON_PACE" "$(st)" ON_PACE
snap 20 16200 $W7; check "early 20% ON_PACE (edge)" "$(st)" ON_PACE
snap 21 16200 $W7; check "early 21% AHEAD" "$(st)" AHEAD
snap 30 16200 $W7; check "early 30% AHEAD" "$(st)" AHEAD
# 2 mid window (50% elapsed, target 50)
snap 20 9000 $W7;  check "mid 20% BEHIND" "$(st)" BEHIND
snap 39 9000 $W7;  check "mid 39% BEHIND" "$(st)" BEHIND
snap 40 9000 $W7;  check "mid 40% ON_PACE (edge)" "$(st)" ON_PACE
snap 50 9000 $W7;  check "mid 50% ON_PACE" "$(st)" ON_PACE
snap 60 9000 $W7;  check "mid 60% ON_PACE (edge)" "$(st)" ON_PACE
snap 61 9000 $W7;  check "mid 61% AHEAD" "$(st)" AHEAD
# 3 late in the window (90% elapsed, target 90)
snap 70 1800 $W7;  check "late 70% BEHIND" "$(st)" BEHIND
snap 85 1800 $W7;  check "late 85% ON_PACE" "$(st)" ON_PACE
snap 100 1800 $W7; check "late 100% ON_PACE" "$(st)" ON_PACE
# 4 no 5h window yet (r5 = 1970, 0% used, real weekly): BEHIND; so is a window that already ended
snap 0 0 $W7;      check "no window BEHIND" "$(st)" BEHIND
printf '{"rate_limits":{"five_hour":{"used_percentage":50,"resets_at":%s},"seven_day":{"used_percentage":20,"resets_at":%s}}}' $((now - 60)) $((now + HALFWK)) > "$SNAP"
check "ended window BEHIND" "$(st)" BEHIND
# 5 weekly guard wins: 5h says BEHIND, but the week is ahead (used7 > elapsed7 x 100 + 5)
snap 20 9000 55 $HALFWK; check "weekly 55 at 50% of the week: not ahead" "$(st)" BEHIND
snap 20 9000 56 $HALFWK; check "weekly 56 at 50% of the week: AHEAD wins over 5h BEHIND" "$(st)" AHEAD
snap 0 0 90 $HALFWK;     check "weekly AHEAD even with no 5h window" "$(st)" AHEAD
snap 20 9000 "?" 0;      check "weekly unknown: 5h pace only" "$(st)" BEHIND
snap 20 9000 90 0;       check "weekly reset unknown: pace not judged" "$(st)" BEHIND
# the weekly stop (100 - MIN_WEEKLY_REMAINING_FOR_TICKETS, the hub's) scales the on-pace line: stop 80 at half the week is 45
export MIN_WEEKLY_REMAINING_FOR_TICKETS=20
snap 20 9000 45 $HALFWK; check "stop 80: weekly 45 at 50% of the week: not ahead" "$(st)" BEHIND
snap 20 9000 46 $HALFWK; check "stop 80: weekly 46 at 50% of the week: AHEAD" "$(st)" AHEAD
snap 20 9000 80 $((2 * 86400)); check "stop 80: at the stop 2 days out: AHEAD" "$(st)" AHEAD
snap 20 9000 95 36000;   check "stop 80: in the reset grace window, line and stop ignored" "$(st)" BEHIND
snap 20 9000 100 36000;  check "100% in the reset grace window: AHEAD" "$(st)" AHEAD
export MIN_WEEKLY_REMAINING_FOR_TICKETS=100; snap 0 0 0 0; check "min-remaining 100: always AHEAD" "$(st)" AHEAD
unset MIN_WEEKLY_REMAINING_FOR_TICKETS
# 6 missing, unreadable or stale snapshot: ON_PACE, never a burst
rm -f "$SNAP";      check "missing snapshot UNKNOWN" "$(st)" UNKNOWN
echo "not json" > "$SNAP"; check "garbage snapshot UNKNOWN" "$(st)" UNKNOWN
echo "{\"model\":{\"display_name\":\"x\"}}" > "$SNAP"; check "snapshot without rate_limits UNKNOWN" "$(st)" UNKNOWN
printf '{"rate_limits":{"five_hour":{"resets_at":%s},"seven_day":{"used_percentage":99,"resets_at":%s}}}' $((now + 9000)) $((now + HALFWK)) > "$SNAP"; check "5h used unknown: weekly guard still AHEAD" "$(st)" AHEAD
snap 0 0 $W7 7200;  check "stale snapshot (2h, would be BEHIND) UNKNOWN" "$(st)" UNKNOWN
snap 0 0 $W7 600;   check "10 min old snapshot still counts" "$(st)" BEHIND
snap 0 0 $W7 0; set_mtime "$SNAP" $((now + 600)); check "future mtime is fresh" "$(st)" BEHIND
# 6b BURN (issue #31): the 7d reset within PACE_BURN_HOURS (24) and the week under pace by more than PACE_BURN_MARGIN (5)
H=3600
snap 90 9000 40 $((10 * H));  check "BURN: reset 10h away, used7 40 (5h would be AHEAD)" "$(st)" BURN
snap 20 9000 40 $((10 * H));  check "BURN: 5h BEHIND also reads BURN" "$(st)" BURN
snap 50 9000 40 $((10 * H));  check "BURN: 5h ON_PACE also reads BURN" "$(st)" BURN
snap 0 0 40 $((10 * H));      check "BURN: no 5h window yet" "$(st)" BURN
snap 90 9000 40 $((30 * H));  check "no BURN: reset 30h away (5h AHEAD stays)" "$(st)" AHEAD
snap 20 9000 40 $((30 * H));  check "no BURN: reset 30h away (5h BEHIND stays)" "$(st)" BEHIND
snap 90 9000 85 $((10 * H)); check "BURN: left 15 > 6 + 5" "$(st)" BURN
snap 90 9000 90 $((10 * H));  check "no BURN: week nearly used (left 10 < 6 + 5)" "$(st)" AHEAD
snap 90 9000 88 $((10 * H));  check "BURN edge: left 12 > 11" "$(st)" BURN
snap 90 9000 89 $((10 * H));  check "no BURN edge: left 11 is not > 6 + 5" "$(st)" AHEAD
snap 90 9000 40 $((24 * H));  check "BURN at exactly 24h" "$(st)" BURN
snap 90 9000 40 $((24 * H + 60)); check "no BURN just past 24h" "$(st)" AHEAD
snap 90 9000 40 0;            check "no BURN when the weekly reset is unknown" "$(st)" AHEAD
snap 90 9000 "?" $((10 * H)); check "no BURN when used7 is unknown" "$(st)" AHEAD
check "PACE_BURN_HOURS=8 turns it off at 10h" "$(snap 90 9000 40 $((10 * H)); PACE_BURN_HOURS=8 st)" AHEAD
check "PACE_BURN_MARGIN=70 turns it off" "$(snap 90 9000 40 $((10 * H)); PACE_BURN_MARGIN=70 st)" AHEAD
# max + 1, cap 4
snap 90 9000 40 $((10 * H))
check "max +1 during BURN" "$(bash "$PACE" max)" 4
check "max 2 -> 3 during BURN" "$(MAX_WORKERS=2 bash "$PACE" max)" 3
check "max 4 stays 4 during BURN (cap)" "$(MAX_WORKERS=4 bash "$PACE" max)" 4
check "max 6 is never lowered by BURN" "$(MAX_WORKERS=6 bash "$PACE" max)" 6
snap 90 9000 40 $((30 * H)); check "no +1 outside BURN" "$(bash "$PACE" max)" 3
snap 80 9000 40 $((10 * H))
check "hive_pace_now: BURN with the +1 max" "$( . "$AG/hive-env.sh"; hive_pace_now; echo "$p_state $p_max" )" "BURN 4"
check "worker target during BURN is the +1 max, not 0" "$( . "$AG/hive-env.sh"; hive_worker_target )" 4
check "explain shows BURN" "$(bash "$PACE" explain | cut -d' ' -f1)" BURN
# safeguards: the weekly floor and 100% still win; stale or missing data is never a burst
# (the weekly stop only binds outside the RESET_GRACE_HOURS, 24 here, so these widen the BURN window to 48h to reach it)
check "BURN window beyond the grace: reset 30h away reads BURN" "$(snap 90 9000 40 $((30 * H)); PACE_BURN_HOURS=48 st)" BURN
check "MIN_WEEKLY floor still forces AHEAD in BURN" "$(snap 90 9000 40 $((30 * H)); PACE_BURN_HOURS=48 MIN_WEEKLY_REMAINING_FOR_TICKETS=60 st)" AHEAD
check "...a floor not yet reached leaves BURN" "$(snap 90 9000 40 $((30 * H)); PACE_BURN_HOURS=48 MIN_WEEKLY_REMAINING_FOR_TICKETS=20 st)" BURN
check "MIN_WEEKLY_REMAINING 100 forces AHEAD in BURN" "$(snap 90 9000 0 $((30 * H)); PACE_BURN_HOURS=48 MIN_WEEKLY_REMAINING_FOR_TICKETS=100 st)" AHEAD
snap 90 9000 40 $((10 * H)) 7200; check "stale snapshot with BURN numbers: UNKNOWN" "$(st)" UNKNOWN
rm -f "$SNAP"; check "missing snapshot: UNKNOWN not BURN" "$(st)" UNKNOWN
# BURN windows are logged and tune ignores them
rm -f "$S"/pace-*.csv "$S/.pace-window" "$S/pace-tuning.conf"
ws=$((now - 3600)); we=$((ws + 18000))
tickb() { HIVE_NOW=$1 bash "$PACE" log 0 0; }
snap 90 9000 40 $((10 * H)); tickb $((ws + 600))
check "log row records BURN" "$(sed -n 2p "$S/pace-log.csv" | cut -d, -f7)" BURN
close_win() { ( HIVE_PACE_LIB=1; HIVE_NOW=$now; . "$PACE" >/dev/null 2>&1; PWIN=$S/pace-windows.csv PLOG=$S/pace-log.csv; close_window "$@" ); }
close_win "$ws" "$we" 10 3
check "window with BURN gets a 7th column" "$(tail -n 1 "$S/pace-windows.csv" | awk -F, '{print NF":"$7}')" "7:1"
{ echo "window_start,final_used5,minutes_to_100,idle_min_with_ready_work,margin,max_workers"; for r in 1000 2000 3000 4000; do echo "$r,100,100,0,10,3,1"; done; } > "$S/pace-windows.csv"
rm -f "$S/pace-tuning.conf"; bash "$PACE" tune >/dev/null
check "tune ignores BURN windows (4 early-hit rows, no change)" "$(sed -n 's/^# last change: //p' "$S/pace-tuning.conf")" none
rm -f "$S"/pace-*.csv "$S/.pace-window" "$S/pace-tuning.conf"
# 7 margin: PACE_MARGIN and the tuning override
snap 56 9000 $W7; check "margin 10 mid 56 ON_PACE" "$(st)" ON_PACE
check "AHEAD margin 5 mid 56 AHEAD" "$(PACE_MARGIN=5 st)" AHEAD
snap 40 9000 $W7; check "AHEAD margin does not move the BEHIND edge" "$(PACE_MARGIN=5 st)" ON_PACE
printf 'PACE_MARGIN=5\nMAX_WORKERS=2\n' > "$S/pace-tuning.conf"
snap 56 9000 $W7; check "pace-tuning.conf overrides margin" "$(st)" AHEAD; check "pace-tuning.conf overrides max" "$(bash "$PACE" max)" 2
rm -f "$S/pace-tuning.conf"
check "max defaults to 3" "$(bash "$PACE" max)" 3
check "max clamped to 6" "$(MAX_WORKERS=9 bash "$PACE" max)" 6
printf 'MAX_WORKERS=5\n' > "$S/pace-tuning.conf"
check "the tuner never exceeds the ceiling" "$(bash "$PACE" max)" 3
check "...a higher ceiling lets it through" "$(MAX_WORKERS=6 bash "$PACE" max)" 5
mkdir -p "$T/studio"; echo "* max_workers=2" > "$T/studio/account-limits.conf"
check "the account's hub max_workers is the ceiling over the tuner" "$(STUDIO_REPO=x/studio HIVE_STUDIO_CACHE=$T/studio bash "$PACE" max)" 2
rm -f "$S/pace-tuning.conf"
# 8 target for the status line
snap 34 10800 $W7; check "target 40" "$(bash "$PACE" target)" 40
snap 0 0 $W7;      check "target empty without a window" "$(bash "$PACE" target)" ""
rm -f "$SNAP";     check "target empty without a snapshot" "$(bash "$PACE" target)" ""

# 9 pace log: one row per tick, ready_tickets from the status cache, no duplicate within a minute, 60-day prune
rm -f "$S"/pace-*.csv "$S/.pace-window"; snap 34 10800 $W7
echo "agents 1/3 · ready me 4 / bob 2 · PRs 0" > "$S/status-cache.txt"
bash "$PACE" log 2
check "log header" "$(head -n 1 "$S/pace-log.csv")" "epoch,used5,elapsed5,used7,elapsed7,agents,pace_state,ready_tickets"
check "log row" "$(sed -n 2p "$S/pace-log.csv")" "$now,34,0.400,40,0.500,2,ON_PACE,4"
HIVE_NOW=$((now + 30)) bash "$PACE" log 2; check "no second row within a minute" "$(wc -l < "$S/pace-log.csv" | tr -d ' ')" 2
HIVE_NOW=$((now + 90)) bash "$PACE" log 0 7; check "second row after a minute" "$(wc -l < "$S/pace-log.csv" | tr -d ' ')" 3
check "explicit ready arg" "$(tail -n 1 "$S/pace-log.csv" | cut -d, -f8)" 7
echo "agents 0/2 · triage 0 · ready 9 · doing 0" > "$S/status-cache.txt"
HIVE_NOW=$((now + 200)) bash "$PACE" log 0; check "local-tracker cache ready" "$(tail -n 1 "$S/pace-log.csv" | cut -d, -f8)" 9
old=$((now - 61 * 86400)); keep=$((now - 59 * 86400))
{ head -n 1 "$S/pace-log.csv"; echo "$old,50,0.5,10,0.1,1,ON_PACE,0"; echo "$keep,50,0.5,10,0.1,1,ON_PACE,0"; tail -n +2 "$S/pace-log.csv"; } > "$S/x" && mv "$S/x" "$S/pace-log.csv"
HIVE_NOW=$((now + 400)) bash "$PACE" log 1
check "prune drops the 61-day row" "$(grep -c "^$old," "$S/pace-log.csv")" 0
check "prune keeps the 59-day row" "$(grep -c "^$keep," "$S/pace-log.csv")" 1
check "prune keeps the header" "$(head -n 1 "$S/pace-log.csv" | cut -d, -f1)" epoch
rm -f "$SNAP"; n=$(wc -l < "$S/pace-log.csv"); bash "$PACE" log 1; check "no snapshot: no row" "$(wc -l < "$S/pace-log.csv")" "$n"

# 10 window close: ticks through one window, then a new r5 closes it with one row and tunes
rm -f "$S"/pace-*.csv "$S/.pace-window" "$S/pace-tuning.conf"
ws=$((now - 3600)); we=$((ws + 18000))      # window A started an hour ago
tick() { # tick <epoch> <used5> <agents> <ready> [reset epoch]
  HIVE_NOW=$1; export HIVE_NOW
  printf '{"rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":%s},"seven_day":{"used_percentage":20,"resets_at":%s}}}' "$2" "${5:-$we}" "$((now + HALFWK))" > "$SNAP"
  set_mtime "$SNAP" "$1"
  bash "$PACE" log "$3" "$4" >/dev/null
}
tick $((ws + 60))   10 0 3     # idle with ready work: 5 min until the next row
tick $((ws + 360))  40 2 3
tick $((ws + 3600)) 70 2 3     # a long gap: the idle accounting is capped per row
tick $((ws + 7200)) 100 0 2    # hit 100 at minute 120; idle with ready work, but the gap to the next row counts at most 15 min
tick $((we - 120))  100 0 0
tick $((we + 100))  0 0 0 $((we + 18000))   # window B: closes A
check "one closed window" "$(wc -l < "$S/pace-windows.csv" | tr -d ' ')" 2
check "window header" "$(head -n 1 "$S/pace-windows.csv")" "window_start,final_used5,minutes_to_100,idle_min_with_ready_work,margin,max_workers"
check "window row" "$(sed -n 2p "$S/pace-windows.csv")" "$ws,100,120,20,10,3"
check "lastwin" "$(bash "$PACE" lastwin)" "100 20"
tick $((we + 200)) 5 1 0 $((we + 18002))   # same window (reset jitter): no second close
check "jitter does not close a window" "$(wc -l < "$S/pace-windows.csv" | tr -d ' ')" 2
# one closed window is too little history to tune (needs 3)
check "conf written after the first close" "$(grep -c MAX_WORKERS "$S/pace-tuning.conf" 2>/dev/null)" "1"
check "no change with 1 window" "$(grep -c '^# last change: none' "$S/pace-tuning.conf")" 1
export HIVE_NOW=$now

# 11 tuning: one knob per window, within bounds
winfile() { # winfile <rows...> of "start,final,min100,idle"
  { echo "window_start,final_used5,minutes_to_100,idle_min_with_ready_work,margin,max_workers"; for r in "$@"; do echo "$r,10,3"; done; } > "$S/pace-windows.csv"
}
tuned() { sed -n "s/^$1=//p" "$S/pace-tuning.conf"; }
rm -f "$S/pace-tuning.conf"
winfile 1000,100,200,0 2000,100,250,0 3000,100,260,0 4000,80,,0
bash "$PACE" tune >/dev/null
check "hit-early majority: max_workers 3 -> 2" "$(tuned MAX_WORKERS)" 2; check "margin untouched (one knob)" "$(tuned PACE_MARGIN)" 10
bash "$PACE" tune >/dev/null; check "same window: no second change" "$(tuned MAX_WORKERS)" 2
echo "5000,100,100,0,10,2" >> "$S/pace-windows.csv"; bash "$PACE" tune >/dev/null; check "next window: workers 2 -> 1" "$(tuned MAX_WORKERS)" 1
echo "6000,100,100,0,10,1" >> "$S/pace-windows.csv"; bash "$PACE" tune >/dev/null
check "workers at floor: margin 10 -> 5" "$(tuned PACE_MARGIN)" 5; check "workers stay 1" "$(tuned MAX_WORKERS)" 1
echo "7000,100,100,0,5,1" >> "$S/pace-windows.csv"; bash "$PACE" tune >/dev/null
check "both at the floor: margin stays 5" "$(tuned PACE_MARGIN)" 5; check "max_workers stays 1" "$(tuned MAX_WORKERS)" 1
# under-used majority with ready work idle: loosen
rm -f "$S/pace-tuning.conf"
winfile 1000,60,,40 2000,70,,30 3000,85,,20 4000,100,200,0
printf 'MAX_WORKERS=3\nPACE_MARGIN=10\n' > "$S/pace-tuning.conf"
bash "$PACE" tune >/dev/null; check "under-used at the ceiling (3): margin 10 -> 15, workers stay" "$(tuned PACE_MARGIN)/$(tuned MAX_WORKERS)" 15/3
printf 'MAX_WORKERS=3\nPACE_MARGIN=10\n' > "$S/pace-tuning.conf"; export MAX_WORKERS=4   # ceiling 4 from here
bash "$PACE" tune >/dev/null; check "under-used: max_workers 3 -> 4" "$(tuned MAX_WORKERS)" 4; check "margin untouched on loosen" "$(tuned PACE_MARGIN)" 10
echo "5000,60,,40,10,4" >> "$S/pace-windows.csv"; bash "$PACE" tune >/dev/null
check "workers at 4: margin 10 -> 15" "$(tuned PACE_MARGIN)" 15; check "workers cap 4" "$(tuned MAX_WORKERS)" 4
echo "6000,60,,40,15,4" >> "$S/pace-windows.csv"; bash "$PACE" tune >/dev/null; check "margin 15 -> 20" "$(tuned PACE_MARGIN)" 20
echo "7000,60,,40,20,4" >> "$S/pace-windows.csv"; bash "$PACE" tune >/dev/null; check "margin capped at 20" "$(tuned PACE_MARGIN)" 20
unset MAX_WORKERS
# under 90% but no ready work idle: not a reason to loosen; mixed history: no change
rm -f "$S/pace-tuning.conf"; winfile 1000,60,,0 2000,60,,0 3000,60,,0
bash "$PACE" tune >/dev/null; check "under-used but never idle with work: no change" "$(sed -n 's/^# last change: //p' "$S/pace-tuning.conf")" none
rm -f "$S/pace-tuning.conf"; winfile 1000,100,100,0 2000,60,,30 3000,95,,0 4000,60,,30
bash "$PACE" tune >/dev/null; check "mixed history: no change" "$(sed -n 's/^# last change: //p' "$S/pace-tuning.conf")" none
check "no change still records the window (no re-evaluation)" "$(tuned PACE_TUNED_WINDOW)" 4000

# 12 report from a sample inbox
rm -f "$S/pace-tuning.conf"
iso() { TZ=UTC fmt_e "$1" +%Y-%m-%dT%H:%M:%SZ; }
far=$(iso $((now + 86400)))
{ echo "$((now - 300))|alice|USAGE|34% 20% $far r5=$far agents=2 at=$(iso $((now - 300))) pace=BEHIND win5=97 idle=45"
  echo "$((now - 9000))|alice|USAGE|10% 20% $far r5=$far agents=2 at=$(iso $((now - 9000))) pace=AHEAD"
  echo "$((now - 7300))|bob|USAGE|80% 30% $far r5=$far agents=1 at=$(iso $((now - 7300))) pace=AHEAD win5=100 idle=0 claude_at=$(iso $((now - 100)))"
  echo "$((now - 60))|carol|USAGE|5% 10% $far r5=$far agents=0 at=$(iso $((now - 60)))"
  echo "$((now - 2700))|dave|USAGE|5% 10% $far r5=$far agents=0 at=$(iso $((now - 2700)))"
  echo "$((now - 4800))|erin|USAGE|5% 10% $far r5=$far agents=0 at=$(iso $((now - 4800)))"
  echo "$((now - 60))|carol|HELLO|carol"; } > "$S/msg-inbox.log"
rep=$(bash "$PACE" report)
check "report header" "$(echo "$rep" | head -n 1 | tr -s ' ')" "account 5h pace final5 idle_min beacon"
check "report alice (newest line wins)" "$(echo "$rep" | grep '^alice' | tr -s ' ')" "alice 34% BEHIND 97 45 5m old"
check "report bob" "$(echo "$rep" | grep '^bob' | tr -s ' ')" "bob 80% AHEAD 100 0 2h old STALE"
check "report carol (no pace fields yet)" "$(echo "$rep" | grep '^carol' | tr -s ' ')" "carol 5% - - - 1m old"
# issue #77: stale = the hourly resend gate + 15 min (75 min), not 30 min
check "report: 45-min-old beacon is not stale" "$(echo "$rep" | grep '^dave' | tr -s ' ')" "dave 5% - - - 45m old"
check "report: 80-min-old beacon (shown 1h) is stale" "$(echo "$rep" | grep '^erin' | tr -s ' ')" "erin 5% - - - 1h old STALE"
check "stale threshold defaults to resend + 15 min" "$(. "$AG/hive-env.sh" && echo "$BEACON_RESEND_SECS $BEACON_STALE_SECS")" "3600 4500"
check "report has one row per account" "$(echo "$rep" | wc -l | tr -d ' ')" 6

# 13 the beacon carries pace= and the last window; the log tick runs from it
rm -f "$S"/pace-*.csv "$S"/.usage-last-sent "$S"/.pace-window "$S/msg-inbox.log" "$S/curl.log"; : > "$S/curl.log"
echo "HIVE_MSG_TOPIC=hive-testtopic" > "$S/msg.conf"
snap 0 0 $W7; touch "$SNAP"
# the beacon also runs hive-tm-fire.sh (issue #122; real tm-check FAILs in this fixture and its FIRE would be a second curl): stub it out
printf '#!/bin/bash\nexit 0\n' > "$AG/hive-tm-fire.sh"
printf '#!/bin/bash\nexit 0\n' > "$AG/hive-selftest.sh"   # daily self-test (#134)
bash "$AG/hive-beacon.sh"
check "beacon sent" "$(grep -c "^curl .* -d " "$S/curl.log")" 1   # sends only (#185: the beacon's TM tick re-runs succession, whose usage backfill is a read)
check "beacon text has pace=BEHIND" "$(grep -c 'USAGE .* pace=BEHIND' "$S/curl.log")" 1
check "beacon without a closed window has no win5=" "$(grep -c 'win5=' "$S/curl.log")" 0
check "beacon tick logged a pace row" "$(grep -c "^$now," "$S/pace-log.csv")" 1
echo "100,97,120,45,10,3" >> "$S/pace-windows.csv"; rm -f "$S"/.usage-last-sent
HIVE_NOW=$((now + 700)) bash "$AG/hive-beacon.sh"
check "beacon carries the last window" "$(grep -c 'pace=.* win5=97 idle=45' "$S/curl.log")" 1
check "hive_beacon parses pace" "$(. "$AG/hive-env.sh"; echo "x|bob|USAGE|1% 2% $far r5=$far agents=0 at=$(iso $now) pace=AHEAD win5=9 idle=1" > "$S/msg-inbox.log"; HIVE_INBOX=$S/msg-inbox.log; hive_beacon bob; echo "$b_pace/$b_p5")" "AHEAD/1"

# 14 the false ASK: r5=1970 (no 5h window started yet) with a real weekly % never triggers the ASK; a missing weekly still does
rm -f "$S"/.msg-* "$S/msg-inbox.log"; : > "$S/curl.log"; unset HIVE_NOW

sent_ask() { grep -c " ASK " "$S/curl.log"; }
echo "$(date -u +%s)|bob|USAGE|0% 31% $far r5=1970-01-01T00:00:00Z agents=0 at=$(iso $now)" > "$S/msg-inbox.log"
bash "$AG/hive-msg.sh" heartbeat >/dev/null 2>&1; check "r5=1970 with a real weekly: no ASK" "$(sent_ask)" 0
check "r5=1970 with a real weekly: no nudge stamp" "$(ls "$S"/.msg-usage-nudge-* 2>/dev/null | wc -l | tr -d ' ')" 0
echo "$(date -u +%s)|bob|USAGE|0% ?% 1970-01-01T00:00:00Z r5=1970-01-01T00:00:00Z agents=0 at=$(iso $now)" > "$S/msg-inbox.log"
bash "$AG/hive-msg.sh" heartbeat >/dev/null 2>&1; check "weekly unknown (reset 1970): ASK" "$(sent_ask)" 1
rm -f "$S"/.msg-usage-nudge-* "$S"/.msg-last-sent* ; : > "$S/curl.log"
echo "$(date -u +%s)|bob|USAGE|5% ? $far r5=$far agents=0 at=$(iso $now)" > "$S/msg-inbox.log"
bash "$AG/hive-msg.sh" heartbeat >/dev/null 2>&1; check "weekly ? : ASK (bare ? too)" "$(sent_ask)" 1
rm -f "$S"/.msg-usage-nudge-* "$S"/.msg-last-sent*; : > "$S/curl.log"
echo "$(date -u +%s)|bob|USAGE|5% ?% $far r5=$far agents=0 at=$(iso $now)" > "$S/msg-inbox.log"
bash "$AG/hive-msg.sh" heartbeat >/dev/null 2>&1; check "weekly ?% : ASK" "$(sent_ask)" 1
rm -f "$S"/.msg-usage-nudge-*; : > "$S/curl.log"
echo "$(date -u +%s)|bob|USAGE|? 31% $far r5=$far agents=0 at=$(iso $now)" > "$S/msg-inbox.log"
bash "$AG/hive-msg.sh" heartbeat >/dev/null 2>&1; check "5h ? with a real weekly: no ASK" "$(sent_ask)" 0

# 14b issue #184: UNKNOWN, weekly BEHIND, the floor of one worker, the stack-wide ready count
DAY=86400
rdy() { printf '%s %s\nexample/project 1\nexample/other %s\n' "$now" "$1" "$(( $1 - 1 ))" > "$S/ready-stack.txt"; }   # ready-stack.txt: the stack-wide cache
noready() { rm -f "$S/ready-stack.txt"; echo "agents 0/3 · ready me 0 · PRs 0" > "$S/status-cache.txt"; }
rm -f "$S/throttled" "$S"/pace-*.csv "$S/.pace-window"
# bug 3, weekly BEHIND at any point of the week (Sam: 4% weekly, 4 days left, no workers)
snap 50 9000 4 $((4 * DAY)); rdy 2
check "Sam: 4% weekly with 4 days left, 5h on pace: BEHIND" "$(st)" BEHIND
check "Sam: no workers, ready work: start one" "$(bash "$PACE" need 0)" 1
check "Sam: BEHIND starts another up to the max" "$(bash "$PACE" need 2)" 1
check "Sam: at the max, no more" "$(bash "$PACE" need 3)" 0
snap 50 9000 35 $HALFWK; check "weekly 35 at half the week: 50-15 is not under, ON_PACE" "$(st)" ON_PACE
snap 50 9000 34 $HALFWK; check "weekly 34 at half the week: BEHIND" "$(st)" BEHIND
snap 50 9000 4 $((4 * DAY)) 
export MIN_WEEKLY_REMAINING_FOR_TICKETS=20
snap 50 9000 24 $HALFWK; check "stop 80: line is 40, margin 15: 24 is BEHIND" "$(st)" BEHIND
snap 50 9000 25 $HALFWK; check "stop 80: 25 at half the week: ON_PACE" "$(st)" ON_PACE
unset MIN_WEEKLY_REMAINING_FOR_TICKETS
snap 90 9000 4 $((4 * DAY)); check "a 5h AHEAD is not turned BEHIND by the weekly under-use" "$(st)" AHEAD
# bug 1, stale or missing data is UNKNOWN with its reason, floor of one, no burst
snap 0 0 40 $((10 * H)) $((3 * H)); rdy 2
check "stale 3h: UNKNOWN" "$(st)" UNKNOWN
check "stale 3h: statewin carries the reason" "$(bash "$PACE" statewin | head -n 1)" "UNKNOWN stale-3h"
check "stale 3h: explain says why" "$(bash "$PACE" explain | grep -c 'snapshot=stale-3h')" 1
snap 0 0 40 $((10 * H)) 1200;  check "20 min is fresh enough (limit 30)" "$(st)" BURN
snap 0 0 40 $((10 * H)) 2400;  check "40 min old: reason in minutes" "$(bash "$PACE" statewin | head -n 1 | sed 's/stale-4[01]m/stale-40m/')" "UNKNOWN stale-40m"
rm -f "$SNAP";                 check "missing: reason" "$(bash "$PACE" statewin | head -n 1)" "UNKNOWN missing"
echo "nope" > "$SNAP";         check "garbage: reason" "$(bash "$PACE" statewin | head -n 1)" "UNKNOWN unreadable"
echo '{"x":1}' > "$SNAP";      check "no rate limits: reason" "$(bash "$PACE" statewin | head -n 1)" "UNKNOWN no-data"
snap 0 0 40 $((10 * H)) $((3 * H))
check "UNKNOWN: no burst (max stays the max)" "$(bash "$PACE" max)" 3
check "UNKNOWN: floor 1 with ready work" "$(bash "$PACE" floor)" 1
check "UNKNOWN, 0 workers: start one" "$(bash "$PACE" need 0)" 1
check "UNKNOWN, 1 worker: no second" "$(bash "$PACE" need 1)" 0
check "UNKNOWN: hive_pace_now says UNKNOWN" "$( . "$AG/hive-env.sh"; hive_pace_now; echo "$p_state $p_floor" )" "UNKNOWN 1"
check "UNKNOWN: at-mode label" "$(bash "$AG/hive-at-mode.sh")" "AT·unknown"
snap 0 0 100 $((3 * DAY)) $((3 * H)); check "UNKNOWN with the last weekly at 100%: the hard stop still holds, floor 0" "$(bash "$PACE" floor)" 0
snap 0 0 40 $((10 * H)) $((3 * H)); noready
check "UNKNOWN with nothing ready anywhere: floor 0" "$(bash "$PACE" floor)" 0
# bugs 2 and 4, the TM machine over the weekly line with ready work keeps one worker (46% used at 37% of the week)
snap 50 9000 46 $(( WK * 63 / 100 )); rdy 12
check "TM machine: 46% at 37% of the week is AHEAD (weekly guard)" "$(st)" AHEAD
check "TM machine: floor 1" "$(bash "$PACE" floor)" 1
check "TM machine: 0 workers, start one" "$(bash "$PACE" need 0)" 1
check "TM machine: AHEAD only blocks workers beyond the first" "$(bash "$PACE" need 1)" 0
check "TM machine: hive_worker_target is 1, not 0" "$( . "$AG/hive-env.sh"; hive_worker_target 2>/dev/null )" 1
snap 50 9000 46 $(( WK * 63 / 100 )); noready
check "TM machine: nothing ready, no floor" "$(bash "$PACE" need 0)" 0
check "TM machine: nothing ready: the target stays 1 (capacity, so the TM sees the idle slot) but need is 0" "$( . "$AG/hive-env.sh"; hive_worker_target 2>/dev/null )" 1
rdy 12
touch "$S/throttled"; check "throttled machine (#179): no floor" "$(bash "$PACE" need 0)" 0
check "throttled machine: target 0" "$( . "$AG/hive-env.sh"; hive_worker_target 2>/dev/null )" 0
rm -f "$S/throttled"
snap 50 9000 90 $(( 3 * DAY )); check "weekly at the stop 3 days out: AHEAD" "$(st)" AHEAD
export MIN_WEEKLY_REMAINING_FOR_TICKETS=10
check "hard weekly stop (90 of 90): no floor" "$(bash "$PACE" need 0)" 0
check "hard weekly stop: target 0" "$( . "$AG/hive-env.sh"; hive_worker_target 2>/dev/null )" 0
unset MIN_WEEKLY_REMAINING_FOR_TICKETS
snap 50 9000 100 $(( 3 * DAY )); check "100% weekly: no floor" "$(bash "$PACE" floor)" 0
snap 50 9000 100 36000;          check "100% weekly in the reset grace: still no floor" "$(bash "$PACE" floor)" 0
snap 95 9000 46 $(( WK * 63 / 100 )); check "5h stop (95 of 90, window open): no floor" "$(bash "$PACE" floor)" 0
snap 50 9000 46 $(( WK * 63 / 100 )); check "back under the 5h stop: floor" "$(bash "$PACE" floor)" 1
snap 80 9000 46 $(( WK * 63 / 100 )); check "5h AHEAD with ready work: floor still 1" "$(bash "$PACE" need 0)" 1
snap 50 9000 50 $HALFWK;             check "ON_PACE with 0 workers and ready work: start one (bug 2)" "$(bash "$PACE" need 0)" 1
check "ON_PACE with 1 worker: keep it" "$(bash "$PACE" need 1)" 0
# stale usage past USAGE_STALE_HOURS (6): one worker, not zero
snap 50 9000 50 $HALFWK $((7 * H))
check "usage over 6h old: target is the floor of one" "$( . "$AG/hive-env.sh"; hive_worker_target 2>/dev/null )" 1
# bug 5, the ready count is the whole stack, from the cache, never GitHub
snap 50 9000 50 $HALFWK; echo "agents 0/3 · ready me 0 · PRs 0" > "$S/status-cache.txt"
rdy 7; check "stack total (7) wins over the home status line (0)" "$(bash "$PACE" explain | sed 's/.* ready=//')" 7
bash "$PACE" log 0; check "pace-log ready_tickets is the stack total" "$(tail -n 1 "$S/pace-log.csv" | cut -d, -f8)" 7
printf '%s 5\nexample/other 5\n' "$((now - 4 * H))" > "$S/ready-stack.txt"
check "a stack cache older than 3h is ignored: home status line" "$(bash "$PACE" explain | sed 's/.* ready=//')" 0
echo "agents 0/3 · ready me 3 / bob 9 · PRs 0" > "$S/status-cache.txt"
check "fallback reads the home 'ready me' count" "$(bash "$PACE" explain | sed 's/.* ready=//')" 3
rm -f "$S/ready-stack.txt"
# the stack count itself: hive-stack.sh ready, with gh stubbed (two stacked repos), and a GitHub failure
mkdir -p "$T/studio2"; printf 'example/project\nexample/other\n' > "$T/studio2/projects.conf"; touch "$T/studio2/.synced-at"   # synced just now: no studio fetch
cp "$T/bin/gh" "$T/bin/gh.real"
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
case "$*" in
  *"issue list"*"example/other"*) [ -n "$GH_FAIL" ] && exit 1; printf '[{"n":5,"t":"a","a":[],"p":2},{"n":6,"t":"b","a":["alice"],"p":4}]';;
  *"issue list"*) echo '[{"n":1,"t":"x","a":["alice"],"p":1}]';;
  *"api"*"example/project/contents/hive.conf"*) exit 0;;
  *"api"*"contents/hive.conf"*"--silent"*) exit 1;;
  *"api"*"contents/hive.conf"*) echo "gh: Not Found (HTTP 404)"; exit 1;;
esac
exit 0
STUB
chmod +x "$T/bin/gh"
sc=$( HIVE_STUDIO_CACHE=$T/studio2 STUDIO_REPO=example/studio bash "$AG/hive-stack.sh" ready 2>/dev/null )
check "hive-stack.sh ready: one line per stacked repo with its count" "$(printf '%s\n' "$sc" | tr '\n' ';')" "example/project 1;example/other 2;"
sc=$( GH_FAIL=1 HIVE_STUDIO_CACHE=$T/studio2 STUDIO_REPO=example/studio bash "$AG/hive-stack.sh" ready 2>/dev/null )
check "hive-stack.sh ready: an unreadable repo is '?', not 0" "$(printf '%s\n' "$sc" | tr '\n' ';')" "example/project 1;example/other ?;"
cp "$T/bin/gh.real" "$T/bin/gh"
# the beacon carries why= for UNKNOWN (and no why= otherwise)
rm -f "$S"/pace-*.csv "$S"/.usage-last-sent "$S"/.pace-window "$S/msg-inbox.log"; : > "$S/curl.log"
snap 0 0 $W7 $((3 * H))
bash "$AG/hive-beacon.sh"
check "stale snapshot beacon: pace=UNKNOWN why=stale-3h" "$(grep -c 'USAGE .* pace=UNKNOWN why=stale-3h' "$S/curl.log")" 1
rm -f "$S"/.usage-last-sent; : > "$S/curl.log"; snap 0 0 $W7; touch "$SNAP"
bash "$AG/hive-beacon.sh"
check "fresh snapshot beacon: no why=" "$(grep -c 'why=' "$S/curl.log")" 0
check "hive_beacon parses pace=UNKNOWN" "$(. "$AG/hive-env.sh"; echo "x|bob|USAGE|1% 2% $far r5=$far agents=0 at=$(iso $now) pace=UNKNOWN why=missing" > "$S/msg-inbox.log"; HIVE_INBOX=$S/msg-inbox.log; hive_beacon bob; echo "$b_pace")" "UNKNOWN"
# beacon fork budget (#338): the new code adds no process to a tick (parameter expansion only); the pace library does not call stat for the ready count
check "ready_cached spawns no stat" "$(grep -c 'hive_mtime' <(sed -n '/^ready_cached()/,/^}/p' "$PACE"))" 0

# 15 zero tokens: nothing in hive-pace.sh can invoke claude, statically or at run time
code=$(grep -v '^[[:space:]]*#' "$PACE")
check "no claude command in hive-pace.sh" "$(printf '%s\n' "$code" | grep -Ec '(^|[;&|(`]|\$\()[[:space:]]*(claude|claude\.exe|npx|node)([[:space:]]|$)|claude -p|--print|anthropic|api\.anthropic')" 0
: > "$T/claude-calls.log"; export HIVE_NOW=$now; snap 34 10800 $W7
for c in state target explain max floor "need 0" "log 1 2" tune lastwin report; do bash "$PACE" $c >/dev/null 2>&1; done
check "no claude shim call at run time" "$(wc -l < "$T/claude-calls.log" | tr -d ' ')" 0
check "no network call from hive-pace.sh" "$(grep -Ec 'curl|wget|gh ' <<<"$code")" 0

echo "pace tests: $pass passed, $fail failed"
[ "$fail" = 0 ]
