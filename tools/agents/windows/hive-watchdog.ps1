<#
.SYNOPSIS
  One watchdog tick for Windows (claude-hive #121), zero tokens: the twin of hive-watchdog.sh. hive-install-task.ps1 runs it every minute.
  It reads the studio's project stack through Git Bash (hive-stack.sh list: STUDIO_REPO's hive/projects.conf plus this install's
  own repo) and starts what is missing, as hidden background processes:
  - beacon (USAGE + TM tick; without it a headless machine never ticks), msg and voice supervisors of this install (hive-start.ps1 -Only msg / voice; both exit on their own where they do not apply);
  - one automerger per stacked repo, only while this account is the triagemaster (hive.md rule 7): started when it takes the
    role, stopped within a minute when the role moves or the repo leaves the stack. A repo with its own hive beside this
    checkout (hive.conf, tools/agents, this account's conf) runs that hive's hive-supervise.sh automerge; any other stacked
    repo runs hive-automerge-stack.sh <owner/repo> (gh only).
  - a channel listener per stacked repo that has no hive install of its own (claude-hive itself, the studio repo), only while this
    account is the triagemaster and ~\.claude\hive\<owner>__<repo>\<Account>\msg.conf has a topic: hive-supervise.sh msg with
    HIVE_MSG_LISTEN_ONLY=1 on that state dir, its wake lines going to this install's msg-wake.txt, so the TM session wakes on
    ASKs the hub's hive tab relays. Pid files wd-chan-<repo>.pid. The topic is created by hand and never by this script.
  The always-on session is the separate "hive AT session" task (hive-keepalive.ps1); keep-awake is set by hive-install-task.ps1.
  Pid files wd-automerge-<repo>.pid in the account's state dir record what this started. HIVE_NO_START=1 starts and stops nothing.
.PARAMETER Account
  GitHub handle (HIVE_ACCOUNT); tools\agents\accounts\<Account>.conf must exist.
#>
param([Parameter(Mandatory = $true)][string]$Account)
$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here "hive-common.ps1")
$bash = Find-GitBash
$root = (Resolve-Path (Join-Path $here "..\..\..")).Path
$agents = (Split-Path -Parent $here).Replace("\", "/")
$env:HIVE_ACCOUNT = $Account
$stateDir = Get-HiveStateDir $bash $here $Account
$checkouts = if ($env:HIVE_CHECKOUT_DIR) { $env:HIVE_CHECKOUT_DIR } else { Split-Path -Parent $root }
function Invoke-Bash([string]$cmd) { & $bash --login -c $cmd 2>$null }
function Test-Pid([string]$file, [string]$lock = "") { return Test-HiveRunning $file $lock $bash $here $stateDir "bash" }
function Stop-Pid([string]$file) { [void](Stop-HivePid $file "bash") }

$repos = @(Invoke-Bash "bash '$agents/hive-stack.sh' list" | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match "/" })
$rootU = $root.Replace("\", "/")
$tm = (Invoke-Bash "cd '$rootU' && . tools/agents/hive-env.sh >/dev/null 2>&1; hive_is_triagemaster && echo 1" | Select-Object -Last 1) -eq "1"
if ($env:HIVE_NO_START) { Write-Host "HIVE_NO_START set: nothing started"; exit 0 }

# Self-update pull (2026-12-02): the watchdog pulls its own idle checkout every WATCHDOG_PULL_SECS (default 300), as hive-watchdog.sh does, so
# self-update never depends on a keepalive running current code (a keepalive older than Update-Repo never pulled). Idle-only, 60 s bound;
# a pull that brings a new MANIFEST version is picked up by the restart just below.
$pullEvery = if ($env:WATCHDOG_PULL_SECS -match '^\d+$') { [int]$env:WATCHDOG_PULL_SECS } else { 300 }
$pullMark = Join-Path $stateDir ".watchdog-pull-tried"
$pullSince = $null; if (Test-Path $pullMark) { $pullSince = [double]((Get-Date) - (Get-Item $pullMark).LastWriteTime).TotalSeconds }
if (Test-PullDue $pullSince $pullEvery) {
  Set-Content -Path $pullMark -Value (Get-Date -Format s)
  $pr = Invoke-IdlePull $root $bash (Join-Path $here "..\hive-env.sh")
  if ($pr -ne "busy") { Write-Host "checkout pull: $pr" }
}

# Self-update restart (2026-12-01): the keepalive pulls the idle checkout; when tools/agents/MANIFEST names a new claude-hive version,
# this account's beacon, msg, voice and merger supervisors are stopped so the starts below run the new code (the session restarts
# itself onto new rules or code at its next pass: hive-keepalive.ps1). The version last started is kept in watchdog-hive-version.
$verLine = Select-String -Path (Join-Path $root "tools\agents\MANIFEST") -Pattern '^# claude-hive (\S+)' -ErrorAction SilentlyContinue | Select-Object -First 1
$ver = if ($verLine) { $verLine.Matches[0].Groups[1].Value } else { "" }
$verFile = Join-Path $stateDir "watchdog-hive-version"
$prevVer = if (Test-Path $verFile) { (Get-Content $verFile -Raw).Trim() } else { "" }
if ($ver -and $ver -ne $prevVer) {   # no record yet (first run on this code) counts as new: supervisors may predate it
  foreach ($kind in @("beacon", "msg", "voice", "automerge")) { $f = Join-Path $stateDir "$kind.pid"; if (Test-Path $f) { Stop-Pid $f } }
  Get-ChildItem -Path $stateDir -Filter "wd-*.pid" -ErrorAction SilentlyContinue | ForEach-Object { Stop-Pid $_.FullName }
  # (#289) the pid files only reach a daemon that wrote one with identity (#228). A supervisor older than that has an empty or bare file,
  # which Stop-Pid rightly will not kill, so a pre-#185 voice runner stayed on the air for hours after a pull and the hub never saw this
  # machine's TM tick. Also stop this install's daemons by command line (its own windows/hive-supervise.sh <kind>, node on its
  # hive-voice.mjs); the starts below and the watchers task bring them back on the new code.
  [void](Stop-HiveDaemonsByCommandLine (Split-Path -Parent $here) @("beacon", "msg", "voice", "automerge"))
  Write-Host "hive code $(if ($prevVer) { $prevVer } else { "unknown" }) -> $ver : restarted this account's daemons on it"
}
if ($ver) { Set-Content -Path $verFile -Value $ver -NoNewline }

# The keepalive reads its script once and loops, so a new version never reaches it (2026-12-02: a keepalive from 11-17 still ran code from
# before Update-Repo). On a version change mark a restart; it happens between passes (keepalive-status.json "waiting"), or after
# 30 minutes regardless. It stops this install's keepalive tree; the session task (every 5 minutes) starts it fresh on the new code.
$kaPend = Join-Path $stateDir ".keepalive-restart-pending"
if ($ver -and $ver -ne $prevVer) { Set-Content -Path $kaPend -Value (Get-Date -Format s) }
if (Test-Path $kaPend) {
  $kaAge = [double]((Get-Date) - (Get-Item $kaPend).LastWriteTime).TotalSeconds
  if (Test-KeepaliveRestartReady (Get-HiveKeepaliveState $stateDir) $kaAge 1800) {
    $kaN = Stop-HiveKeepalive (Split-Path -Parent $here) $Account
    Remove-Item $kaPend -Force -ErrorAction SilentlyContinue
    if ($kaN -gt 0) { Write-Host "stopped the keepalive for the new hive code (the session task starts it again within 5 minutes)" }
  }
}

foreach ($kind in @("beacon", "msg", "voice")) { & (Join-Path $here "hive-start.ps1") -Account $Account -Only $kind | Out-Null }

# Studio home (#290, the twin of home_studio() in hive-watchdog.sh): while this install is a game whose hive.conf names a studio, move the
# machine's hive to the studio checkout (hive-home-studio.sh: studio tasks registered, then this game's tasks and processes retired).
# Tried at most every 30 min (HOME_STUDIO_SECS), detached, never twice at once. The script decides for itself (exit 3: the studio has no
# hive install yet) and is a no-op once moved; after the move this game's watchdog task is gone, so this ends by itself.
# HIVE_HOME_GAME=1 (env or hive.conf) keeps the machine on its game.
$homeScript = Join-Path (Split-Path -Parent $here) "hive-home-studio.sh"
if (Test-Path $homeScript) {
  $conf = Join-Path $root "hive.conf"
  $homeGame = if ($env:HIVE_HOME_GAME) { $env:HIVE_HOME_GAME } else { Get-HiveConfValue $conf "HIVE_HOME_GAME" }
  $mark = Join-Path $stateDir ".home-studio-tried"
  $homeEvery = if ($env:HOME_STUDIO_SECS -match '^\d+$') { [int]$env:HOME_STUDIO_SECS } else { 1800 }
  $homeRunning = [bool](Get-CimInstance Win32_Process -Filter "Name = 'bash.exe'" -ErrorAction SilentlyContinue | Where-Object { "$($_.CommandLine)" -match 'hive-home-studio\.sh' } | Select-Object -First 1)
  $since = $null; if (Test-Path $mark) { $since = [double]((Get-Date) - (Get-Item $mark).LastWriteTime).TotalSeconds }
  if (Test-HomeStudioDue (Get-HiveConfValue $conf "REPO") (Get-HiveConfValue $conf "STUDIO_REPO") "$homeGame" $homeRunning $since $homeEvery) {
    Set-Content -Path $mark -Value (Get-Date -Format s)
    [void](Start-Process -FilePath $bash -ArgumentList @("--login", "$agents/hive-home-studio.sh", $Account) -WindowStyle Hidden -PassThru `
      -RedirectStandardOutput (Join-Path $stateDir "home-studio.out") -RedirectStandardError (Join-Path $stateDir "home-studio.err"))
    Write-Host "started the move to the studio checkout (hive-home-studio.sh)"
  }
}

$names = @($repos | ForEach-Object { ($_ -split "/")[-1] })
# a repo that left the stack: stop its merger
Get-ChildItem -Path $stateDir -Filter "wd-automerge-*.pid" -ErrorAction SilentlyContinue | ForEach-Object {
  $n = $_.BaseName.Substring("wd-automerge-".Length)
  if ($names -notcontains $n) { Stop-Pid $_.FullName; Write-Host "stopped the automerger of $n (no longer in the stack)" }
}
foreach ($repo in $repos) {
  $n = ($repo -split "/")[-1]
  $pidFile = Join-Path $stateDir "wd-automerge-$n.pid"
  if (-not $tm) { if (Test-Path $pidFile) { Stop-Pid $pidFile; Write-Host "stopped the automerger of $repo (not the triagemaster)" }; continue }
  if (Test-Pid $pidFile) { continue }
  # hive-start.ps1 runs this install's own automerger as automerge.pid, and its supervisor holds supervise-automerge.pid: a copy
  # started here would exit on that lock and be relaunched every minute (#228). Running either way means leave it.
  $self0 = (Invoke-Bash "cd '$rootU' && . tools/agents/hive-env.sh >/dev/null 2>&1; echo `$REPO" | Select-Object -Last 1)
  if ($repo -ieq "$self0" -and (Test-Pid (Join-Path $stateDir "automerge.pid") "supervise-automerge.pid")) { continue }
  $own = Join-Path $checkouts $n
  $hasHive = (Test-Path (Join-Path $own "hive.conf")) -and (Test-Path (Join-Path $own "tools\agents\windows\hive-supervise.sh")) -and
    ((Test-Path (Join-Path $own "tools\agents\accounts\$Account.conf")) -or (Test-Path (Join-Path $HOME ".claude\hive\studio\accounts\$Account.conf")))
  if (-not $hasHive -and $root -ne $own) {
    # the install's own repo is always run from this checkout
    $self = (Invoke-Bash "cd '$rootU' && . tools/agents/hive-env.sh >/dev/null 2>&1; echo `$REPO" | Select-Object -Last 1)
    if ($repo -ieq "$self") { $own = $root; $hasHive = $true }
  }
  $argv = if ($hasHive) { @("--login", (Join-Path $own "tools\agents\windows\hive-supervise.sh").Replace("\", "/"), "automerge") }
          else { @("--login", "$agents/hive-automerge-stack.sh", $repo) }
  $p = Start-Process -FilePath $bash -ArgumentList $argv -WindowStyle Hidden -PassThru `
    -RedirectStandardOutput (Join-Path $stateDir "wd-automerge-$n.out") -RedirectStandardError (Join-Path $stateDir "wd-automerge-$n.err")
  Write-HivePid $pidFile $p
  Write-Host "automerger of $repo started (pid $($p.Id))"
}

# channel listeners of stacked repos without a hive of their own (the hub's hive tab relays ASKs there)
Get-ChildItem -Path $stateDir -Filter "wd-chan-*.pid" -ErrorAction SilentlyContinue | ForEach-Object {
  $n = $_.BaseName.Substring("wd-chan-".Length)
  if ($names -notcontains $n -or -not $tm) { Stop-Pid $_.FullName; Write-Host "stopped the channel listener of $n" }
}
if ($tm) {
  foreach ($repo in $repos) {
    $n = ($repo -split "/")[-1]
    $own = Join-Path $checkouts $n
    if ((Test-Path (Join-Path $own "hive.conf")) -and ((Test-Path (Join-Path $own "tools\agents\accounts\$Account.conf")) -or (Test-Path (Join-Path $HOME ".claude\hive\studio\accounts\$Account.conf")))) { continue }
    $self = (Invoke-Bash "cd '$rootU' && . tools/agents/hive-env.sh >/dev/null 2>&1; echo `$REPO" | Select-Object -Last 1)
    if ($repo -ieq "$self") { continue }
    $chanDir = Join-Path $env:USERPROFILE ".claude\hive\$($repo -replace '/', '__')\$Account"
    $conf = Join-Path $chanDir "msg.conf"
    if (-not ((Test-Path $conf) -and (Select-String -Path $conf -Pattern '^HIVE_MSG_TOPIC=.' -Quiet))) { continue }
    $pidFile = Join-Path $stateDir "wd-chan-$n.pid"
    if (Test-Pid $pidFile) { continue }
    $env:HIVE_STATE_DIR = $chanDir.Replace("\", "/"); $env:HIVE_MSG_LISTEN_ONLY = "1"
    $env:HIVE_MSG_WAKE = (Join-Path $stateDir "msg-wake.txt").Replace("\", "/")
    $p = Start-Process -FilePath $bash -ArgumentList @("--login", "$agents/windows/hive-supervise.sh", "msg") -WindowStyle Hidden -PassThru `
      -RedirectStandardOutput (Join-Path $stateDir "wd-chan-$n.out") -RedirectStandardError (Join-Path $stateDir "wd-chan-$n.err")
    Remove-Item Env:HIVE_STATE_DIR, Env:HIVE_MSG_LISTEN_ONLY, Env:HIVE_MSG_WAKE -ErrorAction SilentlyContinue
    Write-HivePid $pidFile $p
    Write-Host "channel listener of $repo started (pid $($p.Id))"
  }
}
