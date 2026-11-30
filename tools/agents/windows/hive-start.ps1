<#
.SYNOPSIS
  Starts the AT-mode watchers as hidden background processes via Git Bash (the Windows stand-in for `screen`).
.PARAMETER Account
  GitHub handle (HIVE_ACCOUNT); tools\agents\accounts\<Account>.conf must exist.
.PARAMETER Only
  triage, automerge, beacon, msg, voice, or both (default: all five; voice exits at once without HUB_URL).
.NOTES
  State, pid files and logs live in the folder hive-env.sh calls HIVE_STATE (%USERPROFILE%\.claude\hive\<repo>\<Account>).
  Safe to re-run: a watcher that is already running is left alone. In SINGLE_ACCOUNT mode beacon and msg exit at once.
  HIVE_NO_START=1 in the environment starts nothing (for tests).
  Run with: powershell -ExecutionPolicy Bypass -File hive-start.ps1 -Account <handle>
#>
param(
  [Parameter(Mandatory = $true)][string]$Account,
  [ValidateSet("both", "triage", "automerge", "beacon", "msg", "voice")][string]$Only = "both"
)
$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
# CRLF checkout (#226): bash cannot source a CRLF hive-env.sh, so every daemon would die with only a line in *-supervisor.err.
$envFile = Join-Path (Split-Path -Parent $here) "hive-env.sh"
if ((Test-Path $envFile) -and ([System.IO.File]::ReadAllText($envFile).Contains("`r"))) {
  throw "$envFile has CRLF line endings (git autocrlf on Windows), so the hive daemons cannot start. Fix: add 'tools/agents/** text eol=lf' to .gitattributes, then run: git add --renormalize . ; git checkout -- tools/agents"
}
. (Join-Path $here "hive-common.ps1")
$bash = Find-GitBash
$sup = (Join-Path $here "hive-supervise.sh").Replace("\", "/")
if ($env:HIVE_NO_START) { Write-Host "HIVE_NO_START set: nothing started"; exit 0 }
$stateDir = Get-HiveStateDir $bash $here $Account
$env:HIVE_ACCOUNT = $Account

foreach ($kind in @("triage", "automerge", "beacon", "msg", "voice")) {
  if ($Only -ne "both" -and $Only -ne $kind) { continue }
  $pidFile = Join-Path $stateDir "$kind.pid"
  $lock = if ($kind -eq "msg") { "msg-run.pid" } else { "supervise-$kind.pid" }
  if (Test-HiveRunning $pidFile $lock $bash $here $stateDir "bash") { Write-Host "$kind already running"; continue }
  $p = Start-Process -FilePath $bash -ArgumentList @("--login", $sup, $kind) -WindowStyle Hidden -PassThru `
    -RedirectStandardOutput (Join-Path $stateDir "$kind-supervisor.out") -RedirectStandardError (Join-Path $stateDir "$kind-supervisor.err")
  Write-HivePid $pidFile $p
  Write-Host "$kind started (pid $($p.Id)) for $Account; state in $stateDir"
}
