#!/bin/bash
# Offline test for the weekly recovery drill (issue #181, hive-drill.sh): the schedule (weekly, rotation, quiet hours, busy, throttled),
# every drill's inject / check / cleanup with stubbed screen, ps and kill (pass and fail), the cleanup trap, auto-filing with dedupe
# (gh stubbed), drill-last, the beacon's drill=fail, and the dry run. Never touches a real screen, process or repo.
# No network. macOS, Linux and Git Bash.   bash tools/agents/tests/drill.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-drill-test.XXXXXX") || exit 1; hive_test_guard 420
hive_fixture "$T" || exit 1
B=$T/bin; S=$T/state; SC=$T/screens; GL=$T/gh.log; SL=$T/screen.log
mkdir -p "$B" "$S"; : > "$SC"; : > "$GL"; : > "$SL"; : > "$T/calls.log"
# screen stub: $SC lists "<pid>.<name>"; quit removes it (unless $T/noquit) and re-adds it under a new pid when the name is in $T/respawn
cat > "$B/screen" <<'STUB'
#!/bin/bash
SC=$HIVE_TEST_SC
case $1 in
  -ls) echo "There are screens on:"; while read -r l; do [ -n "$l" ] && printf '\t%s\t(Detached)\n' "$l"; done < "$SC"; exit 0;;
  -S) echo "quit $2" >> "$HIVE_TEST_SL"; [ -f "$HIVE_TEST_SC.noquit" ] && exit 0
      grep -v "^[0-9]*\.$2\$" "$SC" > "$SC.n"; mv "$SC.n" "$SC"
      if grep -qx "$2" "$HIVE_TEST_SC.respawn" 2>/dev/null; then n=$(( $(cat "$HIVE_TEST_SC.next" 2>/dev/null || echo 5000) + 1 )); echo $n > "$HIVE_TEST_SC.next"; echo "$n.$2" >> "$SC"; fi
      exit 0;;
  -dmS) echo "start $2" >> "$HIVE_TEST_SL"; n=$(( $(cat "$HIVE_TEST_SC.next" 2>/dev/null || echo 5000) + 1 )); echo $n > "$HIVE_TEST_SC.next"; echo "$n.$2" >> "$SC"; exit 0;;
esac
STUB
# ps stub: `ps -p <pid>` succeeds while that pid is listed in the screens file
cat > "$B/ps" <<'STUB'
#!/bin/bash
[ "$1" = -p ] && grep -q "^$2\." "$HIVE_TEST_SC"
STUB
# kill stub (HIVE_DRILL_KILL): logs; `-0 <pid>` is "dead" unless the pid is in $T/alive
cat > "$B/killstub" <<'STUB'
#!/bin/bash
echo "kill $*" >> "$HIVE_TEST_SL"
[ "$1" = -0 ] && grep -qx "$2" "$HIVE_TEST_SC.alive" 2>/dev/null
STUB
# gh stub: label list -> $T/labels; open-ticket search -> $T/gh-open (JSON); live-agent list -> "7" when $T/busy; create -> logged, url printed
cat > "$B/gh" <<'STUB'
#!/bin/bash
echo "gh $*" >> "$HIVE_TEST_GH"
a=" $* "
case $1:$2 in
  label:list) cat "$HIVE_TEST_GH.labels" 2>/dev/null;;
  issue:list) case $a in *" number -q "*) [ -f "$HIVE_TEST_GH.busy" ] && echo 7;; *) [ -f "$HIVE_TEST_GH.listfail" ] && exit 1; cat "$HIVE_TEST_GH.open" 2>/dev/null || echo '[]';; esac;;
  issue:view) cat "$HIVE_TEST_GH.state" 2>/dev/null || echo OPEN;;
  issue:create) [ -f "$HIVE_TEST_GH.createfail" ] && exit 1; echo "https://github.com/tkneeland/claude-hive/issues/900";;
