#!/bin/bash
# Test for #290 (Windows only; skipped elsewhere): the watchdog restarts the keepalive on new hive code. A keepalive reads its script
# once and loops, so one started before Update-Repo existed never pulled again (2026-12-02: 15 days old). Checks, on fake keepalives:
#  - Stop-HiveKeepalive stops this install's keepalive for the account, and leaves another account's, another install's and a
#    non-keepalive process of the same install alone;
#  - Get-HiveKeepaliveState reads keepalive-status.json (missing or garbled: "");
#  - Test-KeepaliveRestartReady waits for the gap between passes ("session"), but never longer than the cap.
#   bash tools/agents/tests/windows-keepalive-restart.sh
D=$(cd "$(dirname "$0")/.." && pwd)
case $(uname -s) in MINGW*|MSYS*|CYGWIN*) ;; *) echo "windows-keepalive-restart: SKIP, not Windows"; exit 0;; esac
PSH=$(command -v powershell.exe || command -v pwsh)
[ -n "$PSH" ] || { echo "windows-keepalive-restart: SKIP, no PowerShell"; exit 0; }
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-kacycle-test.XXXXXX") && [ -d "$T" ] || { echo "windows-keepalive-restart: cannot make a scratch dir" >&2; exit 1; }
W() { cygpath -m "$1"; }
for r in mine other; do mkdir -p "$T/$r/tools/agents/windows"; printf 'param([string]$Account)\nStart-Sleep 300\n' > "$T/$r/tools/agents/windows/hive-keepalive.ps1"; printf 'param([string]$Account)\nStart-Sleep 300\n' > "$T/$r/tools/agents/windows/hive-status.ps1"; done
mkdir -p "$T/state" "$T/state-bad" "$T/state-none"
printf '{"line":"x","state":"session"}' > "$T/state/keepalive-status.json"
printf 'not json' > "$T/state-bad/keepalive-status.json"
cat > "$T/t.tpl" <<'PS'
$ErrorActionPreference = "Stop"
. "@D@/windows/hive-common.ps1"
function Out($k, $v) { Write-Output "$k=$v" }
function Alive($p) { [bool](Get-Process -Id $p.Id -ErrorAction SilentlyContinue) }
function Spawn($root, $script, $acct) { Start-Process -FilePath powershell.exe -WindowStyle Hidden -PassThru -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "$root/tools/agents/windows/$script", "-Account", $acct) }
$mine = "@T@/mine"; $other = "@T@/other"
$all = @()
try {
  $k1 = Spawn $mine "hive-keepalive.ps1" "bob"; $k2 = Spawn $mine "hive-keepalive.ps1" "alice"
  $k3 = Spawn $other "hive-keepalive.ps1" "bob"; $s1 = Spawn $mine "hive-status.ps1" "bob"
  $all = @($k1, $k2, $k3, $s1)
  Start-Sleep -Seconds 4
  Out spawned ((($all | ForEach-Object { Alive $_ }) -join ",") )
  Out stopped (Stop-HiveKeepalive "$mine/tools/agents" "bob")
  Start-Sleep -Seconds 2
  Out mine_bob_alive (Alive $k1); Out mine_alice_alive (Alive $k2); Out other_install_alive (Alive $k3); Out status_script_alive (Alive $s1)
  Out stopped_again (Stop-HiveKeepalive "$mine/tools/agents" "bob")
} finally { foreach ($p in $all) { try { Stop-HiveTree $p.Id } catch { } } }
Out state_session (Get-HiveKeepaliveState "@T@/state")
Out state_bad ("[" + (Get-HiveKeepaliveState "@T@/state-bad") + "]")
Out state_none ("[" + (Get-HiveKeepaliveState "@T@/state-none") + "]")
Out ready_waiting (Test-KeepaliveRestartReady "waiting" 10 1800)
Out ready_unknown (Test-KeepaliveRestartReady "" 10 1800)
Out ready_session_young (Test-KeepaliveRestartReady "session" 60 1800)
Out ready_session_capped (Test-KeepaliveRestartReady "session" 1800 1800)
PS
sed -e "s#@D@#$(W "$D")#g" -e "s#@T@#$(W "$T")#g" "$T/t.tpl" > "$T/t.ps1"
out=$("$PSH" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(cygpath -w "$T/t.ps1")" 2>&1 | tr -d '\r')
g() { printf '%s\n' "$out" | grep "^$1=" | head -1 | cut -d= -f2-; }
check "all four fakes were running" "$(g spawned)" "True,True,True,True"
check "this install's keepalive for the account is stopped (one tree)" "$(g stopped)" "1"
check "that keepalive is gone" "$(g mine_bob_alive)" "False"
check "another account's keepalive of the same install stays" "$(g mine_alice_alive)" "True"
check "another install's keepalive stays" "$(g other_install_alive)" "True"
check "a non-keepalive script of the same install stays" "$(g status_script_alive)" "True"
check "nothing left to stop the second time" "$(g stopped_again)" "0"
check "state: session" "$(g state_session)" "session"
check "state: garbled file gives empty" "$(g state_bad)" "[]"
check "state: missing file gives empty" "$(g state_none)" "[]"
check "restart ready between passes" "$(g ready_waiting)" "True"
check "restart ready when the state is unknown" "$(g ready_unknown)" "True"
check "restart waits during a pass" "$(g ready_session_young)" "False"
check "restart not held past the cap" "$(g ready_session_capped)" "True"
[ "$fail" -gt 0 ] && printf '%s\n' "$out" | head -30
sleep 0.5; rm -rf "$T" 2>/dev/null
echo "windows-keepalive-restart: $pass passed, $fail failed"
[ "$fail" = 0 ]
