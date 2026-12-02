# Dot-sourced by the hive-*.ps1 scripts: finds Git Bash and asks hive-env.sh (via hive-supervise.sh state) for the
# account's state dir, %USERPROFILE%\.claude\hive\<repo>\<account> by default, so PowerShell and bash always agree.
function Find-GitBash {
  $cands = @()
  $git = Get-Command git.exe -ErrorAction SilentlyContinue
  if ($git) { $cands += (Join-Path (Split-Path (Split-Path $git.Source)) "bin\bash.exe") }
  $cands += "$env:ProgramFiles\Git\bin\bash.exe", "${env:ProgramFiles(x86)}\Git\bin\bash.exe", "$env:LOCALAPPDATA\Programs\Git\bin\bash.exe"
  foreach ($c in $cands) { if ($c -and (Test-Path $c)) { return $c } }
  throw "Git Bash (bash.exe) not found. Install Git for Windows."
}
function Get-HiveStateDir([string]$Bash, [string]$Here, [string]$Account) {
  $env:HIVE_ACCOUNT = $Account
  $sup = (Join-Path $Here "hive-supervise.sh").Replace("\", "/")
  $unix = (& $Bash --login $sup state 2>$null | Select-Object -Last 1)
  if (-not $unix) { throw "hive-env.sh could not load for $Account (is tools/agents/accounts/$Account.conf there, and hive.conf at the repo root?)" }
  $win = (& $Bash --login -c "cygpath -w '$unix'" 2>$null | Select-Object -Last 1)
  if (-not $win) { $win = $unix }
  New-Item -ItemType Directory -Force $win | Out-Null
  return $win
}

# ---- pid files with identity (claude-hive #228) ----
# A pid file is "<pid> <start time ticks>" (UTC ticks, as hive-keepalive.ps1 writes). A bare pid is not proof: after a reboot
# it can be any process, so a file without ticks, with another start time, or naming another process is stale and is neither
# trusted as running nor killed. Every kill in these scripts goes through Stop-HiveTree / Stop-HivePid / Stop-HiveProc.
function Read-HivePid([string]$File) {
  # tolerant: missing, empty, multi-line or garbage files give $null, never an exception
  try {
    if (-not (Test-Path $File)) { return $null }
    $line = (@(Get-Content $File -ErrorAction Stop) | Where-Object { "$_".Trim() -ne "" } | Select-Object -First 1)
    if (-not $line) { return $null }
    $parts = @("$line".Trim() -split '\s+')
    if ($parts[0] -notmatch '^\d+$') { return $null }
    $ticks = $null
    if ($parts.Count -gt 1 -and $parts[1] -match '^\d+$') { $ticks = $parts[1] }
    return [pscustomobject]@{ Pid = [int]$parts[0]; Ticks = $ticks }
  } catch { return $null }
}
function Write-HivePid([string]$File, $Proc) {
  $t = ""
  try { $t = " $($Proc.StartTime.ToUniversalTime().Ticks)" } catch { }
  Set-Content -Path $File -Value "$($Proc.Id)$t"
}
function Get-HivePidProc([string]$File, [string]$Name = "bash") {
  # the live process the pid file names, only when name and start ticks both match; else $null
  $r = Read-HivePid $File
  if (-not $r -or -not $r.Ticks) { return $null }
  $p = Get-Process -Id $r.Pid -ErrorAction SilentlyContinue
  if (-not $p -or ($Name -ne "*" -and $p.ProcessName -ne $Name)) { return $null }
  try { if ([string]$p.StartTime.ToUniversalTime().Ticks -ne $r.Ticks) { return $null } } catch { return $null }
  return $p
}
function Test-HivePid([string]$File, [string]$Name = "bash") { return [bool](Get-HivePidProc $File $Name) }
function Stop-HiveTree([int]$Id) {
  # the one place that kills a process tree; callers have verified identity (pid file ticks or a command-line match)
  if (Get-Command taskkill.exe -ErrorAction SilentlyContinue) {
    # Windows PowerShell 5.1: under $ErrorActionPreference = "Stop" a native command's stderr (2>$null) throws, so taskkill on a pid
    # that is already gone (its parent's /T just took it) aborted the whole tick (#289). Continue for this call, whatever it says.
    $ea = $ErrorActionPreference; $ErrorActionPreference = "Continue"
    try { & taskkill.exe /PID $Id /T /F 2>&1 | Out-Null } catch { } finally { $ErrorActionPreference = $ea }
  }
  else { Stop-Process -Id $Id -Force -ErrorAction SilentlyContinue }
}
function Stop-HiveProc([int]$Id) { Stop-Process -Id $Id -Force -ErrorAction SilentlyContinue }
function Stop-HivePid([string]$File, [string]$Name = "bash") {
  # Name "*" accepts any process name (the ticks still must match). Kills only the verified process; the pid file goes either way. Returns the pid stopped, or 0.
  $p = Get-HivePidProc $File $Name
  $id = 0
  if ($p) { $id = $p.Id; Stop-HiveTree $id }
  Remove-Item $File -Force -ErrorAction SilentlyContinue
  return $id
}
# "Is this daemon running?" is decided by the bash-side lock (supervise-<kind>.pid / msg-run.pid, hive_pidlock), the real source of
# truth: one Git Bash call per script run (hive_pidlocks_held from hive-env.sh, #229), cached. The ps1 pid file only decides what may be KILLED.
$script:HeldLocks = $null
function Get-HiveHeldLocks([string]$Bash, [string]$Here, [string]$StateDir) {
  if ($null -eq $script:HeldLocks) {
    $env_sh = (Join-Path (Split-Path -Parent $Here) "hive-env.sh").Replace("\", "/")
    $dir = $StateDir.Replace("\", "/")
    $script:HeldLocks = @(& $Bash --login -c ". '$env_sh' >/dev/null 2>&1; hive_pidlocks_held '$dir' 'supervise-*.pid'; hive_pidlocks_held '$dir' 'msg-run.pid'" 2>$null | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
  }
  return $script:HeldLocks
}
function Test-HiveRunning([string]$File, [string]$LockName, [string]$Bash, [string]$Here, [string]$StateDir, [string]$Name = "bash") {
  if (Test-HivePid $File $Name) { return $true }                      # verified, no fork needed
  if ($LockName -and (Get-HiveHeldLocks $Bash $Here $StateDir) -contains $LockName) { return $true }
  # legacy bare-pid file written before #228: counts as running (never killed through it) while that pid is a live $Name
  $r = Read-HivePid $File
  if ($r -and -not $r.Ticks) {
    $p = Get-Process -Id $r.Pid -ErrorAction SilentlyContinue
    # the file was written just after its process started: a process that started after the file was written is a recycled pid
    $born = $null; try { $born = $p.StartTime } catch { }
    $written = (Get-Item $File -ErrorAction SilentlyContinue).LastWriteTime
    if ($p -and ($Name -eq "*" -or $p.ProcessName -eq $Name) -and $born -and $written -and $born -le $written.AddSeconds(5)) { return $true }
  }
  return $false
}

# ---- stop an install's daemons by command line (claude-hive #289) ----
# The version restart in hive-watchdog.ps1 stops daemons through their pid files, but a supervisor started before pid files carried
# identity (#228) has an empty or bare one, which Stop-HivePid rightly refuses to kill. On 2026-12-01 a voice runner that predated
# the tick relay (#185) therefore stayed on the air for hours after a pull, and the hub never saw this machine's TM tick.
# These find the install's daemons by COMMAND LINE (the other identity Stop-HiveTree accepts): this install's own
# windows/hive-supervise.sh <kind>, or node on its own hive-voice.mjs. A command line naming another checkout never matches.
function Get-HiveDaemonProcs([string]$AgentsDir) {
  # [{ Id; Kind; Created (UTC) }]
  $a = $AgentsDir.Replace("\", "/")
  $supRe = [regex]::Escape("$a/windows/hive-supervise.sh") + '\s+(triage|automerge|beacon|msg|voice)(\s|$)'
  $runRe = [regex]::Escape("$a/hive-voice.mjs")
  $found = @()
  foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name = 'bash.exe' OR Name = 'node.exe'" -ErrorAction SilentlyContinue)) {
    $cl = "$($p.CommandLine)".Replace("\", "/")
    $kind = $null
    if ($p.Name -eq "bash.exe" -and $cl -imatch $supRe) { $kind = $Matches[1].ToLower() }
    elseif ($p.Name -eq "node.exe" -and $cl -imatch $runRe) { $kind = "voice" }
    if ($kind -and $p.CreationDate) { $found += [pscustomobject]@{ Id = [int]$p.ProcessId; Kind = $kind; Created = $p.CreationDate.ToUniversalTime() } }
  }
  return $found
}
# Stop-HiveDaemonsByCommandLine: stops every daemon of the install (limited to $Kinds), whatever its pid file says, and returns the
# kinds stopped. The caller starts them again (the watchdog's starts, the watchers task).
function Stop-HiveDaemonsByCommandLine([string]$AgentsDir, [string[]]$Kinds = @("triage", "automerge", "beacon", "msg", "voice")) {
  $stopped = @()
  $procs = @(Get-HiveDaemonProcs $AgentsDir | Where-Object { $Kinds -contains $_.Kind })
  foreach ($d in $procs) { Stop-HiveTree $d.Id; if ($stopped -notcontains $d.Kind) { $stopped += $d.Kind } }
  if ($procs.Count -gt 0) { Start-Sleep -Milliseconds 800; $script:HeldLocks = $null }   # the cached lock list named the daemons just stopped
  return $stopped
}

# ---- retire a game's hive install on this machine (claude-hive #290) ----
# The machine's hive moves from a game checkout to the studio checkout. These find what the game's install left on this machine:
# its scheduled tasks and its processes. Both are keyed by PATH, never by name: an older install registered tasks without the repo in
# their name, and the studio's own tasks can never match because they point into another checkout.
function Get-HiveTaskActionText($Task) { return (($Task.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join " ").Replace("/", "\") }
function Get-HiveTasksFor([string]$Account, [string]$Root) {
  # hive tasks whose action runs a script of the install at $Root for $Account
  $needle = ((Join-Path $Root "tools\agents\windows").TrimEnd("\") + "\").Replace("/", "\")
  $acctRe = '(?i)-Account\s+"?' + [regex]::Escape($Account) + '"?(\s|$)'
  $found = @()
  foreach ($t in @(Get-ScheduledTask | Where-Object { $_.TaskName -like "hive*" })) {
    $text = Get-HiveTaskActionText $t
    if ($text.IndexOf($needle, [StringComparison]::OrdinalIgnoreCase) -ge 0 -and $text -match $acctRe) { $found += $t }
  }
  return $found
}
function Remove-HiveTasksFor([string]$Account, [string]$Root) {
  # stops (if running) and unregisters them; returns the names removed
  $removed = @()
  foreach ($t in @(Get-HiveTasksFor $Account $Root)) {
    try { Stop-ScheduledTask -TaskName $t.TaskName -ErrorAction SilentlyContinue } catch { }
    Unregister-ScheduledTask -TaskName $t.TaskName -Confirm:$false -ErrorAction Stop
    $removed += $t.TaskName
  }
  return $removed
}
function Stop-HiveInstallProcs([string]$Root, [string]$Account = "") {
  # the install's LONG-RUNNING pieces at $Root only (supervisors, the voice runner, the keepalive, the watchdog and start scripts,
  # the automergers, the triage watcher), trees included (the headless claude is a child of hive-keepalive.ps1). Anything else that
  # names <Root>/tools/agents/ (a worker's or a human's hive-ship.sh, hive-claim.sh, ...) is left alone: after the move they still
  # run there. Never this process or one of its ancestors: the move is launched from the game's own watchdog or installer. With
  # $Account, a process that names another account is left alone. Returns the pids stopped.
  # A daemon started by an MSYS bash (the automerger, the triage watcher, the msg listener, the beacon) has /c/Users/... in its command
  # line, one started from PowerShell has C:/Users/...: match both forms (the first #290 live test left those running: 2026-12-02).
  $needle = ((Join-Path $Root "tools\agents").TrimEnd("\") + "\").Replace("\", "/")
  $needleMsys = if ($needle -match '^([A-Za-z]):/(.*)$') { "/" + $Matches[1].ToLower() + "/" + $Matches[2] } else { $needle }
  $daemonRe = '(?i)(' + [regex]::Escape($needle) + '|' + [regex]::Escape($needleMsys) + ')(windows/hive-(supervise\.sh|keepalive\.ps1|watchdog\.ps1|start\.ps1)|hive-voice\.mjs|hive-automerge(-stack)?\.sh|hive-triage-watch\.sh|hive-beacon\.sh|hive-msg\.sh\s+(listen|backfill))(\s|"|''|$)'
  $all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
  $skip = @{}; $id = $PID
  while ($id -and -not $skip.ContainsKey([int]$id)) {
    $skip[[int]$id] = $true
    $p = $all | Where-Object { $_.ProcessId -eq $id } | Select-Object -First 1
    $id = if ($p) { [int]$p.ParentProcessId } else { 0 }
  }
  $stopped = @()
  foreach ($p in $all) {
    if ($skip.ContainsKey([int]$p.ProcessId)) { continue }
    if ($p.Name -notin @("bash.exe", "node.exe", "powershell.exe", "pwsh.exe", "conhost.exe")) { continue }
    $cl = "$($p.CommandLine)".Replace("\", "/")
    if ($cl -notmatch $daemonRe) { continue }
    if ($Account -and $cl -match '(?i)-Account\s+"?([\w-]+)' -and $Matches[1] -ne $Account) { continue }
    Stop-HiveTree ([int]$p.ProcessId); $stopped += [int]$p.ProcessId
  }
  return $stopped
}
# Test-HomeStudioDue: the game watchdog's trigger for the move (hive-watchdog.sh home_studio(), #290): while this install is a game
# with a studio, HIVE_HOME_GAME is not 1, the move is not already running, and the last try is older than $EverySecs.
function Test-HomeStudioDue([string]$Repo, [string]$StudioRepo, [string]$HomeGame, [bool]$Running, [Nullable[double]]$SecsSinceTry, [int]$EverySecs = 1800) {
  if (-not $StudioRepo) { return $false }
  if ($Repo.ToLower() -eq $StudioRepo.ToLower()) { return $false }
  if ($HomeGame -eq "1") { return $false }
  if ($Running) { return $false }
  if ($null -ne $SecsSinceTry -and $SecsSinceTry -lt $EverySecs) { return $false }
  return $true
}
function Get-HiveConfValue([string]$ConfFile, [string]$Key) {
  # KEY=value of a hive.conf (shell-sourceable): comment and quotes stripped, the first assignment wins; "" when absent
  if (-not (Test-Path $ConfFile)) { return "" }
  foreach ($line in @(Get-Content $ConfFile -ErrorAction SilentlyContinue)) {
    if ($line -match ('^' + [regex]::Escape($Key) + '=(.*)$')) { return (($Matches[1] -replace '\s+#.*$', '') -replace '["'']', '').Trim() }
  }
  return ""
}

# ---- the watchdog pulls its own checkout (claude-hive #290 test night, 2026-12-02) ----
# On Windows only hive-keepalive.ps1 pulled, and a keepalive started before Update-Repo existed (it is one long loop that reads its
# script once) never pulled again, so a machine stopped self-updating. The watchdog task is re-run every minute, so it always runs
# current code: it pulls the idle checkout itself, the twin of self_update() in hive-watchdog.sh.
# Test-PullDue: true when the last pull attempt is older than $EverySecs (WATCHDOG_PULL_SECS, default 300) or there was none.
function Test-PullDue([Nullable[double]]$SecsSinceTry, [int]$EverySecs = 300) {
  if ($null -eq $SecsSinceTry) { return $true }
  return ($SecsSinceTry -ge $EverySecs)
}
# Invoke-IdlePull: git pull --ff-only in $Root, only while hive_checkout_idle (hive-env.sh, through bash) says it is on the main branch
# with no tracked changes (a checkout a person or session works in is never touched, #175/#229). 60 s bound. Errors tolerated.
# Returns "pulled", "busy" (not idle) or "failed".
function Invoke-IdlePull([string]$Root, [string]$Bash, [string]$EnvSh) {
  try {
    $idle = (& $Bash --login -c ". '$($EnvSh.Replace('\', '/'))' >/dev/null 2>&1; hive_checkout_idle '$($Root.Replace('\', '/'))' && echo idle" 2>$null) -join ""
    if ($idle.Trim() -ne "idle") { return "busy" }
    $g = Start-Process -FilePath git -ArgumentList @("pull", "-q", "--ff-only") -WorkingDirectory $Root -WindowStyle Hidden -PassThru
    if (-not $g.WaitForExit(60000)) { Stop-HiveTree $g.Id; return "failed" }
    return $(if ($g.ExitCode -eq 0) { "pulled" } else { "failed" })
  } catch { return "failed" }
}

# ---- restart the keepalive on new hive code (#290 test night: a keepalive from 11-17 ran pre-Update-Repo code for two weeks) ----
# The keepalive is one long loop that reads its script once, so a new version never reaches it. On a version change the watchdog stops
# it (command line: this install's windows/hive-keepalive.ps1 for the account, its tree so the headless claude ends) and the session
# task (every 5 minutes) starts it fresh. At a pass boundary when it can tell: keepalive-status.json says "waiting" between passes and
# "session" during one (a pass is ~1 minute of every 10), so a restart waits for the gap, but never longer than $MaxWaitSecs.
function Get-HiveKeepaliveState([string]$StateDir) {
  # "session" (a pass is running), "waiting" (between passes) or other/"" (unknown)
  try { return "$((Get-Content (Join-Path $StateDir "keepalive-status.json") -Raw -ErrorAction Stop | ConvertFrom-Json).state)" } catch { return "" }
}
function Test-KeepaliveRestartReady([string]$State, [double]$PendingSecs, [int]$MaxWaitSecs = 1800) {
  if ($State -ne "session") { return $true }
  return ($PendingSecs -ge $MaxWaitSecs)
}
function Stop-HiveKeepalive([string]$AgentsDir, [string]$Account) {
  # stops this install's keepalive for the account (and its tree); returns the number of process trees stopped
  $a = $AgentsDir.Replace("\", "/")
  $re = '(?i)' + [regex]::Escape("$a/windows/hive-keepalive.ps1") + '"?\s+-Account\s+"?' + [regex]::Escape($Account) + '"?(\s|$)'
  $n = 0
  foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe' OR Name = 'pwsh.exe' OR Name = 'conhost.exe'" -ErrorAction SilentlyContinue)) {
    if ("$($p.CommandLine)".Replace("\", "/") -match $re) { Stop-HiveTree ([int]$p.ProcessId); $n++ }
  }
  return $n
}
