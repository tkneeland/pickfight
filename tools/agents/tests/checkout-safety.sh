#!/bin/bash
# Offline test for #175: a daemon or script never changes the branch of a checkout it does not own. `hive-stack.sh checkout`
# on an existing clone that is dirty or not on its default branch fetches only (branch, files and HEAD untouched); a clean
# clone on the default branch is fast-forwarded; hive_checkout_idle says yes only for clean + on the main branch. No network.
#   bash tools/agents/tests/checkout-safety.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-cosafe-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
mkdir -p "$T/bin" "$T/state" "$T/co"
hive_noop_stub "$T/bin" gh
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state HIVE_CHECKOUT_DIR=$T/co HOME=$T/home
mkdir -p "$HOME"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
g() { git -c user.email=t@t -c user.name=t "$@"; }
stk() { HIVE_ACCOUNT=alice bash "$AG/hive-stack.sh" "$@" 2>"$T/err"; }
idle() { HIVE_ACCOUNT=alice bash -c ". '$AG/hive-env.sh' >/dev/null 2>&1; hive_checkout_idle \"\$@\" && echo yes || echo no" _ "$@"; }

# origin with main; the clone under test is $T/co/proj
g init -q --bare -b main "$T/origin.git"
g clone -q "$T/origin.git" "$T/seed" 2>/dev/null; echo a > "$T/seed/f"; g -C "$T/seed" add f; g -C "$T/seed" commit -q -m one; g -C "$T/seed" push -q origin main
g clone -q "$T/origin.git" "$T/co/proj" 2>/dev/null
git -C "$T/co/proj" remote set-head origin main >/dev/null 2>&1
echo b > "$T/seed/f"; g -C "$T/seed" commit -q -am two; g -C "$T/seed" push -q origin main   # origin moves ahead

# --- clean, on main: fast-forwarded
check "idle: clean main" "$(idle "$T/co/proj")" yes
stk checkout example/proj >/dev/null
check "clean main: fast-forwarded" "$(git -C "$T/co/proj" rev-parse HEAD)" "$(git -C "$T/origin.git" rev-parse main)"

# --- untracked files only (a stray .claude/ or a .bak, as in the live pickfight and claude-hive clones): still idle, still updated
echo b2 > "$T/seed/g"; g -C "$T/seed" add g; g -C "$T/seed" commit -q -m two-b; g -C "$T/seed" push -q origin main
mkdir -p "$T/co/proj/.claude"; echo x > "$T/co/proj/.claude/settings.local.json.bak"
check "idle: untracked only" "$(idle "$T/co/proj")" yes
stk checkout example/proj >/dev/null
check "untracked only: fast-forwarded" "$(git -C "$T/co/proj" rev-parse HEAD)" "$(git -C "$T/origin.git" rev-parse main)"
check "untracked only: file kept" "$(cat "$T/co/proj/.claude/settings.local.json.bak")" x
rm -rf "$T/co/proj/.claude"

# --- the incident: a feature branch with uncommitted work
echo c > "$T/seed/f"; g -C "$T/seed" commit -q -am three; g -C "$T/seed" push -q origin main
git -C "$T/co/proj" checkout -q -b chore/atlas-setup
echo wip > "$T/co/proj/new.txt"; echo wip2 >> "$T/co/proj/f"
head0=$(git -C "$T/co/proj" rev-parse HEAD); st0=$(git -C "$T/co/proj" status --porcelain)
check "idle: dirty feature branch" "$(idle "$T/co/proj")" no
out=$(stk checkout example/proj); rc=$?
check "feature+dirty: exit 0 and prints the dir" "$rc $out" "0 $T/co/proj"
check "feature+dirty: branch unchanged" "$(git -C "$T/co/proj" branch --show-current)" chore/atlas-setup
check "feature+dirty: HEAD unchanged" "$(git -C "$T/co/proj" rev-parse HEAD)" "$head0"
check "feature+dirty: working tree unchanged" "$(git -C "$T/co/proj" status --porcelain)" "$st0"
check "feature+dirty: refusal is logged" "$(grep -c 'branch untouched' "$T/err")" 1
check "feature+dirty: reflog has no checkout back" "$(git -C "$T/co/proj" reflog | grep -c 'moving from chore/atlas-setup')" 0

# --- clean feature branch: still not moved
git -C "$T/co/proj" stash -q -u
check "idle: clean but on a feature branch" "$(idle "$T/co/proj")" no
stk checkout example/proj >/dev/null
check "feature+clean: branch unchanged" "$(git -C "$T/co/proj" branch --show-current)" chore/atlas-setup
check "feature+clean: HEAD unchanged" "$(git -C "$T/co/proj" rev-parse HEAD)" "$head0"

# --- dirty on main: not fast-forwarded either
git -C "$T/co/proj" checkout -q main; echo dirty >> "$T/co/proj/f"; main0=$(git -C "$T/co/proj" rev-parse HEAD)
check "idle: dirty main" "$(idle "$T/co/proj")" no
stk checkout example/proj >/dev/null
check "dirty main: HEAD unchanged" "$(git -C "$T/co/proj" rev-parse HEAD)" "$main0"
check "dirty main: edit kept" "$(tail -n 1 "$T/co/proj/f")" dirty

# --- #229: the Windows keepalive pulls only through hive_checkout_idle (PowerShell cannot run here: check the source)
ps1=$AG/windows/hive-keepalive.ps1
body=$(awk '/^function Update-Repo/{f=1} f{print} f&&/^}/{exit}' "$ps1")
check "keepalive Update-Repo calls hive_checkout_idle" "$(printf %s "$body" | grep -c 'hive_checkout_idle')" 1
idle_line=$(printf '%s\n' "$body" | grep -n 'hive_checkout_idle' | head -n 1 | cut -d: -f1)
pull_line=$(printf '%s\n' "$body" | grep -n '"pull"' | head -n 1 | cut -d: -f1)
check "keepalive Update-Repo checks idle before it pulls" "$([ -n "$idle_line" ] && [ -n "$pull_line" ] && [ "$idle_line" -lt "$pull_line" ] && echo yes || echo no)" yes
check "keepalive Update-Repo returns when not idle" "$(printf %s "$body" | grep -c 'ne "idle") { return }')" 1

echo "checkout-safety: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
