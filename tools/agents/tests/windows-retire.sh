#!/bin/bash
# Test for #290 (Windows only; skipped elsewhere): retiring a game's hive install once the studio's has taken over.
# Scheduled-task cmdlets are replaced by fakes, so this registers NO real task (see #296). Checks:
#  - tasks are found by the path their action runs plus the account, never by name: the game's three tasks and a legacy-named one go;
#    another account's task, another game's, the studio's and a non-hive task stay;
#  - hive-retire-game.ps1 refuses (exit 3, nothing removed) without an enabled studio watchdog task or without an enabled studio
#    session task (unless -NoSession), and retires with both;
#  - the game's daemons are stopped by command line (a worker script such as hive-ship.sh under the game root is not), the studio's are not, and this process's own ancestors (the move runs from the
#    game's own watchdog) are never stopped;
#  - Test-HomeStudioDue (the watchdog's trigger) and Get-HiveConfValue.
#   bash tools/agents/tests/windows-retire.sh
D=$(cd "$(dirname "$0")/.." && pwd)
case $(uname -s) in MINGW*|MSYS*|CYGWIN*) ;; *) echo "windows-retire: SKIP, not Windows"; exit 0;; esac
PSH=$(command -v powershell.exe || command -v pwsh)
[ -n "$PSH" ] || { echo "windows-retire: SKIP, no PowerShell"; exit 0; }
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-retire-test.XXXXXX") && [ -d "$T" ] || { echo "windows-retire: cannot make a scratch dir" >&2; exit 1; }
# a fake install: its voice supervisor runs $INNER_PS (when set) and then sleeps; every other kind only sleeps
mk() {
  mkdir -p "$1/tools/agents/windows"
  printf '%s\n' 'sleep 300' > "$1/tools/agents/hive-ship.sh"
  printf '%s\n' 'sleep 300' > "$1/tools/agents/hive-automerge.sh"
  printf '%s\n' 'sleep 300' > "$1/tools/agents/hive-msg.sh"
  printf '%s\n' 'case $1 in voice) [ -n "$INNER_PS" ] && powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$INNER_PS"; sleep 300;; *) sleep 300;; esac' > "$1/tools/agents/windows/hive-supervise.sh"
}
mk "$T/game"; mk "$T/studio"
W() { cygpath -m "$1"; }
printf 'REPO="tkneeland/derelict"   # the game\nSTUDIO_REPO=tkneeland/studio\nHIVE_HOME_GAME=1 # keep\nOTHER=x\n' > "$T/hive.conf"
cat > "$T/inner.ps1" <<PS
\$ErrorActionPreference = "Stop"
. "$(W "$D/windows/hive-common.ps1")"
\$stopped = @(Stop-HiveInstallProcs "$(W "$T/game")" "bob")
Set-Content -Path "$(W "$T/inner.out")" -Value (\$stopped -join ",")
PS
cat > "$T/t.ps1" <<PS
\$ErrorActionPreference = "Stop"
. "$(W "$D/windows/hive-common.ps1")"
\$bash = Find-GitBash
\$game = "$(W "$T/game")"; \$studio = "$(W "$T/studio")"; \$other = "C:/x/other"
function Out(\$k, \$v) { Write-Output "\$k=\$v" }
function Alive(\$p) { [bool](Get-Process -Id \$p.Id -ErrorAction SilentlyContinue) }
# ---- fake scheduled tasks
function New-Task(\$name, \$script, \$acct, \$root, \$state = "Ready") {
  \$a1 = "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File \`"\$root\tools\agents\windows\\\$script\`" -Account \$acct"
  [pscustomobject]@{ TaskName = \$name; State = \$state; Actions = @([pscustomobject]@{ Execute = "conhost.exe"; Arguments = \$a1 }) }
}
function Reset-Tasks([string]\$studioState = "Ready", [bool]\$withStudio = \$true, [bool]\$withSession = \$true, [string]\$sessState = "Ready") {
  \$global:stoppedTasks = @(); \$global:removedTasks = @()
  \$gw = \$game.Replace("/", "\"); \$sw = \$studio.Replace("/", "\"); \$ow = \$other.Replace("/", "\")
  \$global:tasks = @(
    (New-Task "hive AT watchers (game, bob)" "hive-start.ps1" "bob" \$gw),
    (New-Task "hive AT watchdog (game, bob)" "hive-watchdog.ps1" "bob" \$gw),
    (New-Task "hive AT session (game, bob)" "hive-keepalive.ps1" "bob" \$gw "Running"),
    (New-Task "hive AT watchers (bob)" "hive-start.ps1" "bob" \$game),
    (New-Task "hive AT watchers (game, alice)" "hive-start.ps1" "alice" \$gw),
    (New-Task "hive AT watchdog (other, bob)" "hive-watchdog.ps1" "bob" \$ow),
    (New-Task "Unrelated backup" "hive-start.ps1" "bob" \$gw))
  if (\$withStudio) { \$global:tasks += (New-Task "hive AT watchdog (studio, bob)" "hive-watchdog.ps1" "bob" \$sw \$studioState) }
  if (\$withSession) { \$global:tasks += (New-Task "hive AT session (studio, bob)" "hive-keepalive.ps1" "bob" \$sw \$sessState) }
}
function Get-ScheduledTask { \$global:tasks }
function Stop-ScheduledTask { [CmdletBinding()] param([string]\$TaskName) \$global:stoppedTasks += \$TaskName }
function Unregister-ScheduledTask { [CmdletBinding()] param([string]\$TaskName, [switch]\$Confirm) \$global:removedTasks += \$TaskName; \$global:tasks = @(\$global:tasks | Where-Object { \$_.TaskName -ne \$TaskName }) }
Reset-Tasks
Out found ((Get-HiveTasksFor "bob" \$game | ForEach-Object { \$_.TaskName } | Sort-Object) -join "|")
Out removed ((Remove-HiveTasksFor "bob" \$game | Sort-Object) -join "|")
Out left ((\$global:tasks | ForEach-Object { \$_.TaskName } | Sort-Object) -join "|")
Out stopped_running (\$global:stoppedTasks -contains "hive AT session (game, bob)")
# ---- hive-retire-game.ps1 (the fakes above are inherited by the script)
\$retire = "$(W "$D/windows/hive-retire-game.ps1")"
Reset-Tasks "Disabled"; \$o1 = & \$retire -Account bob -GameRoot \$game -StudioRoot \$studio 2>&1; Out refuse_disabled_rc \$LASTEXITCODE; Out refuse_disabled_removed (@(\$global:removedTasks).Count)
Reset-Tasks "Ready" \$false; \$o2 = & \$retire -Account bob -GameRoot \$game -StudioRoot \$studio 2>&1; Out refuse_none_rc \$LASTEXITCODE; Out refuse_none_removed (@(\$global:removedTasks).Count)
Reset-Tasks "Ready" \$true \$false; \$o4 = & \$retire -Account bob -GameRoot \$game -StudioRoot \$studio 2>&1; Out refuse_nosess_rc \$LASTEXITCODE; Out refuse_nosess_removed (@(\$global:removedTasks).Count)
Reset-Tasks "Ready" \$true \$true "Disabled"; \$o5 = & \$retire -Account bob -GameRoot \$game -StudioRoot \$studio 2>&1; Out refuse_sessdis_rc \$LASTEXITCODE; Out refuse_sessdis_removed (@(\$global:removedTasks).Count)
Reset-Tasks "Ready" \$true \$false; \$o6 = & \$retire -Account bob -GameRoot \$game -StudioRoot \$studio -NoSession 2>&1; Out nosession_rc \$LASTEXITCODE; Out nosession_removed (@(\$global:removedTasks).Count)
Reset-Tasks "Ready"; \$o3 = & \$retire -Account bob -GameRoot \$game -StudioRoot \$studio 2>&1; Out retire_rc \$LASTEXITCODE
Out retire_removed (@(\$global:removedTasks).Count)
Out retire_studio_kept ((\$global:tasks | ForEach-Object { \$_.TaskName }) -contains "hive AT watchdog (studio, bob)")
# ---- processes: the game's sibling supervisor dies, the studio's does not, our ancestors never do
\$env:INNER_PS = "$(W "$T/inner.ps1")"
function Spawn([string]\$root, [string]\$kind) { Start-Process -FilePath \$bash -ArgumentList @("--login", "\$root/tools/agents/windows/hive-supervise.sh", \$kind) -WindowStyle Hidden -PassThru }
\$all = @()
try {
  # everything else first: the voice supervisor (the caller's ancestor) runs its stopper as soon as it starts
  \$sib = Spawn \$game "msg"; \$stud = Spawn \$studio "beacon"; \$all += \$sib, \$stud
  \$ship = Start-Process -FilePath \$bash -ArgumentList @("--login", "\$game/tools/agents/hive-ship.sh", "42") -WindowStyle Hidden -PassThru; \$all += \$ship
  # daemons an MSYS bash started carry /c/Users/... (not C:/Users/...) in their command line: still found (2026-12-02: a live move left them)
  \$gm = "$(W "$T/game" | sed -E 's#^([A-Za-z]):#/\L\1#')"; \$sm = "$(W "$T/studio" | sed -E 's#^([A-Za-z]):#/\L\1#')"
  \$am = Start-Process -FilePath \$bash -ArgumentList @("--login", "\$gm/tools/agents/hive-automerge.sh") -WindowStyle Hidden -PassThru
  \$ml = Start-Process -FilePath \$bash -ArgumentList @("--login", "\$gm/tools/agents/hive-msg.sh", "listen") -WindowStyle Hidden -PassThru
  \$sa = Start-Process -FilePath \$bash -ArgumentList @("--login", "\$sm/tools/agents/hive-automerge.sh") -WindowStyle Hidden -PassThru; \$all += \$am, \$ml, \$sa
  Start-Sleep -Seconds 2
  \$anc = Spawn \$game "voice"; \$all += \$anc
  \$deadline = (Get-Date).AddSeconds(40); while (-not (Test-Path "$(W "$T/inner.out")") -and (Get-Date) -lt \$deadline) { Start-Sleep -Milliseconds 300 }
  Start-Sleep -Seconds 1
  \$listed = @((Get-Content "$(W "$T/inner.out")" -ErrorAction SilentlyContinue) -split ",")
  Out inner_ran (Test-Path "$(W "$T/inner.out")")
  Out msys_game_stopped ((-not (Alive \$am)) -and (-not (Alive \$ml))); Out msys_game_listed ((\$listed -contains "\$(\$am.Id)") -and (\$listed -contains "\$(\$ml.Id)")); Out msys_studio_alive (Alive \$sa)
  Out ship_alive (Alive \$ship); Out ship_listed (\$listed -contains "\$(\$ship.Id)")
  Out ancestor_alive (Alive \$anc); Out sibling_alive (Alive \$sib); Out studio_proc_alive (Alive \$stud)
  Out sibling_listed (\$listed -contains "\$(\$sib.Id)")
  Out ancestor_listed (\$listed -contains "\$(\$anc.Id)")
} finally { foreach (\$p in \$all) { try { Stop-HiveTree \$p.Id } catch { } } }
# ---- the watchdog's trigger and conf parsing
function Due(\$repo, \$studioRepo, \$hg, \$run, \$since) { Test-HomeStudioDue \$repo \$studioRepo \$hg \$run \$since 1800 }
Out due_first (Due "a/game" "a/studio" "" \$false \$null)
Out due_old (Due "a/game" "a/studio" "" \$false 4000)
Out due_recent (Due "a/game" "a/studio" "" \$false 100)
Out due_running (Due "a/game" "a/studio" "" \$true \$null)
Out due_is_studio (Due "A/Studio" "a/studio" "" \$false \$null)
Out due_no_studio (Due "a/game" "" "" \$false \$null)
Out due_home_game (Due "a/game" "a/studio" "1" \$false \$null)
\$c = "$(W "$T/hive.conf")"
Out conf_repo (Get-HiveConfValue \$c "REPO"); Out conf_studio (Get-HiveConfValue \$c "STUDIO_REPO"); Out conf_home (Get-HiveConfValue \$c "HIVE_HOME_GAME"); Out conf_missing (Get-HiveConfValue \$c "NOPE"); Out conf_nofile (Get-HiveConfValue "$(W "$T/none.conf")" "REPO")
PS
out=$("$PSH" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(cygpath -w "$T/t.ps1")" 2>&1 | tr -d '\r')
g() { printf '%s\n' "$out" | grep "^$1=" | head -1 | cut -d= -f2-; }
check "tasks found by path+account (incl. legacy name, forward-slash path)" "$(g found)" "hive AT session (game, bob)|hive AT watchdog (game, bob)|hive AT watchers (bob)|hive AT watchers (game, bob)"
check "those are the ones removed" "$(g removed)" "hive AT session (game, bob)|hive AT watchdog (game, bob)|hive AT watchers (bob)|hive AT watchers (game, bob)"
check "other account, other game, studio and non-hive tasks stay" "$(g left)" "hive AT session (studio, bob)|hive AT watchdog (other, bob)|hive AT watchdog (studio, bob)|hive AT watchers (game, alice)|Unrelated backup"
check "a running task is stopped before it is unregistered" "$(g stopped_running)" "True"
check "disabled studio watchdog: refuse, nothing removed" "$(g refuse_disabled_rc)/$(g refuse_disabled_removed)" "3/0"
check "no studio watchdog task: refuse, nothing removed" "$(g refuse_none_rc)/$(g refuse_none_removed)" "3/0"
check "no studio session task: refuse, nothing removed" "$(g refuse_nosess_rc)/$(g refuse_nosess_removed)" "3/0"
check "disabled studio session task: refuse, nothing removed" "$(g refuse_sessdis_rc)/$(g refuse_sessdis_removed)" "3/0"
check "-NoSession: retires without a studio session task" "$(g nosession_rc)/$(g nosession_removed)" "0/4"
check "enabled studio watchdog and session: retire succeeds, the game's 4 tasks go" "$(g retire_rc)/$(g retire_removed)" "0/4"
check "retire leaves the studio's task" "$(g retire_studio_kept)" "True"
check "Stop-HiveInstallProcs ran from inside the game's own process tree" "$(g inner_ran)" "True"
check "a sibling process of the game is stopped" "$(g sibling_alive)$(g sibling_listed)" "FalseTrue"
check "the caller's ancestors are never stopped" "$(g ancestor_alive)$(g ancestor_listed)" "TrueFalse"
check "a worker script (fake hive-ship.sh) under the game root survives" "$(g ship_alive)$(g ship_listed)" "TrueFalse"
check "MSYS-form (/c/Users/...) daemons of the game (automerge, msg listen) are stopped" "$(g msys_game_stopped)$(g msys_game_listed)" "TrueTrue"
check "the studio's MSYS-form daemon is untouched" "$(g msys_studio_alive)" "True"
check "the studio's process is untouched" "$(g studio_proc_alive)" "True"
check "move due: never tried" "$(g due_first)" "True"
check "move due: last try older than 30 min" "$(g due_old)" "True"
check "move not due: tried 100 s ago" "$(g due_recent)" "False"
check "move not due: already running" "$(g due_running)" "False"
check "move not due: this IS the studio (case-insensitive)" "$(g due_is_studio)" "False"
check "move not due: no studio set" "$(g due_no_studio)" "False"
check "move not due: HIVE_HOME_GAME=1" "$(g due_home_game)" "False"
check "conf: REPO without quotes and comment" "$(g conf_repo)" "tkneeland/derelict"
check "conf: STUDIO_REPO" "$(g conf_studio)" "tkneeland/studio"
check "conf: HIVE_HOME_GAME with trailing comment" "$(g conf_home)" "1"
check "conf: missing key and missing file give empty" "$(g conf_missing)|$(g conf_nofile)" "|"
[ "$fail" -gt 0 ] && printf '%s\n' "$out" | head -40
sleep 0.5; rm -rf "$T" 2>/dev/null
echo "windows-retire: $pass passed, $fail failed"
[ "$fail" = 0 ]