esac
exit 0
STUB
# hive-msg.sh stub (carries the hub-blocked switch the drill looks for) and hive-watchdog.sh stub. It plays the two halves hub_send and ntfy:
# while $S/hub-blocked exists a send skips the hub (one line in .msg-hub-blocked-hits) and "goes over ntfy" (exit 0; 1 when $SC.nofallback,
# 3 when $SC.quota, and it ignores the marker when $SC.ignoremarker); otherwise the hub takes it (.msg-hub-ok = a fresh id) unless $SC.hubdead.
cat > "$AG/hive-msg.sh" <<'STUB'
#!/bin/bash
echo "msg $*" >> "$HIVE_TEST_LOG"
if [ "$1" = send ] && [ "$2" = INFO ]; then case $3 in "drill: hub link"*)
  if [ -f "$HIVE_STATE/hub-blocked" ] && [ ! -f "$HIVE_TEST_SC.ignoremarker" ]; then
    echo "id$$" >> "$HIVE_STATE/.msg-hub-blocked-hits"
    [ -f "$HIVE_TEST_SC.nofallback" ] && exit 1; [ -f "$HIVE_TEST_SC.quota" ] && exit 3; exit 0
  fi
  [ -f "$HIVE_TEST_SC.hubdead" ] || echo "id$$.$RANDOM" > "$HIVE_STATE/.msg-hub-ok";; esac; fi
