<#
.SYNOPSIS
  Stops the watchers started by hive-start.ps1 (the supervisor and everything it spawned).
#>
param([Parameter(Mandatory = $true)][string]$Account)
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here "hive-common.ps1")
$stateDir = Get-HiveStateDir (Find-GitBash) $here $Account
foreach ($kind in @("triage", "automerge", "beacon", "msg", "voice")) {
  $pidFile = Join-Path $stateDir "$kind.pid"
  if (-not (Test-Path $pidFile)) { Write-Host "$kind : no pid file"; continue }
  $id = Stop-HivePid $pidFile "bash"   # only a pid whose name and start time match; /T kills the child bash/gh/sleep too
  if ($id) { Write-Host "$kind : stopped (pid $id)" } else { Write-Host "$kind : not running" }
}
# a killed hive-automerge.sh leaves its lock file behind; the next run sees the dead pid and ignores it
# msys forks are not always children in the Windows process tree, so taskkill /T can miss a running watcher: sweep any
# leftover watcher or supervisor started from THIS repo's scripts (another game's hive on this machine keeps running).
$repo = Split-Path -Leaf (Resolve-Path (Join-Path $here "..\..\..")).Path
$rx = "[\\/]" + [regex]::Escape($repo) + "[\\/]tools[\\/]agents[\\/]"
$procs = @(Get-CimInstance Win32_Process)
$ours = @($procs | Where-Object { $_.Name -eq "bash.exe" -and $_.CommandLine -match ($rx + '(windows[\\/])?hive-(supervise|triage-watch|automerge|beacon|msg)\.sh') })
$ourIds = @($ours | ForEach-Object { $_.ProcessId })
# the channel listener's curl.exe is a native process outside the msys process group, and its URL comes in on stdin
# (curl -K -), so it is found by its parent: one of this repo's watcher shells
$procs | Where-Object { $_.Name -eq "curl.exe" -and $ourIds -contains $_.ParentProcessId } |
  ForEach-Object { Stop-HiveProc $_.ProcessId; Write-Host "swept channel listener curl (pid $($_.ProcessId))" }
$ours | ForEach-Object { Stop-HiveTree $_.ProcessId; Write-Host "swept leftover watcher (pid $($_.ProcessId))" }
# the hub voice runner is a native node.exe, also outside the msys process group
$procs | Where-Object { $_.Name -eq "node.exe" -and $_.CommandLine -match ($rx + 'hive-voice\.mjs') } |
  ForEach-Object { Stop-HiveProc $_.ProcessId; Write-Host "swept voice runner (pid $($_.ProcessId))" }
# the always-on AT session (hive-keepalive.ps1) and the claude it spawned. The "hive AT session (<repo>, <handle>)" task restarts
# the keepalive within 5 minutes; to stop it for good, unregister that task (see README).
foreach ($k in @("keepalive.pid", "keepalive-claude.pid")) {
  $f = Join-Path $stateDir $k
  if (-not (Test-Path $f)) { continue }
  # both files carry start ticks; a stale or recycled pid is removed, never killed
  if ($k -eq "keepalive.pid") { $id = Stop-HivePid $f "powershell"; if (-not $id) { $id = Stop-HivePid $f "pwsh" } }
  else { $id = Stop-HivePid $f "*" }
  if ($id) { Write-Host "$k : stopped (pid $id)" }
}
