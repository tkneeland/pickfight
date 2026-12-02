<#
.SYNOPSIS
  Retires a game's hive install on this machine once the studio's has taken over (claude-hive #290, the Windows half of
  hive-home-studio.sh): unregisters the game's scheduled tasks for the account and stops its processes (supervisors, voice runner,
  automergers, the always-on session). The studio's tasks replace them; its watchdog restarts msg, voice and the automergers within a
  minute. Reversible: HIVE_HOME_GAME=1 bash tools/agents/hive-install-watchdog.sh <Account> in the game registers its tasks again.
.PARAMETER Account
  GitHub handle (HIVE_ACCOUNT).
.PARAMETER GameRoot
  The game checkout being retired.
.PARAMETER StudioRoot
  The studio checkout that takes over. Nothing is touched unless its "hive AT watchdog" task for the account is registered and not
  disabled (exit 3): a move must never leave this machine with no hive.
.PARAMETER StateDir
  The game's state folder for the account: its wd-*.pid files (pids of daemons just stopped) are removed.
.PARAMETER NoSession
  The studio install was registered with -NoSession (no always-on session task by design). Without it, nothing is touched unless the
  studio's "hive AT session" task (hive-keepalive.ps1 under -StudioRoot) is also registered and not disabled (exit 3): the move must
  never leave this machine with no AT session.
.NOTES
  Tasks are found by the path their action runs, not by name (an older install registered them without the repo in the name), so the
  studio's tasks can never match. This script and its ancestors are never stopped.
#>
param([Parameter(Mandatory = $true)][string]$Account, [Parameter(Mandatory = $true)][string]$GameRoot,
      [Parameter(Mandatory = $true)][string]$StudioRoot, [string]$StateDir = "", [switch]$NoSession)
$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here "hive-common.ps1")
$studioWd = @(Get-HiveTasksFor $Account $StudioRoot | Where-Object { (Get-HiveTaskActionText $_) -match 'hive-watchdog\.ps1' -and "$($_.State)" -ne "Disabled" })
if ($studioWd.Count -eq 0) {
  Write-Host "refusing to retire ${GameRoot}: no enabled studio watchdog task for $Account under $StudioRoot"
  exit 3
}
if (-not $NoSession) {
  $studioSess = @(Get-HiveTasksFor $Account $StudioRoot | Where-Object { (Get-HiveTaskActionText $_) -match 'hive-keepalive\.ps1' -and "$($_.State)" -ne "Disabled" })
  if ($studioSess.Count -eq 0) {
    Write-Host "refusing to retire ${GameRoot}: no enabled studio session task (hive-keepalive.ps1) for $Account under $StudioRoot; the studio install must register one, or pass -NoSession"
    exit 3
  }
}
foreach ($n in @(Remove-HiveTasksFor $Account $GameRoot)) { Write-Host "unregistered task '$n'" }
$stopped = @(Stop-HiveInstallProcs $GameRoot $Account)
Write-Host "stopped $($stopped.Count) process(es) of $GameRoot"
if ($StateDir -and (Test-Path $StateDir)) { Get-ChildItem -Path $StateDir -Filter "wd-*.pid" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue }
exit 0
