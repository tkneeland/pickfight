#!/bin/bash
# Test for #290 (Windows only; skipped elsewhere): the Windows watchdog pulls its own checkout, like hive-watchdog.sh's self_update().
# On 2026-12-02 a machine never picked up a merged install because only hive-keepalive.ps1 pulled and its long-running copy predated
# the pull code. Checks Test-PullDue (the 5-minute cadence) and Invoke-IdlePull on real throwaway git repos:
#  - an idle checkout (main, no tracked edits) fast-forwards to the new upstream commit;
#  - a checkout with a tracked edit, or on another branch, is left alone ("busy") and its HEAD does not move.
#   bash tools/agents/tests/windows-watchdog-pull.sh
D=$(cd "$(dirname "$0")/.." && pwd)
case $(uname -s) in MINGW*|MSYS*|CYGWIN*) ;; *) echo "windows-watchdog-pull: SKIP, not Windows"; exit 0;; esac
PSH=$(command -v powershell.exe || command -v pwsh)
[ -n "$PSH" ] || { echo "windows-watchdog-pull: SKIP, no PowerShell"; exit 0; }
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-wdpull-test.XXXXXX") && [ -d "$T" ] || { echo "windows-watchdog-pull: cannot make a scratch dir" >&2; exit 1; }
W() { cygpath -m "$1"; }
G() { git -c user.name=t -c user.email=t@example.com -c init.defaultBranch=main "$@"; }
G init -q --bare "$T/origin.git"
G clone -q "$T/origin.git" "$T/seed" 2>/dev/null
( cd "$T/seed" && echo one > f.txt && G add f.txt && G commit -q -m one && G branch -M main && G push -q origin main ) 2>/dev/null
for n in idle dirty branch; do G clone -q "$T/origin.git" "$T/$n" 2>/dev/null; done
( cd "$T/dirty" && echo local >> f.txt )
( cd "$T/branch" && G checkout -q -b work )
( cd "$T/seed" && echo two > g.txt && G add g.txt && G commit -q -m two && G push -q origin main ) 2>/dev/null
# hive-env.sh needs an installed checkout (hive.conf); the check under test is the real hive_checkout_idle, cut out of it
{ echo 'MAIN_BRANCH=main'; sed -n '/^hive_checkout_idle() {/,/^}/p' "$D/hive-env.sh"; } > "$T/env.sh"
grep -q '^hive_checkout_idle() {' "$T/env.sh" || { echo "windows-watchdog-pull: hive_checkout_idle not found in hive-env.sh" >&2; exit 1; }
head_of() { git -C "$T/$1" rev-parse HEAD 2>/dev/null; }
h0_dirty=$(head_of dirty); h0_branch=$(head_of branch); h0_idle=$(head_of idle); want=$(git -C "$T/seed" rev-parse HEAD)
cat > "$T/t.ps1" <<PS
\$ErrorActionPreference = "Stop"
. "$(W "$D/windows/hive-common.ps1")"
\$bash = Find-GitBash
\$envSh = "$(W "$T/env.sh")"
function Out(\$k, \$v) { Write-Output "\$k=\$v" }
Out due_first (Test-PullDue \$null 300)
Out due_old (Test-PullDue 400 300)
Out due_recent (Test-PullDue 100 300)
Out due_edge (Test-PullDue 300 300)
Out idle (Invoke-IdlePull "$(W "$T/idle")" \$bash \$envSh)
Out dirty (Invoke-IdlePull "$(W "$T/dirty")" \$bash \$envSh)
Out branch (Invoke-IdlePull "$(W "$T/branch")" \$bash \$envSh)
PS
out=$("$PSH" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(cygpath -w "$T/t.ps1")" 2>&1 | tr -d '\r')
g() { printf '%s\n' "$out" | grep "^$1=" | head -1 | cut -d= -f2-; }
check "pull due: never tried" "$(g due_first)" "True"
check "pull due: last try older than the interval" "$(g due_old)" "True"
check "pull not due: tried 100 s ago" "$(g due_recent)" "False"
check "pull due: exactly at the interval" "$(g due_edge)" "True"
check "idle checkout: pulled" "$(g idle)" "pulled"
check "idle checkout: now at the upstream commit" "$(head_of idle)" "$want"
check "checkout with a tracked edit: busy, not pulled" "$(g dirty)" "busy"
check "checkout with a tracked edit: HEAD unmoved" "$(head_of dirty)" "$h0_dirty"
check "checkout on another branch: busy, not pulled" "$(g branch)" "busy"
check "checkout on another branch: HEAD unmoved" "$(head_of branch)" "$h0_branch"
[ "$h0_idle" != "$want" ] || { fail=$((fail+1)); echo "FAIL setup: idle clone was already current"; }
[ "$fail" -gt 0 ] && printf '%s\n' "$out" | head -30
sleep 0.5; rm -rf "$T" 2>/dev/null
echo "windows-watchdog-pull: $pass passed, $fail failed"
[ "$fail" = 0 ]
