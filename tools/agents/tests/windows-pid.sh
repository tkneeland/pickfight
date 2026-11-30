#!/bin/bash
# Regression test for #228: the Windows .ps1 scripts trusted bare pid files (taskkill on a recycled pid after a reboot, a live
# unrelated bash.exe counted as the daemon, an empty pid file crashed the tick). Two parts, no network:
#  1. static (bash only, always runs): every taskkill / Stop-Process in windows/*.ps1 sits inside the identity-checked helpers of
#     hive-common.ps1 (Stop-HiveTree, Stop-HiveProc), no script parses a pid file with a bare [int](Get-Content ...), and the
#     watchdog does not respawn an automerger whose supervisor lock is held;
#  2. behavior, under pwsh when it is installed (ubuntu CI runners have it; skipped cleanly otherwise): the helpers on real
#     processes and pid files, including empty, garbage, bare-pid, recycled (wrong ticks) and wrong-name files.
#   bash tools/agents/tests/windows-pid.sh
D=$(cd "$(dirname "$0")/.." && pwd)
W=$D/windows
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }

# ---- 1. static ----
# kills outside hive-common.ps1 (comment lines excluded)
stray=$(grep -nE '(taskkill|Stop-Process)' "$W"/*.ps1 | grep -v '/hive-common\.ps1:' | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' | grep -vE '^[^:]+:[0-9]+:.*#.*(taskkill|Stop-Process)' )
check "no taskkill/Stop-Process outside hive-common.ps1" "$stray" ""
# inside hive-common.ps1 only the two helpers hold them
inside=$(awk '/^function /{f=$2; sub(/\(.*/,"",f)} /taskkill|Stop-Process/ && !/^[[:space:]]*#/ {print f}' "$W/hive-common.ps1" | sort -u | tr '\n' ' ')
check "kills live only in Stop-HiveTree and Stop-HiveProc" "$inside" "Stop-HiveProc Stop-HiveTree "
# the pid-file killers verify identity (ticks) before the helper runs
check "Stop-HivePid verifies via Get-HivePidProc" "$(grep -c 'Get-HivePidProc \$File \$Name' "$W/hive-common.ps1")" "2"
check "Get-HivePidProc compares start ticks" "$(grep -c 'StartTime.ToUniversalTime().Ticks -ne' "$W/hive-common.ps1")" "1"
bare=$(grep -nE '\[int\]\(?\(?Get-Content|Get-Process -Id \(\[int\]' "$W"/*.ps1)
check "no bare [int](Get-Content pidfile)" "$bare" ""
setp=$(grep -nE 'Set-Content .*[Pp]id.*Value' "$W"/*.ps1 | grep -v '/hive-common\.ps1:' | grep -v 'hive-keepalive.ps1:.*\$PID ')
check "pid files are written with start ticks (Write-HivePid)" "$setp" ""
check "watchdog skips an automerger whose supervisor lock is held" "$(grep -c 'automerge.pid") "supervise-automerge.pid"' "$W/hive-watchdog.ps1")" "1"
# "running?" is decided by Test-HiveRunning (lock first), never by the ps1 pid file alone
check "start/watchdog use Test-HiveRunning" "$(grep -l 'Test-HiveRunning' "$W/hive-start.ps1" "$W/hive-watchdog.ps1" | wc -l | tr -d ' ')" "2"
check "start/watchdog do not decide running from Get-HivePidProc" "$(grep -c 'Get-HivePidProc' "$W/hive-start.ps1" "$W/hive-watchdog.ps1" | grep -vc ':0$')" "0"
check "hive-common has no hard-coded lock reader" "$(grep -c 'Test-HiveLockHeld' "$W/hive-common.ps1")" "0"

# hive_pidlocks_held (hive-env.sh, #229; stubbed here): live supervise-*.pid and msg-run.pid locks listed in one call; dead, garbage and empty skipped
HT=$(mktemp -d)
sleep 300 & LP=$!
echo "$LP" > "$HT/supervise-automerge.pid"; echo 99999991 > "$HT/supervise-triage.pid"; echo junk > "$HT/supervise-beacon.pid"
: > "$HT/supervise-voice.pid"; printf '%s\r\n' "$LP" > "$HT/msg-run.pid"; echo "$LP" > "$HT/automerge.pid"
# test stub with #229's interface: hive_pidlocks_held <dir> <glob> prints the basenames of held locks (pid alive; "<pid> <stamp>" or bare)
STUB='hive_pidlocks_held() { local f p; for f in "$1"/$2; do [ -f "$f" ] || continue; p=$(awk "{print \$1}" "$f" | tr -d "\r"); case $p in ""|*[!0-9]*) continue;; esac; kill -0 "$p" 2>/dev/null && echo "${f##*/}"; done; return 0; }'
eval "$STUB"
check "held-lock stub lists only live locks (msg + supervise globs)" "$( { hive_pidlocks_held "$HT" 'supervise-*.pid'; hive_pidlocks_held "$HT" 'msg-run.pid'; } | sort | tr '\n' ' ')" "msg-run.pid supervise-automerge.pid "
kill $LP 2>/dev/null; rm -rf "$HT"

