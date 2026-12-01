#!/bin/bash
# Offline test for hive-tm-check.sh's repo-access check (issue #238): the triagemaster must read STUDIO_REPO and push to every
# stacked repo. A 404/403 on any of them is a FAIL naming the repos (a WARN on a non-holder); no push on a stacked repo is a
# FAIL; a network error is not judged; all readable passes. Stub gh, no network.
#   bash tools/agents/tests/tm-check-access.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-tmaccess-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" "STUDIO_REPO=example/studio
DISCORD=0" || exit 1
mkdir -p "$T/bin" "$T/state" "$T/studio" "$T/gh"
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
# gh api repos/<owner/repo> -q .permissions.push: the answer comes from $GHD/<owner__repo>.access
#   push (default) -> "true", readonly -> "false", missing -> HTTP 404, forbidden -> HTTP 403, blip -> a network error
case "$1 $2" in
  "api user") echo alice;;
  "api repos/"*)
    case $2 in repos/*/*/*) echo '[]'; exit 0;; esac
    r=${2#repos/}; f="$GHD/${r/\//__}.access"; a=push; [ -f "$f" ] && a=$(cat "$f")
    case $a in
      push) echo true;; readonly) echo false;;
      missing) echo "gh: Not Found (HTTP 404)" >&2; exit 1;;
      forbidden) echo "gh: Resource not accessible (HTTP 403)" >&2; exit 1;;
      blip) echo "dial tcp: connection reset" >&2; exit 1;;
    esac;;
  *) echo '[]';;
esac
STUB
chmod +x "$T/bin/gh"; hive_stub_jq "$T/bin"
git init -q "$T/root"; git -C "$T/root" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state HIVE_STUDIO_CACHE=$T/studio REPO_PATH=$T/root GHD=$T/gh HIVE_TM_CHECK_SKIP_PROCS=1
hive_require_stub "$T/bin" gh
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
trim() { awk -F: '{ print $1 ":" $2 }'; }
tmc() { HIVE_ACCOUNT=${ACCT:-alice} bash "$AG/hive-tm-check.sh" 2>/dev/null | grep -i 'cannot read\|no push access\|can read the studio'; }
touch "$T/studio/.synced-at"
echo alice > "$T/state/triagemaster"
printf 'example/hive\nexample/project\nexample/game2\n' > "$T/studio/projects.conf"
ok="PASS alice can read the studio repo and reach every stacked repo"
check "all readable: passes" "$(tmc)" "$ok"
echo missing > "$T/gh/example__studio.access"
check "studio repo 404: FAIL naming it" "$(tmc | trim)" "FAIL alice cannot read: example/studio"
echo push > "$T/gh/example__studio.access"; echo missing > "$T/gh/example__hive.access"; echo forbidden > "$T/gh/example__game2.access"
check "stacked repos 404/403: FAIL naming both" "$(tmc | trim)" "FAIL alice cannot read: example/hive example/game2"
check "not the holder: WARN, not FAIL" "$(ACCT=bob tmc | trim)" "WARN bob cannot read: example/hive example/game2"
rm -f "$T/gh/example__game2.access"; echo readonly > "$T/gh/example__hive.access"
check "read-only stacked repo: FAIL no push" "$(tmc | trim)" "FAIL alice has no push access to: example/hive"
echo readonly > "$T/gh/example__studio.access"; rm -f "$T/gh/example__hive.access"
check "read-only studio repo is enough" "$(tmc)" "$ok"
echo blip > "$T/gh/example__hive.access"
check "network error is not judged" "$(tmc)" "$ok"
rm -f "$T/gh/"*.access; HIVE_ACCOUNT=alice bash "$AG/hive-tm-check.sh" >/dev/null 2>&1; rc=$?
echo missing > "$T/gh/example__studio.access"; HIVE_ACCOUNT=alice bash "$AG/hive-tm-check.sh" >/dev/null 2>&1; rc2=$?
check "exit code is 0 when all readable" "$rc" "0"
check "exit code is 1 when the studio is unreadable" "$rc2" "1"
echo "tm-check-access: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
