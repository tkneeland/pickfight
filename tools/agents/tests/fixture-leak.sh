#!/bin/bash
# Regression test for issue #243: ~28 supervisors (and their sleep/automerge/triage-watch children) from finished test runs
# stayed alive for hours on Windows, running out of Temp/hive-*-test.* fixture dirs. They were started detached (hive-join.sh's
# nohup, parent 1), so no job table or pid list reached them. Now (1) lib.sh's hive_test_cleanup sweeps the fixture dir by
# command line, and (2) all.sh fails a test that leaves a new process running from a fixture dir, and kills it.
#   bash tools/agents/tests/fixture-leak.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-fixleak-test.XXXXXX") || exit 1
hive_test_guard
fails=0
ok() { if [ "$2" = 0 ]; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
# a "supervisor": loops forever, its child sleeps, its command line names the fixture dir
mksup() { printf '#!/bin/bash\nwhile :; do sleep 60; done\n' > "$1/sup.sh"; }
alive() { [ -n "$(hive_pids_matching "$1")" ]; }

# 1 teardown: a detached supervisor started from a fixture dir does not survive hive_test_cleanup
F=$T/fix/hive-voicesup-test.AbCdEf; mkdir -p "$F"; mksup "$F"
nohup bash "$F/sup.sh" >/dev/null 2>&1 &
disown $! 2>/dev/null; sleep 0.5
alive "$F"; ok "detached supervisor is running before teardown" $?
( T=$F; hive_test_cleanup ) 2>/dev/null
sleep 0.5
! alive "$F"; ok "no process from the fixture survives hive_test_cleanup" $?
[ ! -d "$F" ]; ok "...and the fixture dir is removed" $?

# 2 the runner: a test that leaks fails, and the leak is killed
R=$T/runner; mkdir -p "$R"; cp "$(dirname "$0")/all.sh" "$(dirname "$0")/lib.sh" "$R/"
cat > "$R/leaky.sh" <<'EOS'
#!/bin/bash
D=$(mktemp -d "${TMPDIR:-/tmp}/hive-leakyrun-test.XXXXXX")
printf '#!/bin/bash\nwhile :; do sleep 60; done\n' > "$D/sup.sh"
nohup bash "$D/sup.sh" >/dev/null 2>&1 &
echo "$D" > "$(dirname "$0")/leak.dir"
echo "all passed"
EOS
cat > "$R/clean.sh" <<'EOS'
#!/bin/bash
echo "all passed"
EOS
out=$(bash "$R/all.sh" 2>&1); rc=$?
L=$(cat "$R/leak.dir" 2>/dev/null)
[ "$rc" != 0 ]; ok "runner exits non-zero when a test leaks" $?
case $out in *"FAIL leaky.sh"*) ok "runner fails the leaking test" 0;; *) ok "runner fails the leaking test" 1;; esac
case $out in *"PASS clean.sh"*) ok "runner passes a clean test" 0;; *) ok "runner passes a clean test" 1;; esac
[ -n "$L" ] && ! alive "$L"; ok "runner killed the leaked process" $?
[ -n "$L" ] && rm -rf "$L"

# 3 fixtures never reach the real Windows launchers: hive_fixture puts no-op powershell/schtasks first on PATH, because the real
# hive-start.ps1 / hive-install-task.ps1 register Task Scheduler tasks that relaunch supervisors from the fixture dir for good
( hive_fixture "$T/fx" && [ "$(command -v powershell.exe)" = "$T/fx/pwstub/powershell.exe" ] && [ "$(command -v schtasks)" = "$T/fx/pwstub/schtasks" ] ); ok "hive_fixture stubs powershell and schtasks" $?

# 4 hive_sweep refuses a pattern that could hit unrelated processes, and kills nothing
V=$T/victim; mkdir -p "$V"; mksup "$V"; nohup bash "$V/sup.sh" >/dev/null 2>&1 &
disown $! 2>/dev/null; sleep 0.5
hive_sweep "" ; [ $? != 0 ]; ok "hive_sweep refuses an empty pattern" $?
hive_sweep "abc"; [ $? != 0 ]; ok "hive_sweep refuses a short pattern" $?
hive_sweep "$T/"; [ $? != 0 ]; ok "hive_sweep refuses a bare directory path" $?
alive "$V"; ok "...and the victim process is still running" $?

# 5 the runner's leak check never touches another run's processes
O=$T/otherrun/hive-otherrun-test.ZzZzZz; mkdir -p "$O"; mksup "$O"; nohup bash "$O/sup.sh" >/dev/null 2>&1 &
disown $! 2>/dev/null; sleep 0.5
R2=$T/runner2; mkdir -p "$R2"; cp "$(dirname "$0")/all.sh" "$(dirname "$0")/lib.sh" "$R2/"; printf '#!/bin/bash\necho "all passed"\n' > "$R2/clean.sh"
out2=$(bash "$R2/all.sh" 2>&1); rc2=$?
[ "$rc2" = 0 ]; ok "runner passes while another run's process is alive" $?
alive "$O"; ok "runner leaves a process from another run's fixture dir alone" $?
hive_sweep "$O"; hive_sweep "$V"
[ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