# ---- 2. behavior under pwsh ----
if ! command -v pwsh >/dev/null 2>&1; then
  echo "SKIP behavior part: pwsh not installed"
else
  T=$(mktemp -d); trap 'kill $SP1 $SP2 $SP3 $SP4 2>/dev/null; rm -rf "$T"' EXIT
  sleep 300 & SP1=$!; sleep 300 & SP2=$!; sleep 300 & SP3=$!; sleep 300 & SP4=$!
  mkdir -p "$T/ag/windows"   # stand-in hive-env.sh carrying only the stubbed hive_pidlocks_held
  printf '%s\n' "$STUB" > "$T/ag/hive-env.sh"
  cat > "$T/t.ps1" <<PS
\$ErrorActionPreference = "Stop"
. "$W/hive-common.ps1"
\$t = "$T"
function Ticks(\$id) { (Get-Process -Id \$id).StartTime.ToUniversalTime().Ticks }
function Alive(\$id) { [bool](Get-Process -Id \$id -ErrorAction SilentlyContinue) }
function Out(\$k, \$v) { Write-Output "\$k=\$v" }
# tolerant parsing: none of these may throw
Set-Content "\$t/empty.pid" -Value ""
Set-Content "\$t/junk.pid" -Value "not-a-pid"
Set-Content "\$t/multi.pid" -Value @("", "$SP1 \$(Ticks $SP1)", "tail")
Out empty_read ([bool](Read-HivePid "\$t/empty.pid"))
Out junk_read ([bool](Read-HivePid "\$t/junk.pid"))
Out missing_read ([bool](Read-HivePid "\$t/nope.pid"))
Out multi_pid (Read-HivePid "\$t/multi.pid").Pid
Out empty_test (Test-HivePid "\$t/empty.pid" "sleep")
Out empty_stop (Stop-HivePid "\$t/empty.pid" "sleep")
# verified: right pid, name and ticks
Set-Content "\$t/ok.pid" -Value "$SP1 \$(Ticks $SP1)"
Out ok_test (Test-HivePid "\$t/ok.pid" "sleep")
# recycled pid: right pid and name, wrong ticks -> not running, NOT killed
Set-Content "\$t/old.pid" -Value "$SP2 12345"
Out recycled_test (Test-HivePid "\$t/old.pid" "sleep")
Out recycled_stop (Stop-HivePid "\$t/old.pid" "sleep")
Out recycled_alive (Alive $SP2)
Out recycled_file_removed (-not (Test-Path "\$t/old.pid"))
# legacy bare pid (no ticks): untrusted, not killed
Set-Content "\$t/bare.pid" -Value "$SP3"
Out bare_test (Test-HivePid "\$t/bare.pid" "sleep")
Out bare_stop (Stop-HivePid "\$t/bare.pid" "sleep")
Out bare_alive (Alive $SP3)
# wrong process name with right ticks: not killed
Set-Content "\$t/name.pid" -Value "$SP3 \$(Ticks $SP3)"
Out name_test (Test-HivePid "\$t/name.pid" "bash")
Out name_stop (Stop-HivePid "\$t/name.pid" "bash")
Out name_alive (Alive $SP3)
# upgrade path: legacy bare-pid file + held bash lock => running, no relaunch, and never killed through the bare file
New-Item -ItemType Directory -Force "\$t/st" | Out-Null
Set-Content "\$t/st/supervise-fake.pid" -Value "$SP3"
Set-Content "\$t/st/legacy.pid" -Value "$SP3"
Out legacy_lock_running (Test-HiveRunning "\$t/st/legacy.pid" "supervise-fake.pid" "bash" "\$t/ag/windows" "\$t/st" "sleep")
Out legacy_lock_stop (Stop-HivePid "\$t/st/legacy.pid" "sleep")
Out legacy_lock_alive (Alive $SP3)
Out nofile_lock_running (Test-HiveRunning "\$t/st/none.pid" "supervise-fake.pid" "bash" "\$t/ag/windows" "\$t/st" "sleep")
Out nolock_recycled_running (Test-HiveRunning "\$t/old.pid" "supervise-other.pid" "bash" "\$t/ag/windows" "\$t/st" "sleep")
# legacy bare pid, no lock: running while the file post-dates the process start; a file older than the process = recycled pid
Set-Content "\$t/st/fresh.pid" -Value "$SP4"
Out legacy_fresh_running (Test-HiveRunning "\$t/st/fresh.pid" "" "bash" "\$t/ag/windows" "\$t/st" "sleep")
Set-Content "\$t/st/stale.pid" -Value "$SP4"; (Get-Item "\$t/st/stale.pid").LastWriteTime = (Get-Date).AddDays(-2)
Out legacy_recycled_running (Test-HiveRunning "\$t/st/stale.pid" "" "bash" "\$t/ag/windows" "\$t/st" "sleep")
# Write-HivePid round trip, then a verified stop kills it
Write-HivePid "\$t/rt.pid" (Get-Process -Id $SP4)
Out rt_test (Test-HivePid "\$t/rt.pid" "sleep")
Out rt_stop ((Stop-HivePid "\$t/rt.pid" "sleep") -eq $SP4)
Start-Sleep -Milliseconds 500
Out rt_alive (Alive $SP4)
# verified stop of SP1
Out ok_stop ((Stop-HivePid "\$t/ok.pid" "sleep") -eq $SP1)
Start-Sleep -Milliseconds 500
Out ok_alive (Alive $SP1)
PS
  out=$(pwsh -NoProfile -NonInteractive -File "$T/t.ps1" 2>&1)
  g() { printf '%s\n' "$out" | grep "^$1=" | head -1 | cut -d= -f2; }
  check "empty file reads as null" "$(g empty_read)" "False"
  check "junk file reads as null" "$(g junk_read)" "False"
  check "missing file reads as null" "$(g missing_read)" "False"
  check "first non-empty line is parsed" "$(g multi_pid)" "$SP1"
  check "empty pid file is not running" "$(g empty_test)" "False"
  check "empty pid file stop is a no-op" "$(g empty_stop)" "0"
  check "verified pid is running" "$(g ok_test)" "True"
  check "recycled pid is not running" "$(g recycled_test)" "False"
  check "recycled pid stop returns 0" "$(g recycled_stop)" "0"
  check "recycled pid process survives" "$(g recycled_alive)" "True"
  check "stale file is removed" "$(g recycled_file_removed)" "True"
  check "bare pid is not trusted" "$(g bare_test)" "False"
  check "bare pid process survives" "$(g bare_alive)" "True"
  check "wrong name is not running" "$(g name_test)" "False"
  check "wrong name process survives" "$(g name_alive)" "True"
  check "legacy bare pid + held lock is running" "$(g legacy_lock_running)" "True"
  check "legacy bare pid is never killed" "$(g legacy_lock_stop)$(g legacy_lock_alive)" "0True"
  check "held lock without a pid file is running" "$(g nofile_lock_running)" "True"
  check "no lock, no file is not running" "$(g nolock_recycled_running)" "False"
  check "legacy bare pid written after its process started is running" "$(g legacy_fresh_running)" "True"
  check "legacy bare pid older than its process (recycled) is not running" "$(g legacy_recycled_running)" "False"
  check "Write-HivePid round trip is running" "$(g rt_test)" "True"
  check "round trip stop kills" "$(g rt_stop)$(g rt_alive)" "TrueFalse"
  check "verified stop kills" "$(g ok_stop)$(g ok_alive)" "TrueFalse"
  [ "$fail" -gt 0 ] && printf '%s\n' "$out" | head -20
fi
echo "windows-pid: $pass passed, $fail failed"
[ "$fail" = 0 ]
