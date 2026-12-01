<#
.SYNOPSIS
  Keeps one always-on headless Claude session running the AT prompt (the Windows stand-in for hive-keepalive.sh, which
  needs `screen`). Nobody has to keep a terminal open: when the session ends, hits a usage limit or crashes, the next one
  starts after a short pause.
.PARAMETER Account
  GitHub handle (HIVE_ACCOUNT); tools\agents\accounts\<Account>.conf must exist.
.PARAMETER SkipPermissions
  Opt in to `--dangerously-skip-permissions` for the headless session. Without it the session runs under your own Claude
  settings (an unattended `claude -p` cannot answer permission prompts, so the allow rules must cover git, gh, bash and
  the hive scripts). It is off by default on purpose: turn it on only on a machine you trust with unattended AT work.
.PARAMETER ClaudeArgs
  Extra arguments for claude.exe, for example --permission-mode acceptEdits or --model sonnet. Per-machine args can also go
  one per line in keepalive-args.txt in the state folder (lines starting with # are ignored).
.PARAMETER PauseSec
  Seconds to wait after a session ends before starting the next one (default 60). A session that ends in under
  ShortRunSec (a usage limit, a crash loop) waits BackoffSec instead (default 600) so it never spins.
.PARAMETER MaxPassSec
  Longest one session may run (default 7200 = 2 h). A session also ends early when docs/agents/hive.md or
  hive-session-prompt.md changes (re-hashed every CheckSec, default 60); either way one log line says why and the next
  session starts after PauseSec with the fresh rules.
.PARAMETER ClaudePath
  Path of the claude executable (default: found on PATH or in ~.localbin); for tests.
.PARAMETER Once
  Run a single session and exit (for testing).
.NOTES
  Safe to start twice: a second copy sees the first one's pid file and exits. The prompt is the same one the screen
  keepalive uses (hive-keepalive.sh --print-prompt), rebuilt for every session so edits to hive-session-prompt.md and
  the account conf apply at once. The session is stateless by design: AT mode reads its state from GitHub, the private
  channel and the repo, so a fresh session picks up where the last one stopped.
  State and logs: keepalive.pid, keepalive-status.json, keepalive.log, keepalive-session.out/.err in HIVE_STATE.
  Run with: powershell -ExecutionPolicy Bypass -File hive-keepalive.ps1 -Account <handle>
#>
param(
  [Parameter(Mandatory = $true)][string]$Account,
  [switch]$SkipPermissions,
  [string[]]$ClaudeArgs = @(),
  [int]$PauseSec = 60,
  [int]$ShortRunSec = 120,
  [int]$BackoffSec = 600,
  [string]$ClaudePath = "",
  [int]$MaxPassSec = 7200,
  [int]$CheckSec = 60,
  [switch]$Once
)
$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here "hive-common.ps1")
$bash = Find-GitBash
$stateDir = Get-HiveStateDir $bash $here $Account
$env:HIVE_ACCOUNT = $Account
$env:HIVE_SESSION = "always-on"
$repoRoot = (Resolve-Path (Join-Path $here "..\..\..")).Path
$log = Join-Path $stateDir "keepalive.log"
$pidFile = Join-Path $stateDir "keepalive.pid"
$statusFile = Join-Path $stateDir "keepalive-status.json"

