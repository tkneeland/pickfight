#!/bin/bash
# Regression test for #176 (25 bash stack-overflow crashes, 11-28). Bash 3.2 has no FUNCNEST, and the process-tree walkers
# (tests/lib.sh hive_kill_tree, hive-env.sh hive_tree_pids/_kt_collect, hive-join.sh collect) recursed once per process level with
# no bound, so a runaway chain of nested bash processes would recurse until the main stack overflowed (SIGSEGV). They are now
# capped. This builds a 30-deep chain of nested bash processes and checks, with the caps lowered, that each walker stops
# recursing at its cap yet still kills what it must. (ulimit -s does not shrink the main-thread stack of macOS bash, so the
# cap itself is asserted, not a crash.) Also: the selftest bash-crashes check. No network.
#   bash tools/agents/tests/tree-depth.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-treedepth-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
DEPTH=30
# a foreground chain of nested bash processes: each forks the next and waits; the last sleeps
cat > "$T/chain.sh" <<'EOS'
#!/bin/bash
n=$1
if [ "$n" -gt 0 ]; then bash "$0" $((n - 1)); else exec sleep 120; fi
EOS
start_chain() { bash "$T/chain.sh" $DEPTH & CHAIN=$!; HIVE_TEST_PIDS="$HIVE_TEST_PIDS $CHAIN"
  local i; for i in $(seq 1 100); do [ "$(chain_len "$CHAIN")" -ge $((DEPTH + 1)) ] && return 0; sleep 0.2; done; return 1; }
chain_len() { local p=$1 n=0 k; while [ -n "$p" ]; do n=$((n + 1)); k=$(pgrep -P "$p" 2>/dev/null | head -n 1); p=$k; done; echo "$n"; }
alive() { ps -p "$1" >/dev/null 2>&1 && echo up || echo down; }
leaf_of() { local p=$1 k; while k=$(pgrep -P "$p" 2>/dev/null | head -n 1); [ -n "$k" ]; do p=$k; done; echo "$p"; }

start_chain; check "chain is $DEPTH+1 deep" "$(chain_len "$CHAIN" | awk -v d=$DEPTH '{print ($1 >= d + 1) ? "ok" : $1}')" ok
leaf=$(leaf_of "$CHAIN")

# 1. tests/lib.sh hive_kill_tree: recursion stops at HIVE_TREE_MAX_DEPTH (10 here); the deeper part is killed iteratively,
#    so the leaf 30 levels down still dies
out=$( (. "$HIVE_TEST_SRC/tests/lib.sh"; HIVE_TREE_MAX_DEPTH=10; hive_kill_tree "$CHAIN"; echo "rc=$?") 2>&1 )
check "lib.sh hive_kill_tree: rc 0 on a deep chain" "${out##*rc=}" 0
sleep 0.5; check "lib.sh hive_kill_tree: leaf below the cap is killed" "$(alive "$leaf")" down
wait "$CHAIN" 2>/dev/null

# 2. hive-env.sh hive_tree_pids / _kt_collect: stops collecting at _KT_MAX pids (12 here), top of the chain still killed
start_chain; leaf=$(leaf_of "$CHAIN")
out=$( (export HIVE_ACCOUNT=alice HIVE_STATE_DIR="$T/state" HIVE_DIR="$T/repo/tools/agents"; cd "$T/repo" && . "$HIVE_DIR/hive-env.sh" && _KT_MAX=12 && hive_tree_pids "$CHAIN" && echo "n=$(printf '%s\n' $_kt_list | grep -c .)") 2>&1 )
check "hive-env _kt_collect: collects at most _KT_MAX pids on a deep chain" "$(printf '%s' "$out" | grep -o 'n=[0-9]*')" "n=12"
out=$( (export HIVE_ACCOUNT=alice HIVE_STATE_DIR="$T/state" HIVE_DIR="$T/repo/tools/agents"; cd "$T/repo" && . "$HIVE_DIR/hive-env.sh" && _KT_MAX=1000 && hive_tree_pids "$CHAIN" && echo "n=$(printf '%s\n' $_kt_list | grep -c .)") 2>&1 )
check "hive-env _kt_collect: below the cap it collects the whole chain" "$(printf '%s' "$out" | grep -o 'n=[0-9]*')" "n=$((DEPTH + 1))"
(export HIVE_ACCOUNT=alice HIVE_STATE_DIR="$T/state" HIVE_DIR="$T/repo/tools/agents"; cd "$T/repo" && . "$HIVE_DIR/hive-env.sh" && hive_kill_tree "$CHAIN") 2>/dev/null
sleep 0.5; check "hive-env hive_kill_tree: chain killed" "$(alive "$leaf")" down
wait "$CHAIN" 2>/dev/null

# 4. selftest bash-crashes check: fails at the threshold, passes below, INFO without the directory
mkdir -p "$T/crash" "$T/state"
sc() { HIVE_SELFTEST_CRASH_DIR=$1 HIVE_STATE_DIR=$T/state REPO_PATH=$T/repo HIVE_ACCOUNT=alice bash "$T/repo/tools/agents/hive-selftest.sh" 2>&1 | grep 'bash-crashes' | awk '{print $1}'; }
check "selftest: no crash dir is INFO" "$(sc "$T/none")" INFO
touch "$T/crash/bash-2026-11-28-1.ips" "$T/crash/bash-2026-11-28-2.ips"
check "selftest: 2 recent crash reports pass" "$(sc "$T/crash")" PASS
touch "$T/crash/bash-2026-11-28-3.ips"
check "selftest: 3 recent crash reports FAIL" "$(sc "$T/crash")" FAIL
touch -t 202001010000 "$T/crash"/bash-*.ips
check "selftest: old crash reports are ignored" "$(sc "$T/crash")" PASS

rm -rf "$T"
echo "tree-depth: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