exit 0
# hub-blocked
STUB
printf '#!/bin/bash\necho "watchdog $*" >> "$HIVE_TEST_SL"\nexit 0\n' > "$AG/hive-watchdog.sh"
chmod +x "$B"/*; hive_stub_jq "$B"
echo "HIVE_MSG_TOPIC=t" > "$S/msg.conf"; echo "up $(date -u +%s)" > "$S/hub-link"
export PATH="$B:$PATH" HIVE_STATE_DIR=$S REPO_PATH=$T/repo HIVE_ACCOUNT=alice HIVE_TEST_LOG=$T/calls.log HIVE_TEST_GH=$GL HIVE_TEST_SL=$SL HIVE_TEST_SC=$SC
export HIVE_DRILL_KILL=$B/killstub DRILL_POLL_SECS=0.1 DRILL_DEADLINE_WATCHDOG=2 DRILL_DEADLINE_WORKER=2 DRILL_DEADLINE_AUTOMERGE=2 DRILL_DEADLINE_HUBBLOCK=2 DRILL_DEADLINE_LOCK=2
hive_require_stub "$B" screen ps gh
D="$AG/hive-drill.sh"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
has() { grep -q -- "$2" "$3"; check "$1" "$?" 0; }
hasnt() { grep -q -- "$2" "$3"; check "$1" "$?" 1; }
last() { sed -n "s/^$1=//p" "$S/drill-last" 2>/dev/null | head -n 1; }
reset() { : > "$SC"; : > "$SL"; : > "$GL"; rm -f "$SC".* "$GL".* "$S"/drill-last "$S"/drill.log "$S"/.drill-week "$S"/drill.pid "$S"/throttled "$S"/hub-blocked "$S"/.msg-hub-blocked-hits "$S"/.msg-hub-ok; echo "up $(date -u +%s)" > "$S/hub-link"; }
NM=project; AC=alice
git init -q "$T/repo" && git -C "$T/repo" add -A >/dev/null 2>&1 && git -C "$T/repo" -c user.name=t -c user.email=t@t commit -qm init >/dev/null 2>&1

# 1 the set
out=$(bash "$D" list); for d in watchdog worker automerge hubblock lock; do case $out in *"$d "*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL 1 list lacks $d";; esac; done
bash "$D" run nosuch >/dev/null 2>&1; check "1 unknown drill refused" "$?" 2

# 2 dry run: plans, touches nothing
reset; echo "1.hive-watchdog-$NM-$AC" > "$SC"; echo "2.hive-boot-$NM-$AC" >> "$SC"
out=$(bash "$D" run --dry-run); rc=$?
check "2 dry-run exits 0" "$rc" 0
case $out in *"inject:  drill_watchdog_inject"*"cleanup: drill_watchdog_cleanup (always runs)"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL 2 plan missing: $out";; esac
case $out in *"skipped: needs #135"*) fail=$((fail+1)); echo "FAIL 2 hub marker present but skipped";; *) pass=$((pass+1));; esac
hasnt "2 dry-run quit nothing" "quit" "$SL"; check "2 no drill-last" "$([ -f "$S/drill-last" ] && echo 1 || echo 0)" 0
check "2 no drill log" "$([ -f "$S/drill.log" ] && echo 1 || echo 0)" 0; hasnt "2 no ticket" "issue create" "$GL"
# 2b hubblock skips cleanly: no hub-blocked switch in hive-msg.sh
cp "$AG/hive-msg.sh" "$T/msg-with"; grep -v hub-blocked "$T/msg-with" > "$AG/hive-msg.sh"
out=$(bash "$D" run --dry-run hubblock); case $out in *"skipped: needs #135"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL 2b hubblock skip text: $out";; esac
cp "$T/msg-with" "$AG/hive-msg.sh"

# 3 schedule. Quiet = 01:00 ET Wednesday (06:00Z); weeks are 7 days apart, so three in a row cover the three-account rotation
q() { ( HIVE_DRILL_LIB=1; . "$D"; hive_iso_to_epoch "$1" ); }
Q0=$(q 2026-12-02T06:00:00Z); WK=604800
dueat() { HIVE_NOW=$1 HIVE_ACCOUNT=$2 bash "$D" due 2>&1; }   # dueat <epoch> <account>
reset
for a in alice bob carol; do
  n=0; for k in 0 1 2; do case $(dueat $((Q0 + k * WK)) $a) in "due "*) n=$((n+1));; esac; done
  check "3 rotation: $a is due in exactly one of three weeks" "$n" 1
done
n=0; for k in 0 1 2; do case $(dueat $((Q0 + k * WK)) dave) in "due "*) n=$((n+1));; esac; done
check "3 a reserve account is never in the rotation" "$n" 0
# one week where alice is up, and the drill it names
TA=""; for k in 0 1 2; do case $(dueat $((Q0 + k * WK)) alice) in "due "*) TA=$((Q0 + k * WK));; esac; done
out=$(dueat "$TA" alice); case $out in "due watchdog"|"due worker"|"due automerge"|"due hubblock"|"due lock") pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL 3 due names a drill: $out";; esac
NT=""; for k in 0 1 2; do case $(dueat $((Q0 + k * WK)) alice) in "not due: not this machine's turn"*) NT=$((Q0 + k * WK));; esac; done
[ -n "$NT" ]; check "3 not this machine's turn: skipped" "$?" 0
case $(dueat "$((TA - 12 * 3600))" alice) in "not due: inside the owner's active hours"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL 3 active hours (13:00 ET) not skipped: $(dueat "$((TA - 12 * 3600))" alice)";; esac
case $(DRILL_QUIET_START=3 DRILL_QUIET_END=4 dueat "$TA" alice) in "not due: inside the owner's active hours"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL 3 DRILL_QUIET_* override ignored";; esac
touch "$S/throttled"; case $(dueat "$TA" alice) in "not due: this machine is throttled"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL 3 throttled not skipped";; esac; rm -f "$S/throttled"
case $(DRILL=0 dueat "$TA" alice) in "not due: DRILL=0"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL 3 DRILL=0";; esac
# busy: a live worker (a worktree on an open issue branch, written to just now)
git -C "$T/repo" worktree add -q -b issue-7-x "$T/wt" >/dev/null 2>&1; touch "$T/wt/f"; touch "$GL.busy"
case $(dueat "$TA" alice) in "not due: a worker is busy"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL 3 busy not skipped: $(dueat "$TA" alice)";; esac
rm -f "$GL.busy"; git -C "$T/repo" worktree remove --force "$T/wt" >/dev/null 2>&1
case $(dueat "$TA" alice) in "due "*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL 3 idle again: due";; esac
# weekly: a run this week marks it done; the next week is a new one (still not alice's turn, so only the stamp is tested here)
wk=$(HIVE_NOW=$TA HIVE_DRILL_LIB=1 bash -c '. "$0"; week_of "$HIVE_NOW"' "$D"); echo "$wk" > "$S/.drill-week"
case $(dueat "$TA" alice) in "not due: already ran this week"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL 3 weekly stamp ignored";; esac
rm -f "$S/.drill-week"
# tick starts nothing when not due
HIVE_NOW=$NT bash "$D" tick; sleep 0.3; check "3 tick not due: no drill log" "$([ -f "$S/drill.log" ] && echo 1 || echo 0)" 0

# 4 screen drills: pass (the screen comes back under a new pid) and fail (it does not: cleanup restarts it, one ticket is filed)
run_screen() {   # run_screen <drill> <screen name> <respawn 0|1> [extra screens...]
  local d=$1 n=$2 r=$3; shift 3
  reset; echo "11.$n" > "$SC"; for x in "$@"; do echo "12.$x" >> "$SC"; done; [ "$r" = 1 ] && echo "$n" > "$SC.respawn"
  printf '[]' > "$GL.open"; echo "p1" > "$GL.labels"
  bash "$D" run "$d" >"$T/run.out" 2>&1; echo $?
}
check "4 watchdog heals: run passes" "$(run_screen watchdog hive-watchdog-$NM-$AC 1 hive-boot-$NM-$AC)" 0
check "4 watchdog pass: result" "$(last result)" pass; check "4 watchdog pass: drill" "$(last drill)" watchdog
has "4 watchdog was quit" "quit hive-watchdog-$NM-$AC" "$SL"; hasnt "4 pass: no restart by hand" "^start" "$SL"; hasnt "4 pass: no ticket" "issue create" "$GL"
has "4 pass logged to the Hive log" "INFO $AC drill watchdog: pass" "$T/calls.log"
check "4 watchdog stays down: run fails" "$(run_screen watchdog hive-watchdog-$NM-$AC 0 hive-boot-$NM-$AC)" 1
check "4 watchdog fail: result" "$(last result)" fail; check "4 fail: key=value fields" "$(last account)" "$AC"
has "4 watchdog fail: cleanup started it" "start hive-watchdog-$NM-$AC" "$SL"
has "4 watchdog fail: ticket" "issue create .*--title Hive drill failed: watchdog" "$GL"; has "4 fail logged to drill.log" "drill watchdog: fail" "$S/drill.log"
check "4 fail: ticket recorded" "$(last ticket)" "https://github.com/tkneeland/claude-hive/issues/900"
check "4 watchdog without boot supervisor skips" "$(run_screen watchdog hive-watchdog-$NM-$AC 1)" 0; check "4 skip result" "$(last result)" skip
hasnt "4 skip quit nothing" "quit" "$SL"; hasnt "4 skip: not posted to the Hive log" "drill watchdog: skip" "$T/calls.log"
check "4 watchdog not running: skips" "$(run_screen watchdog nothing-here 0)" 0; check "4 skip 2" "$(last result)" skip
check "4 worker heals" "$(run_screen worker hive-at-$NM-$AC 1)" 0; check "4 worker result" "$(last result)" pass
check "4 worker stays down" "$(run_screen worker hive-at-$NM-$AC 0)" 1; has "4 worker cleanup runs the watchdog tick" "watchdog --once" "$SL"
check "4 worker under an old session name heals" "$(run_screen worker hive-$NM-$AC 1)" 0; check "4 old-name result" "$(last result)" pass
touch "$T/pause"; out=$(HIVE_PAUSE_FILE=$T/pause run_screen worker hive-at-$NM-$AC 1); check "4 paused session skips" "$(last result)" skip; rm -f "$T/pause"
check "4 automerge heals (alice is the triagemaster)" "$(run_screen automerge hive-automerge-$NM-$AC 1)" 0; check "4 automerge result" "$(last result)" pass
check "4 automerge stays down" "$(run_screen automerge hive-automerge-$NM-$AC 0)" 1; has "4 automerge cleanup" "watchdog --once" "$SL"
out=$(HIVE_ACCOUNT=bob run_screen automerge hive-automerge-$NM-bob 1); check "4 not the triagemaster: automerge skips" "$(last result)" skip
# a screen that will not quit is killed, not left half-injected
reset; echo "11.hive-watchdog-$NM-$AC" > "$SC"; echo "12.hive-boot-$NM-$AC" >> "$SC"; touch "$SC.noquit"
bash "$D" run watchdog >/dev/null 2>&1; has "4 stubborn screen: kill -TERM <pid>" "kill -TERM 11" "$SL"

# 5 lock drill
reset; bash "$D" run lock >/dev/null 2>&1; check "5 lock heals (stale pidfile taken over)" "$(last result)" pass
check "5 lock cleanup removed the pidfile" "$([ -f "$S/drill-fake.pid" ] && echo 1 || echo 0)" 0
reset; out=$( ( HIVE_DRILL_LIB=1; . "$D"; hive_pidlock() { return 1; }; one_drill lock; echo "$D_RESULT" ) 2>&1 | tail -n 1 ); check "5 lock fails when the lock is not taken over" "$out" fail
check "5 lock fail: cleanup removed the pidfile" "$([ -f "$S/drill-fake.pid" ] && echo 1 || echo 0)" 0
reset; echo 999000 > "$SC.alive"; echo 999001 >> "$SC.alive"
bash "$D" run lock >/dev/null 2>&1; check "5 live pids are skipped when choosing a dead one" "$(last result)" pass

# 6 hub-link drill: the marker routes the send to ntfy, the marker is always removed, the next send goes via the hub
reset; bash "$D" run hubblock >/dev/null 2>&1; check "6 hubblock: ntfy fallback delivers, hub takes the next send" "$(last result)" pass
check "6 hubblock cleanup removed the marker" "$([ -f "$S/hub-blocked" ] && echo 1 || echo 0)" 0
check "6 hubblock: the blocked send skipped the hub" "$(wc -l < "$S/.msg-hub-blocked-hits" | tr -d ' ')" 1
has "6 hubblock: probe tagged as a drill" "send INFO drill: hub link blocked" "$T/calls.log"; has "6 hubblock: recovery probe sent" "send INFO drill: hub link restored" "$T/calls.log"
reset; touch "$SC.quota"; bash "$D" run hubblock >/dev/null 2>&1; check "6 hubblock: ntfy quota backoff is not a failure" "$(last result)" pass; rm -f "$SC.quota"
reset; touch "$SC.nofallback"; bash "$D" run hubblock >/dev/null 2>&1; check "6 hubblock: ntfy fallback lost the message: fail" "$(last result)" fail
check "6 hubblock fail: marker removed anyway" "$([ -f "$S/hub-blocked" ] && echo 1 || echo 0)" 0; has "6 fail says why" "ntfy did not carry" "$S/drill-last"
reset; touch "$SC.ignoremarker"; bash "$D" run hubblock >/dev/null 2>&1; check "6 hubblock: a send that ignores the marker fails" "$(last result)" fail; has "6 says the marker was ignored" "ignored the hub-blocked marker" "$S/drill-last"
check "6 ignored marker: removed anyway" "$([ -f "$S/hub-blocked" ] && echo 1 || echo 0)" 0; rm -f "$SC.ignoremarker"
reset; touch "$SC.hubdead"; bash "$D" run hubblock >/dev/null 2>&1; check "6 hubblock: hub does not come back: fail" "$(last result)" fail; has "6 says the hub path did not recover" "did not go through the hub" "$S/drill-last"; rm -f "$SC.hubdead"
# the marker is removed even when the drill is killed mid-check
reset
( HIVE_DRILL_LIB=1; . "$D"; drill_hubblock_check() { return 1; }; cmd_run hubblock >/dev/null 2>&1 ) & rp=$!
i=0; while [ $i -lt 50 ] && [ ! -f "$S/hub-blocked" ]; do sleep 0.1; i=$((i+1)); done
kill -TERM "$rp" 2>/dev/null; wait "$rp" 2>/dev/null
check "6 hubblock killed mid-check: marker removed" "$([ -f "$S/hub-blocked" ] && echo 1 || echo 0)" 0
# the hub is already down: the drill skips (never a failure, no marker, no ticket)
reset; echo "down $(date -u +%s)" > "$S/hub-link"; bash "$D" run hubblock >/dev/null 2>&1
check "6 hub down: skipped" "$(last result)" skip; has "6 skip says the link is down" "hub link is already down" "$S/drill-last"; check "6 hub down: no marker" "$([ -f "$S/hub-blocked" ] && echo 1 || echo 0)" 0; hasnt "6 hub down: no ticket" "issue create" "$GL"
reset; echo "up $(( $(date -u +%s) - 120 ))" > "$S/hub-link"; bash "$D" run hubblock >/dev/null 2>&1; check "6 stale hub-link (dead runner): skipped" "$(last result)" skip
reset; rm -f "$S/hub-link"; bash "$D" run hubblock >/dev/null 2>&1; check "6 no hub runner here: skipped" "$(last result)" skip; has "6 skip says no runner" "no hub runner" "$S/drill-last"
reset; HIVE_MSG_TRANSPORT=ntfy bash "$D" run hubblock >/dev/null 2>&1; check "6 transport ntfy: skipped" "$(last result)" skip
# a stale marker (a crashed drill's) is swept: by the skip check and by the beacon's tick; a fresh one is left alone
reset; echo 1 > "$S/hub-blocked"; touch -t 202001010000 "$S/hub-blocked"; bash "$D" run --dry-run hubblock >/dev/null 2>&1
check "6 stale marker swept by the drill" "$([ -f "$S/hub-blocked" ] && echo 1 || echo 0)" 0
reset; echo 1 > "$S/hub-blocked"; touch -t 202001010000 "$S/hub-blocked"; DRILL=0 bash "$D" tick; check "6 stale marker swept by tick" "$([ -f "$S/hub-blocked" ] && echo 1 || echo 0)" 0
reset; echo 1 > "$S/hub-blocked"; DRILL=0 bash "$D" tick; check "6 a fresh marker is left alone" "$([ -f "$S/hub-blocked" ] && echo 1 || echo 0)" 1
# a failed hub drill files ONE ticket, deduped on the open one
reset; printf '[]' > "$GL.open"; printf 'p1\n' > "$GL.labels"; touch "$SC.nofallback"; bash "$D" run hubblock >/dev/null 2>&1
has "6 failed hubblock files a ticket" "issue create .*Hive drill failed: hubblock" "$GL"
reset; printf '[{"number":9,"title":"Hive drill failed: hubblock","url":"https://x/9"}]' > "$GL.open"; printf 'p1\n' > "$GL.labels"; touch "$SC.nofallback"; bash "$D" run hubblock >/dev/null 2>&1
hasnt "6 open hubblock ticket: not refiled" "issue create" "$GL"; check "6 deduped hubblock result is a fail" "$(last result)" fail
rm -f "$SC.nofallback"; reset

# 7 auto-filing: label order, dedupe, no refile while open
fail_lock() { reset; printf '%s' "$1" > "$GL.open"; printf '%b' "$2" > "$GL.labels"; : > "$T/calls.log"
  ( HIVE_DRILL_LIB=1; . "$D"; drill_lock_check() { return 1; }; cmd_run lock >/dev/null 2>&1 ); }
fail_lock '[]' 'p1\nhigh\ncritical\nfrom-field\n'; has "7 files with critical when it exists" "issue create .*--label critical" "$GL"; hasnt "7 only one priority label" "--label high" "$GL"
fail_lock '[]' 'p1\nhigh\n'; has "7 else high" "--label high" "$GL"
fail_lock '[]' 'p1\n'; has "7 else p1" "--label p1" "$GL"
fail_lock '[]' 'bug\n'; has "7 no priority label: still files" "issue create" "$GL"; hasnt "7 never creates a label" "label create" "$GL"
has "7 searches only OPEN tickets" "issue list .*--state open" "$GL"
fail_lock '[{"number":5,"title":"Hive drill failed: lock","url":"https://x/5"}]' 'p1\n'
hasnt "7 open ticket for the same drill: not refiled" "issue create" "$GL"; check "7 deduped result recorded" "$(last ticket)" "https://x/5 (already open)"; check "7 deduped drill is still a fail" "$(last result)" fail
fail_lock '[{"number":6,"title":"Hive drill failed: worker","url":"https://x/6"}]' 'p1\n'; has "7 another drill's ticket does not dedupe" "issue create" "$GL"
fail_lock '[{"number":7,"title":"Hive drill failed: lockdown","url":"https://x/7"}]' 'p1\n'; has "7 a prefix of another name does not dedupe" "issue create" "$GL"
fail_lock '[]' 'p1\n'; touch "$GL.listfail"; ( HIVE_DRILL_LIB=1; . "$D"; drill_lock_check() { return 1; }; cmd_run lock >/dev/null 2>&1 ); rm -f "$GL.listfail"
fail_lock '[]' 'p1\n'; : > "$GL"; touch "$GL.listfail"; ( HIVE_DRILL_LIB=1; . "$D"; drill_lock_check() { return 1; }; cmd_run lock >/dev/null 2>&1 ); hasnt "7 cannot check for dupes: files nothing" "issue create" "$GL"; rm -f "$GL.listfail"
fail_lock '[]' 'p1\n'; : > "$GL"; touch "$GL.createfail"; ( HIVE_DRILL_LIB=1; . "$D"; drill_lock_check() { return 1; }; cmd_run lock >/dev/null 2>&1 ); check "7 gh create fails: still a fail, ticket none" "$(last ticket)" "none (gh issue create failed)"; rm -f "$GL.createfail"
reset; : > "$GL"; ( HIVE_DRILL_LIB=1; PRIVATE=1; . "$D"; PRIVATE=1; drill_lock_check() { return 1; }; cmd_run lock >/dev/null 2>&1 ); hasnt "7 private mode files nothing" "issue create" "$GL"
# a pass never files
reset; : > "$GL"; bash "$D" run lock >/dev/null 2>&1; hasnt "7 pass files nothing" "issue create" "$GL"

# 8 cleanup always runs: a killed drill (TERM mid-check) and a failed inject
reset
( HIVE_DRILL_LIB=1; . "$D"; DRILLS="slow"
  drill_slow_what() { echo slow; }; drill_slow_deadline() { echo 30; }; drill_slow_skip() { :; }
  drill_slow_inject() { : > "$T/injected"; }; drill_slow_check() { return 1; }; drill_slow_cleanup() { : > "$T/cleaned"; }
  cmd_run slow >/dev/null 2>&1 ) & rp=$!
i=0; while [ $i -lt 50 ] && [ ! -f "$T/injected" ]; do sleep 0.1; i=$((i+1)); done
sleep 0.3; kill -TERM "$rp" 2>/dev/null; wait "$rp" 2>/dev/null
check "8 killed mid-check: cleanup ran" "$([ -f "$T/cleaned" ] && echo 1 || echo 0)" 1
rm -f "$T/injected" "$T/cleaned"; reset
( HIVE_DRILL_LIB=1; . "$D"; DRILLS="bad"
  drill_bad_what() { echo bad; }; drill_bad_deadline() { echo 30; }; drill_bad_skip() { :; }
  drill_bad_inject() { : > "$T/half"; echo "boom"; return 1; }; drill_bad_check() { return 0; }; drill_bad_cleanup() { : > "$T/cleaned"; }
  cmd_run bad >/dev/null 2>&1 )
check "8 failed inject: cleanup ran" "$([ -f "$T/cleaned" ] && echo 1 || echo 0)" 1; check "8 failed inject: a fail" "$(last result)" fail
has "8 inject output is the detail" "inject failed: boom" "$S/drill-last"
# a second run while one is going is refused (one drill at a time per machine)
reset; echo $$ > "$S/drill.pid"; bash "$D" run lock >/dev/null 2>&1; check "8 concurrent run refused" "$?" 1; rm -f "$S/drill.pid"
# adding a drill is a one-file change: a fifth-and-a-half drill defined in the lib shows up in list and run with nothing else touched
out=$( ( HIVE_DRILL_LIB=1; . "$D"; DRILLS="$DRILLS extra"; drill_extra_what() { echo "an extra drill"; }; drill_extra_deadline() { echo 1; }; drill_extra_skip() { :; }
  drill_extra_inject() { :; }; drill_extra_check() { return 0; }; drill_extra_cleanup() { :; }; cmd_list; cmd_run extra ) 2>&1 )
case $out in *"an extra drill"*"drill extra: pass"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL 8 new drill not picked up: $out";; esac

# 9 multi-drill run: drill-last keeps the first failure over a later pass
reset; : > "$T/calls.log"
( HIVE_DRILL_LIB=1; . "$D"; DRILLS="lock watchdog"; drill_lock_check() { return 1; }; cmd_run >/dev/null 2>&1 )
check "9 first failure wins drill-last" "$(last drill)" lock; check "9 result fail" "$(last result)" fail

# 11 drill=fail clears itself: a failed drill whose ticket is closed re-runs at the next quiet moment, outside the rotation
failed_last() { reset; printf 'drill=lock\nresult=fail\nat=1\nticket=%s\n' "$1" > "$S/drill-last"; : > "$GL"; }
tickn() { HIVE_NOW=$1 bash "$D" tick; }
waitlast() { local i=0; while [ $i -lt 100 ] && [ "$(last result)" = "$1" ]; do sleep 0.1; i=$((i+1)); done; }
failed_last "https://github.com/tkneeland/claude-hive/issues/900"; echo OPEN > "$GL.state"
tickn "$NT"; sleep 1; check "11 ticket still open: no re-run" "$(last result)" fail; has "11 asked gh for the ticket state" "issue view https://github.com/tkneeland/claude-hive/issues/900" "$GL"
check "11 open ticket: nothing logged" "$(cat "$S/drill.log" 2>/dev/null | grep -c retry)" 0
echo CLOSED > "$GL.state"; : > "$GL"; tickn "$((NT + 600))"; sleep 1
check "11 asked at most every 30 min (10 min later: cached, no gh call)" "$(grep -c 'issue view' "$GL")" 0; check "11 cached open: still no re-run" "$(last result)" fail
tickn "$((NT + 1900))"; waitlast fail
check "11 ticket closed (30 min on): same drill re-runs out of turn and passes" "$(last result)" pass; check "11 same drill" "$(last drill)" lock
has "11 retry logged" "retry lock" "$S/drill.log"; check "11 a retry does not claim the week" "$([ -f "$S/.drill-week" ] && echo 1 || echo 0)" 0
check "11 pass clears it for the beacon" "$(grep -c '^result=fail' "$S/drill-last")" 0
# closed ticket but the machine is busy / throttled / in active hours: waits, then runs once the gate opens
failed_last "https://github.com/tkneeland/claude-hive/issues/900"; echo CLOSED > "$GL.state"; touch "$S/throttled"
tickn "$NT"; sleep 1; check "11 closed but throttled: waits" "$(last result)" fail; rm -f "$S/throttled"
tickn "$((NT + 60))"; sleep 1; check "11 closed, cached, inside the 30 min: gates now open but cache says closed -> runs" "$(last result)" pass
failed_last "https://github.com/tkneeland/claude-hive/issues/900"; echo CLOSED > "$GL.state"
tickn "$((NT - 12 * 3600))"; sleep 1; check "11 closed but owner is active: waits" "$(last result)" fail
failed_last "none (private mode)"; tickn "$NT"; sleep 1; check "11 no ticket url to track: no re-run" "$(last result)" fail

# 10 the beacon: drill=fail rides USAGE and a change makes it due; a pass clears it
export HIVE_THR_STUB=1 DRILL=0
base=1794663000
printf '{"rate_limits":{"seven_day":{"used_percentage":10,"resets_at":%s},"five_hour":{"used_percentage":10,"resets_at":%s}}}\n' $((base + 86400)) $((base + 9000)) > "$S/usage-snapshot.json"
touch -t 202611140000 "$S/usage-snapshot.json" 2>/dev/null
reset; echo "HIVE_MSG_TOPIC=t" > "$S/msg.conf"; rm -f "$S"/.usage-* "$S"/.msg-*; : > "$T/calls.log"
printf '#!/bin/bash\nexit 0\n' > "$AG/hive-tm-fire.sh"; printf '#!/bin/bash\nexit 0\n' > "$AG/hive-selftest.sh"
bcn() { HIVE_NOW=$((base + $1 * 60)) bash "$AG/hive-beacon.sh" >/dev/null 2>&1; }
bcn 1; check "10 first beacon sent" "$(grep -c 'send USAGE' "$T/calls.log")" 1; hasnt "10 no drill field when healthy" "drill=" "$T/calls.log"
printf 'drill=lock\nresult=fail\n' > "$S/drill-last"; bcn 12
check "10 a failed drill makes the beacon due" "$(grep -c 'send USAGE' "$T/calls.log")" 2; grep 'send USAGE' "$T/calls.log" | tail -n 1 | grep -q ' drill=fail'; check "10 beacon carries drill=fail" "$?" 0
bcn 23; check "10 unchanged: not due" "$(grep -c 'send USAGE' "$T/calls.log")" 2
printf 'drill=lock\nresult=pass\n' > "$S/drill-last"; bcn 34
check "10 a pass clears it (due again)" "$(grep -c 'send USAGE' "$T/calls.log")" 3; grep 'send USAGE' "$T/calls.log" | tail -n 1 | grep -q 'drill='; check "10 no drill field after a pass" "$?" 1
unset DRILL

echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
