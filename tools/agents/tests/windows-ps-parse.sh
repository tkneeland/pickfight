#!/bin/bash
# Every windows/*.ps1 must parse (#289: "restarting $k: ..." parses $k: as a scope-qualified variable and the whole watchdog failed to
# load, which none of the bash tests could see). Uses pwsh, or powershell.exe on Windows; skipped where neither exists (macOS CI).
#   bash tools/agents/tests/windows-ps-parse.sh
D=$(cd "$(dirname "$0")/.." && pwd)
PSH=$(command -v pwsh || command -v powershell.exe)
[ -n "$PSH" ] || { echo "windows-ps-parse: SKIP, no PowerShell"; exit 0; }
dir=$D/windows; command -v cygpath >/dev/null 2>&1 && dir=$(cygpath -w "$dir")
out=$(HIVE_PS_DIR="$dir" "$PSH" -NoProfile -NonInteractive -Command '
  $bad = 0
  foreach ($f in Get-ChildItem -Path $env:HIVE_PS_DIR -Filter *.ps1) {
    $errs = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errs)
    foreach ($e in $errs) { "FAIL $($f.Name):$($e.Extent.StartLineNumber): $($e.Message)"; $bad++ }
  }
  "bad=$bad"' 2>&1 | tr -d '\r')
bad=$(printf '%s\n' "$out" | sed -n 's/^bad=//p' | tail -n 1)
printf '%s\n' "$out" | grep '^FAIL' 
n=$(ls "$D/windows"/*.ps1 | wc -l | tr -d ' ')
if [ "${bad:-x}" = 0 ]; then echo "windows-ps-parse: $n files parse, 0 failed"; else echo "windows-ps-parse: ${bad:-unknown} failed"; exit 1; fi
