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
