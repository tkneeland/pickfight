#!/bin/bash
# hive_screen_stop stops a screen AND the command in its window (2026-12-01). On macOS screen starts a window's command under
# `login`, and `screen -X quit` left it running: six automergers the watchdog had "stopped" when the TM role moved kept merging, and
# a restart onto new hive code left the old daemon holding its lock. Uses the real `screen` (skipped where there is none, or on
# Windows). A command that ignores TERM is KILLed after HIVE_SCREEN_STOP_SECS.   bash tools/agents/tests/screen-stop.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-screen-stop.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
command -v screen >/dev/null 2>&1 || { echo "screen-stop: skipped (no screen)"; exit 0; }
case $(uname -s) in MINGW*|MSYS*|CYGWIN*) echo "screen-stop: skipped (Windows)"; exit 0;; esac
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
export HIVE_ACCOUNT=bob; . "$AG/hive-env.sh" >/dev/null 2>&1
tag=hss$$
up() { screen -ls 2>/dev/null | grep -Eq "[0-9]\.$1[[:space:]]" && echo up || echo down; }
alive() { pgrep -f "$1" >/dev/null 2>&1 && echo alive || echo gone; }
trap 'screen -S ${tag}a -X quit >/dev/null 2>&1; screen -S ${tag}b -X quit >/dev/null 2>&1; pkill -f "hss-marker-$$" 2>/dev/null; hive_test_cleanup' EXIT

# a nested command (bash -c "bash -c sleep"), as the watchdog's daemons are started
screen -dmS ${tag}a bash -c "bash -c 'exec -a hss-marker-$$-a sleep 300'"
for i in $(seq 1 20); do [ "$(alive hss-marker-$$-a)" = alive ] && break; sleep 0.1; done
check "the window's command runs" "$(alive hss-marker-$$-a)" alive
hive_screen_stop ${tag}a; check "returns 0 for a running screen" "$?" 0
sleep 0.5
check "the screen is gone" "$(up ${tag}a)" down
check "the command in it is gone too" "$(alive hss-marker-$$-a)" gone

# a command that ignores TERM is killed after the wait
screen -dmS ${tag}b bash -c "trap '' TERM HUP; exec -a hss-marker-$$-b bash -c 'trap \"\" TERM HUP; while :; do sleep 1; done'"
for i in $(seq 1 20); do [ "$(alive hss-marker-$$-b)" = alive ] && break; sleep 0.1; done
HIVE_SCREEN_STOP_SECS=1 hive_screen_stop ${tag}b
sleep 0.5
check "a command ignoring TERM is killed" "$(alive hss-marker-$$-b)" gone

# two screens with one name (an orphaned duplicate): both go
screen -dmS ${tag}a bash -c "exec -a hss-marker-$$-c sleep 300"; screen -dmS ${tag}a bash -c "exec -a hss-marker-$$-d sleep 300"
for i in $(seq 1 20); do [ "$(pgrep -f hss-marker-$$-[cd] | wc -l | tr -d ' ')" = 2 ] && break; sleep 0.1; done
hive_screen_stop ${tag}a; check "returns 0 when every duplicate stopped" "$?" 0
sleep 0.5
check "both duplicate screens are gone" "$(up ${tag}a)" down
check "both duplicates' commands are gone" "$(alive "hss-marker-$$-[cd]")" gone
hive_screen_stop ${tag}none; check "returns 1 when no such screen runs" "$?" 1
echo "screen-stop: $pass passed, $fail failed"; [ "$fail" = 0 ]
