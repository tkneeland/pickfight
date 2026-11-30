#!/bin/bash
# Offline test for hive_timeout (hive-env.sh) and its use on the daemon path (issue #230): a gh that never answers (a half-open
# connection after sleep) must not hang hive-tm-check.sh, so the beacon tick (hive-beacon.sh -> hive-tm-fire.sh -> hive-tm-check.sh)
# always ends. Fake gh that sleeps, scratch state, no network. Runs the helper's native path (timeout/gtimeout when present) and the
# bash fallback (HIVE_TIMEOUT_FALLBACK=1).   bash tools/agents/tests/hive-timeout.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-timeout-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
mkdir -p "$T/bin" "$T/state"
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
# a gh that hangs: the sleep is a child, like a stuck network read
sleep 60
echo '[]'
STUB
chmod +x "$T/bin/gh"; hive_stub_jq "$T/bin"
git init -q "$T/root"; git -C "$T/root" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state REPO_PATH=$T/root HIVE_ACCOUNT=alice HIVE_TM_CHECK_SKIP_PROCS=1 HIVE_GH_TIMEOUT=1 TMPDIR=$T
hive_require_stub "$T/bin" gh
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
. "$AG/hive-env.sh" || exit 1
for mode in native fallback; do
  if [ $mode = fallback ]; then export HIVE_TIMEOUT_FALLBACK=1; else unset HIVE_TIMEOUT_FALLBACK; fi
  hive_timeout 5 true; check "$mode: a fast command passes" "$?" 0
  hive_timeout 5 bash -c 'exit 7'; check "$mode: its exit code is kept" "$?" 7
  check "$mode: its output is kept" "$(hive_timeout 5 echo hi)" hi
  t0=$(date +%s); out=$(hive_timeout 1 gh api user); rc=$?; t1=$(date +%s)
  check "$mode: a hanging gh is killed (rc 124)" "$rc" 124
  check "$mode: ... within seconds, not 60 (and a \$(...) around it returns)" "$([ $((t1 - t0)) -le 10 ] && echo ok)" ok
  check "$mode: ... leaving no marker file" "$(ls -A "$T" | grep -c '^.hive-timeout')" 0
  # the real consumer: hive-tm-check.sh with every gh hanging finishes (a FAIL line for gh, not a hang)
  t0=$(date +%s); out=$(bash "$AG/hive-tm-check.sh" 2>/dev/null); t1=$(date +%s)
  check "$mode: tm-check ends with every gh hanging (<= 40 s, got $((t1 - t0)))" "$([ $((t1 - t0)) -le 40 ] && echo ok)" ok
  check "$mode: tm-check reports gh as not signed in" "$(printf '%s' "$out" | grep -c 'gh is not signed in')" 1
done
echo "hive-timeout: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
