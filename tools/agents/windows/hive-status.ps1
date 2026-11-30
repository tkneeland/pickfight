<#
.SYNOPSIS
  Shows whether the AT watchers are running and what the triage watcher last woke for.
  Exit code 10 while the triage watcher has a wake line that has not been acknowledged.
.PARAMETER Ack
  Mark the current triage wake line as handled.
#>
param([Parameter(Mandatory = $true)][string]$Account, [switch]$Ack)
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here "hive-common.ps1")
$stateDir = Get-HiveStateDir (Find-GitBash) $here $Account
foreach ($kind in @("triage", "automerge", "beacon", "msg", "voice")) {
  $pidFile = Join-Path $stateDir "$kind.pid"
  $state = "stopped"
  if (Test-Path $pidFile) {
    $proc = Get-HivePidProc $pidFile "bash"
    if ($proc) { $state = "running (pid $($proc.Id))" } else { $state = "dead (stale pid file)" }
  }
  Write-Host ("{0,-10} {1}" -f $kind, $state)
  $sf = Join-Path $stateDir "$kind-status.json"
  if (Test-Path $sf) { $s = Get-Content $sf -Raw | ConvertFrom-Json; Write-Host ("           last: {0} {1} at {2}" -f $s.state, $s.line, $s.at) }
}
$kpid = Join-Path $stateDir "keepalive.pid"
$kstate = "stopped"
if (Test-Path $kpid) {
  $kp = Get-HivePidProc $kpid "powershell"
  if (-not $kp) { $kp = Get-HivePidProc $kpid "pwsh" }
  if ($kp) { $kstate = "running (pid $($kp.Id))" } else { $kstate = "dead (stale pid file)" }
}
Write-Host ("{0,-10} {1}" -f "keepalive", $kstate)
$ksf = Join-Path $stateDir "keepalive-status.json"
if (Test-Path $ksf) { $ks = Get-Content $ksf -Raw | ConvertFrom-Json; Write-Host ("           last: {0} {1} at {2}" -f $ks.state, $ks.line, $ks.at) }
$wake = Join-Path $stateDir "triage-wake.txt"
$ackf = Join-Path $stateDir "triage-wake.acked"
$rc = 0
if (Test-Path $wake) {
  $w = (Get-Content $wake -Raw).Trim()
  $acked = if (Test-Path $ackf) { (Get-Content $ackf -Raw).Trim() } else { "" }
  if ($w -ne $acked) { Write-Host "WAKE (needs Claude): $w"; $rc = 10 } else { Write-Host "wake line already handled: $w" }
  if ($Ack) { Set-Content -Path $ackf -Value $w; $rc = 0 }
} else { Write-Host "no triage wake line yet" }
Write-Host "logs: $stateDir (automerge.log, triage-wake.log, triage-watch.err)"
exit $rc