function Write-Log([string]$m) { Add-Content -Path $log -Value ("{0} {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $m) }
function Set-Status([string]$state, [string]$extra = "") {
  @{ state = $state; line = $extra; at = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ") } | ConvertTo-Json | Set-Content -Path $statusFile
}
# fingerprint of docs/agents/hive.md plus hive-session-prompt.md as installed in the repo (same two files as hive-env.sh), plus
# tools/agents/MANIFEST, so new hive code also ends the pass and the next one runs the new scripts (2026-12-01). This loop itself keeps
# running; a change to hive-keepalive.ps1 takes effect when the session task restarts it.
function Get-PassFingerprint([string]$root, [string]$agents) {
  $h = foreach ($f in @((Join-Path $root "docs\agents\hive.md"), (Join-Path $agents "..\hive-session-prompt.md"), (Join-Path $agents "..\MANIFEST"))) {
    if (Test-Path $f) { (Get-FileHash -Algorithm SHA256 -Path $f).Hash } else { "-" }
  }
  return ($h -join ":")
}
# git pull -q --ff-only in the repo root (when idle, see below): errors tolerated, a hung pull is killed after 60 s
# Only when hive_checkout_idle (hive-env.sh, via bash) says the checkout is on the main branch with no tracked changes: a
# checkout a person or session is working in is never pulled (#175, #229). Not idle, or the check failing, skips the pull.
function Update-Repo([string]$root) {
  try {
    $envSh = (Join-Path $here "..\hive-env.sh").Replace("\", "/")
    $idle = (& $bash --login -c ". '$envSh' >/dev/null 2>&1; hive_checkout_idle '$($root.Replace('\', '/'))' && echo idle" 2>$null) -join ""
    if ($idle.Trim() -ne "idle") { return }
    $g = Start-Process -FilePath git -ArgumentList @("pull", "-q", "--ff-only") -WorkingDirectory $root -WindowStyle Hidden -PassThru
    if (-not $g.WaitForExit(60000)) { Stop-HiveTree $g.Id }
  } catch { }
}
function Find-Claude {
  $c = Get-Command claude.exe -ErrorAction SilentlyContinue
  if ($c) { return $c.Source }
  foreach ($p in @("$env:USERPROFILE\.local\bin\claude.exe", "$env:APPDATA\npm\claude.cmd", "$env:LOCALAPPDATA\Programs\claude\claude.exe")) {
    if (Test-Path $p) { return $p }
  }
  throw "claude.exe not found (looked on PATH, ~\.local\bin, %APPDATA%\npm)."
}

# one keepalive per account per machine. The pid file is "<pid> <start time ticks>": a live process with another start
# time is a recycled pid, not a running keepalive.
$old = Get-HivePidProc $pidFile "powershell"
if (-not $old) { $old = Get-HivePidProc $pidFile "pwsh" }
if ($old -and $old.Id -ne $PID) { Write-Host "keepalive already running (pid $($old.Id))"; exit 0 }
Set-Content -Path $pidFile -Value "$PID $((Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks)"
$claude = if ($ClaudePath) { $ClaudePath } else { Find-Claude }
$keep = (Join-Path $here "..\hive-keepalive.sh").Replace("\", "/")
$passSh = (Join-Path $here "..\hive-pass.sh").Replace("\", "/")
$shortSecs = 60   # TM_SHORT_PASS_SECS default; hive-pass.sh end applies the configured value
$promptFile = Join-Path $stateDir "keepalive-prompt.txt"
Write-Log "keepalive started for $Account (pid $PID, claude $claude)"
Set-Status "running" "starting"

while ($true) {
  try {
    # the same prompt the screen keepalive builds (placeholders filled from hive.conf and the account conf)
    $prompt = (& $bash --login $keep --print-prompt 2>$null) -join "`n"
    if ([string]::IsNullOrWhiteSpace($prompt)) { throw "hive-keepalive.sh --print-prompt gave no prompt" }
    # This is a headless one-shot run on Windows, not an interactive session: the watcher supervisors (triage, automerge,
    # beacon, msg) already run as background processes, and a background Bash command needs approval nobody can give.
    $prompt += "`n`nHEADLESS RUN (Windows keepalive): you are a one-shot claude -p session; the keepalive starts the next one after you exit. Do NOT start hive-triage-watch.sh or hive-watch-peers.sh: the supervisors already run them. Read the wake line with: bash tools/agents/hive-wake.sh (exit 10 = a WAKE to handle); after handling it run: bash tools/agents/hive-wake.sh --ack. Run hive-pace.sh, do the AT work that is ready now with short foreground commands only, then exit with a one-line summary. NO PERMISSION PROMPTS CAN BE ANSWERED in this run, so: use the Bash tool only (never the PowerShell tool, never powershell.exe from Bash: a nested PowerShell is always refused); HIVE_ACCOUNT=$Account is already in your environment, so run every script bare (bash tools/agents/<script>.sh), never with a VAR=value prefix; one command per Bash call, with no pipes, ; or && chains (each part needs its own allow rule); put these same rules in every subagent's prompt."
    [System.IO.File]::WriteAllText($promptFile, $prompt, (New-Object System.Text.UTF8Encoding($false)))
    $argList = @("-p") + $ClaudeArgs
    # per-machine extra args, one per line, in keepalive-args.txt in the state folder (never committed): the permission
    # allowlist for the unattended session, for example --permission-mode / acceptEdits / --allowedTools / Bash(git:*)
    $argFile = Join-Path $stateDir "keepalive-args.txt"
    if (Test-Path $argFile) { $argList += @(Get-Content $argFile | Where-Object { $_.Trim() -ne "" -and -not $_.TrimStart().StartsWith("#") } | ForEach-Object { $_.Trim() }) }
    # Start-Process joins the array with spaces and no quoting: quote an argument that contains whitespace
    $argList = @($argList | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } })
    # the self-serve repo clones live outside ~/.claude (hive-env.sh HIVE_CHECKOUT_DIR, hive.conf / account conf overridable): add that folder
    $ckDir = ((& $bash --login -c ". '$($keep.Replace('hive-keepalive.sh','hive-env.sh'))' >/dev/null 2>&1; printf %s ""`$HIVE_CHECKOUT_DIR""" 2>$null) -join "").Trim()
    if ($ckDir) { $argList += @("--add-dir", $(if ($ckDir -match '\s') { "`"$ckDir`"" } else { $ckDir })) }
    if ($SkipPermissions) { $argList += "--dangerously-skip-permissions" }
    $started = Get-Date
    Write-Log "session starting"
    & $bash --login $passSh start 2>$null | Out-Null   # .tm-pass-start (#227: same records as hive-at-headless.sh)
    $alive = $false
    Set-Status "session" ("started " + $started.ToUniversalTime().ToString("HH:mm:ss") + "Z")
    # the prompt goes in on stdin (no quoting limits); the session runs hidden in the repo root
    $p = Start-Process -FilePath $claude -ArgumentList $argList -WorkingDirectory $repoRoot -WindowStyle Hidden -PassThru `
      -RedirectStandardInput $promptFile `
      -RedirectStandardOutput (Join-Path $stateDir "keepalive-session.out") -RedirectStandardError (Join-Path $stateDir "keepalive-session.err")
    Write-HivePid (Join-Path $stateDir "keepalive-claude.pid") $p
    # Pass cap (issue #124): end the session after MaxPassSec, or when hive.md / the session prompt changed (checked every
    # CheckSec; a zero-token file hash, no model turn), so a long pass never keeps running on stale rules. The next session
    # then starts as usual. Before each re-hash the repo is pulled (git pull -q --ff-only, errors tolerated, 60 s bound),
    # as hive-at-headless.sh does, so a change merged to main is seen.
    Update-Repo $repoRoot
    $fp0 = Get-PassFingerprint $repoRoot $here
    $why = ""
    while (-not $p.WaitForExit($CheckSec * 1000)) {
      if (-not $alive -and ((Get-Date) - $started).TotalSeconds -ge $shortSecs) { $alive = $true; & $bash --login $passSh alive 2>$null | Out-Null }
      if (((Get-Date) - $started).TotalSeconds -ge $MaxPassSec) { $why = "pass reached the ${MaxPassSec}s cap" }
      else {
        Update-Repo $repoRoot
        if ((Get-PassFingerprint $repoRoot $here) -ne $fp0) { $why = "hive.md, the session prompt or the hive code changed on main" }
      }
      if ($why) {
        Write-Log "ending pass: $why; starting a fresh one"
        Stop-HiveTree $p.Id
        $p.WaitForExit()
        break
      }
    }
    $ran = [int]((Get-Date) - $started).TotalSeconds
    Write-Log "session ended after ${ran}s (exit $($p.ExitCode))"
    # a pass we ended on purpose (cap, changed rules) is not a crash or limit loop: no short-run backoff
    $wait = if ($ran -lt $ShortRunSec -and -not $why) { $BackoffSec } else { $PauseSec }
    # crash-loop record (#227): hive_tm_crashloop reads it, so a claude that keeps exiting at once drops the TM lease
    # ("-" = no reason: Windows PowerShell 5.1 drops an empty argument)
    $startEpoch = [DateTimeOffset]::new($started.ToUniversalTime()).ToUnixTimeSeconds()
    $whyArg = if ($why) { $why } else { "-" }
    $backOut = ((& $bash --login $passSh end $startEpoch $whyArg ($log.Replace("\", "/")) 2>$null) -join "") -replace '[^0-9]', ''
    $back = if ($backOut) { [int]$backOut } else { 0 }
    if ($back -gt $wait) { $wait = $back }
  } catch {
    Write-Log "error: $($_.Exception.Message)"
    $wait = $BackoffSec
  }
  if ($Once) { break }
  Set-Status "waiting" "next session in ${wait}s"
  Start-Sleep -Seconds $wait
}
Remove-Item $pidFile -ErrorAction SilentlyContinue
Set-Status "stopped"
