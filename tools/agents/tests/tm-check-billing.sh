#!/bin/bash
# Offline test for hive-tm-check.sh check 8 (#244): a red main whose run failed only because GitHub refused to start the job
# (billing annotation, job with no steps) is a WARN BILLING owner-action line, never the "fire, fix or revert" FAIL; a real
# failing run still FAILs. Stub gh, no network.
#   bash tools/agents/tests/tm-check-billing.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-tmbill-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" "" || exit 1
mkdir -p "$T/bin" "$T/state" "$T/studio" "$T/gh"
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
# run list -> $GHD/runs.json; run view -> $GHD/jobs.json; check-run annotations -> $GHD/annot.json
case "$1 $2" in
  "api user") echo alice;;
  "run list") cat "$GHD/runs.json";;
  "run view") cat "$GHD/jobs.json";;
  "api repos/"*) cat "$GHD/annot.json";;
  *) echo '[]';;
esac
STUB
chmod +x "$T/bin/gh"; hive_stub_jq "$T/bin"
git init -q "$T/root"; git -C "$T/root" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state HIVE_STUDIO_CACHE=$T/studio REPO_PATH=$T/root GHD=$T/gh HIVE_TM_CHECK_SKIP_PROCS=1
hive_require_stub "$T/bin" gh
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
tmc() { HIVE_ACCOUNT=alice bash "$AG/hive-tm-check.sh" 2>/dev/null | grep -i "red for\|BILLING\|just went red\|green"; }
touch "$T/studio/.synced-at"; echo alice > "$T/state/triagemaster"
echo '[{"conclusion":"failure","status":"completed","createdAt":"2020-01-01T00:00:00Z","workflowName":"CI","databaseId":77}]' > "$T/gh/runs.json"
# billing-blocked: the job has no steps and its annotation names the payment problem
echo '{"jobs":[{"databaseId":9,"steps":[]}]}' > "$T/gh/jobs.json"
echo '[{"message":"The job was not started because recent account payments have failed or your spending limit needs to be increased."}]' > "$T/gh/annot.json"
out=$(tmc)
case $out in *"WARN BILLING "*"owner must fix Billing & plans"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL billing line: got '$out'";; esac
case $out in *"fix or revert"*|*"FAIL"*) fail=$((fail+1)); echo "FAIL billing must not be a red-main FAIL: '$out'";; *) pass=$((pass+1));; esac
# a real failure: the job ran steps (annotation irrelevant) -> still FAIL
echo '{"jobs":[{"databaseId":9,"steps":[{"name":"test"}]}]}' > "$T/gh/jobs.json"
echo '[{"message":"Process completed with exit code 1."}]' > "$T/gh/annot.json"
check "real failure still FAILs" "$(tmc)" "FAIL main is red for 30 min+ (CI): fire (rule 9), fix or revert"
# no steps but a different annotation (not billing) -> still FAIL
echo '{"jobs":[{"databaseId":9,"steps":[]}]}' > "$T/gh/jobs.json"
check "stepless non-billing job still FAILs" "$(tmc)" "FAIL main is red for 30 min+ (CI): fire (rule 9), fix or revert"
echo "tm-check-billing: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
