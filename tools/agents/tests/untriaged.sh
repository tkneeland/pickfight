#!/bin/bash
# Regression test for #205: the UNTRIAGED wake loop. hive-triage-watch.sh accepted only p1/p2/p3 while hive-tm-check.sh accepted
# high/medium/low too, so the watcher woke every poll for issues that were already triaged. Both now call hive_untriaged
# (hive-env.sh): this checks the shared definition, that tm-check's count agrees with it on one fixture set, and that neither
# script keeps its own priority list. Stub gh, no network.   bash tools/agents/tests/untriaged.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-untriaged-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" "DECISIONS_ISSUE=1
META_TICKETS=\"2\"" || exit 1
mkdir -p "$T/bin" "$T/state" "$T/gh"
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
case "$1 $2" in
  "api user") echo alice;;
  "api --paginate") case $3 in */issues\?*) cat "$GHD/issues.json";; *) echo '[]';; esac;;
  *) echo '[]';;
esac
STUB
chmod +x "$T/bin/gh"; hive_stub_jq "$T/bin"
git init -q "$T/root"; git -C "$T/root" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state REPO_PATH=$T/root GHD=$T/gh HIVE_TM_CHECK_SKIP_PROCS=1 HIVE_ACCOUNT=alice
hive_require_stub "$T/bin" gh
. "$AG/hive-env.sh" || exit 1
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
iss() { printf '{"number":%s,"labels":%s,"assignees":%s}' "$1" "$2" "$3"; }
own='[{"login":"bob"}]'
# the fixture set: 10 high, 11 medium, 12 low, 13 critical, 14 p1, 15 p2, 16 p3 are triaged; 20 no label, 21 only a non-priority
# label, 22 priority but no assignee, 3 is a PR, 1 and 2 are decisions/meta (skipped)
set_json="[$(iss 10 '[{"name":"high"}]' "$own"),$(iss 11 '[{"name":"medium"}]' "$own"),$(iss 12 '[{"name":"low"}]' "$own"),$(iss 13 '[{"name":"critical"}]' "$own"),$(iss 14 '[{"name":"p1"}]' "$own"),$(iss 15 '[{"name":"p2"}]' "$own"),$(iss 16 '[{"name":"p3"}]' "$own"),$(iss 20 '[]' "$own"),$(iss 21 '[{"name":"enhancement"}]' "$own"),$(iss 22 '[{"name":"high"}]' '[]'),
 {\"number\":3,\"pull_request\":{},\"labels\":[],\"assignees\":[]},$(iss 1 '[]' '[]'),$(iss 2 '[]' '[]')]"
set_json=${set_json//\\\"/\"}
got=$(hive_untriaged "$set_json" " 1 2 " | tr '\n' ' ')
check "only high is triaged" "$(hive_untriaged "[$(iss 10 '[{"name":"high"}]' "$own")]")" ""
check "only p2 is triaged" "$(hive_untriaged "[$(iss 15 '[{"name":"p2"}]' "$own")]")" ""
check "no priority is untriaged" "$(hive_untriaged "[$(iss 20 '[]' "$own")]")" "20"
check "fixture set" "$got" "20 21 22 "
# tm-check (check 6) counts the same set; the watcher's u is this same call, so an empty set means no UNTRIAGED wake
echo "$set_json" > "$T/gh/issues.json"
check "tm-check agrees with the helper" "$(bash "$AG/hive-tm-check.sh" 2>/dev/null | grep -i 'missing a priority' | cut -c1-12)" "WARN 3 open "
echo "[$(iss 10 '[{"name":"high"}]' "$own"),$(iss 11 '[{"name":"low"}]' "$own"),$(iss 15 '[{"name":"p2"}]' "$own")]" > "$T/gh/issues.json"
check "tm-check: all triaged" "$(bash "$AG/hive-tm-check.sh" 2>/dev/null | grep -i 'no untriaged')" "PASS no untriaged issues"
check "watcher: no UNTRIAGED wake for triaged issues" "$(hive_untriaged "$(cat "$T/gh/issues.json")" " 1 2 " | tr '\n' ' ')" ""
# neither script keeps a private priority list, and both use the shared helper
for f in hive-triage-watch.sh hive-tm-check.sh; do
  check "$f uses hive_untriaged" "$(grep -c 'hive_untriaged ' "$AG/$f")" 1
  check "$f has no private priority ERE" "$(grep -c 'critical|high|medium|low' "$AG/$f")" 0
done
rm -rf "$T"
echo "untriaged: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
