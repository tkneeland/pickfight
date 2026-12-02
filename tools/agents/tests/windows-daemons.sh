#!/bin/bash
# Regression test for #289 (Windows only; skipped elsewhere): the watchdog's version restart must stop an install's supervisors and voice
# runner even when their pid file is empty or bare (daemons that predate pid files with identity, #228; Stop-HivePid correctly refuses
# those). Stop-HiveDaemonsByCommandLine finds them by command line. Fake supervisors are real bash.exe started the way hive-start.ps1
# starts them (a launcher bash and its child). Checks: only this install's daemons of the asked kinds are stopped, a daemon of ANOTHER
# checkout is never touched, killing a launcher together with its child does not throw under $ErrorActionPreference = "Stop".
#   bash tools/agents/tests/windows-daemons.sh
D=$(cd "$(dirname "$0")/.." && pwd)
case $(uname -s) in MINGW*|MSYS*|CYGWIN*) ;; *) echo "windows-daemons: SKIP, not Windows"; exit 0;; esac
PSH=$(command -v powershell.exe || command -v pwsh)
[ -n "$PSH" ] || { echo "windows-daemons: SKIP, no PowerShell"; exit 0; }
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-daemons-test.XXXXXX") && [ -d "$T" ] || { echo "windows-daemons: cannot make a scratch dir" >&2; exit 1; }
# a fake install: a supervisor that only sleeps
mk() { mkdir -p "$1/tools/agents/windows"; printf 'sleep 300\n' > "$1/tools/agents/windows/hive-supervise.sh"; }
mk "$T/mine"; mk "$T/other"
MINE=$(cygpath -m "$T/mine/tools/agents"); OTHER=$(cygpath -m "$T/other/tools/agents"); NONE=$(cygpath -m "$T/none/tools/agents"); COMMON=$(cygpath -m "$D/windows/hive-common.ps1")
cat > "$T/t.ps1" <<PS
\$ErrorActionPreference = "Stop"
. "$COMMON"
\$bash = Find-GitBash
\$mine = "$MINE"; \$other = "$OTHER"; \$none = "$NONE"
function Spawn([string]\$agents, [string]\$kind) { Start-Process -FilePath \$bash -ArgumentList @("--login", "\$agents/windows/hive-supervise.sh", \$kind) -WindowStyle Hidden -PassThru }
function Alive(\$p) { [bool](Get-Process -Id \$p.Id -ErrorAction SilentlyContinue) }
function Out(\$k, \$v) { Write-Output "\$k=\$v" }
\$all = @()
try {
  \$voice = Spawn \$mine "voice"; \$beacon = Spawn \$mine "beacon"; \$msg = Spawn \$mine "msg"; \$foreign = Spawn \$other "voice"; \$all += \$voice, \$beacon, \$msg, \$foreign
  Start-Sleep -Seconds 5
  Out procs_found ((Get-HiveDaemonProcs \$mine | ForEach-Object { \$_.Kind } | Sort-Object -Unique) -join ",")
  Out none_found (@(Get-HiveDaemonProcs \$none).Count)
  Out none_stopped (@(Stop-HiveDaemonsByCommandLine \$none).Count)
  Out all_alive_after_none ((Alive \$voice) -and (Alive \$beacon) -and (Alive \$msg) -and (Alive \$foreign))
  \$r1 = @(Stop-HiveDaemonsByCommandLine \$mine @("voice"))
  Out r1 (\$r1 -join ",")
  Start-Sleep -Milliseconds 500
  Out voice_alive (Alive \$voice); Out others_alive_after_voice_only ((Alive \$beacon) -and (Alive \$msg)); Out foreign_alive (Alive \$foreign)
  \$r2 = @(Stop-HiveDaemonsByCommandLine \$mine)
  Out r2 ((\$r2 | Sort-Object) -join ",")
  Start-Sleep -Milliseconds 500
  Out beacon_alive_after_all (Alive \$beacon); Out msg_alive_after_all (Alive \$msg); Out foreign_alive_after_all (Alive \$foreign)
  Out r3_count (@(Stop-HiveDaemonsByCommandLine \$mine).Count)
} finally {
  foreach (\$p in \$all) { try { Stop-HiveTree \$p.Id } catch { } }
}
PS
out=$("$PSH" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(cygpath -w "$T/t.ps1")" 2>&1 | tr -d '\r')
g() { printf '%s\n' "$out" | grep "^$1=" | head -1 | cut -d= -f2-; }
check "this install's daemons are found by command line (not the other checkout's kinds twice)" "$(g procs_found)" "beacon,msg,voice"
check "an install with no daemons: nothing found, nothing stopped" "$(g none_found)$(g none_stopped)" "00"
check "...and nothing else was touched" "$(g all_alive_after_none)" "True"
check "only the asked kind is stopped" "$(g r1)" "voice"
check "the stopped voice supervisor is dead" "$(g voice_alive)" "False"
check "other kinds survive a voice-only stop" "$(g others_alive_after_voice_only)" "True"
check "a daemon of another checkout is never touched" "$(g foreign_alive)$(g foreign_alive_after_all)" "TrueTrue"
check "no kinds given: every remaining kind of this install is stopped" "$(g r2)" "beacon,msg"
check "...and they are dead" "$(g beacon_alive_after_all)$(g msg_alive_after_all)" "FalseFalse"
check "nothing left: nothing stopped" "$(g r3_count)" "0"
[ "$fail" -gt 0 ] && printf '%s\n' "$out" | head -30
sleep 0.5; rm -rf "$T" 2>/dev/null
echo "windows-daemons: $pass passed, $fail failed"
[ "$fail" = 0 ]
