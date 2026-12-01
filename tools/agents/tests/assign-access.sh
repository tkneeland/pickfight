#!/bin/bash
# Offline test for hive_can_assign / hive_assign in hive-env.sh (#225): `gh issue edit --add-assignee` exits 0 and silently
# drops an assignee without repo access (match3#160 to schans2), so the shared helper asks the collaborators API first (204 yes,
# 404 no, anything else unknown and never "no access"), caches a definite answer briefly, and verifies the assignee stuck.
# gh is a stub. The call sites (tick auto-assign, order assign, stack next/claim) are covered in tm-state.sh and stack.sh.
#   bash tools/agents/tests/assign-access.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-assign-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
mkdir -p "$T/state" "$T/bin"
git init -q "$T/root"; git -C "$T/root" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
# collaborators: 404 for $D/noaccess.<handle>, HTTP 502 for $D/apierr, else 204. issue edit adds the assignee unless
# $D/drop exists (GitHub's silent drop: exit 0, nothing changes) or $D/edit.fail exists. issues/<n> serves $D/issue-<n>.json.
echo "$*" >> "$HIVE_TEST_LOG"; D=$HIVE_TEST_DIR
case "$*" in
  "api repos/example/project/collaborators/"*)
    [ -e "$D/apierr" ] && { echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1; }
    [ -e "$D/noaccess.${2##*/}" ] && { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }; exit 0;;
  "issue edit"*)
    [ -e "$D/edit.fail" ] && exit 1; [ -e "$D/drop" ] && exit 0
    for a in "$@"; do last=$a; done
    jq --arg h "$last" '.assignees += [{login: $h}]' "$D/issue-$3.json" > "$D/i.tmp" && mv "$D/i.tmp" "$D/issue-$3.json"; exit 0;;
  "api repos/example/project/issues/"*) cat "$D/issue-${2##*/}.json" 2>/dev/null || exit 1;;
  *) exit 1;;
esac
STUB
chmod +x "$T/bin/gh"; hive_stub_jq "$T/bin"
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state REPO_PATH=$T/root HIVE_TEST_LOG=$T/gh.log HIVE_TEST_DIR=$T
hive_require_stub "$T/bin" gh
HIVE_ACCOUNT=alice . "$AG/hive-env.sh" || exit 1
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
R=example/project
fresh() { rm -f "$T"/state/.can-assign.* "$T/noaccess".* "$T/apierr" "$T/drop" "$T/edit.fail"; echo '{"number":7,"state":"open","assignees":[]}' > "$T/issue-7.json"; : > "$T/gh.log"; }
rc() { "$@" >/dev/null 2>&1; echo $?; }
edits() { grep -c 'issue edit' "$T/gh.log"; }

# --- hive_can_assign
fresh
check "can_assign: 204 is yes" "$(rc hive_can_assign $R bob)" 0
touch "$T/noaccess.bob"; fresh; touch "$T/noaccess.bob"
check "can_assign: 404 is no" "$(rc hive_can_assign $R bob)" 1
fresh; touch "$T/apierr"
check "can_assign: an API error is unknown, not no" "$(rc hive_can_assign $R bob)" 2
check "can_assign: an unknown answer is not cached" "$(ls "$T"/state/.can-assign.* 2>/dev/null | wc -l | tr -d ' ')" 0
fresh; hive_can_assign $R bob; : > "$T/gh.log"; touch "$T/noaccess.bob"
check "can_assign: a cached yes wins over a changed answer" "$(rc hive_can_assign $R bob)" 0
check "can_assign: a definite answer is cached (no second API call)" "$(grep -c collaborators "$T/gh.log")" 0
export HIVE_ASSIGN_CACHE_SECS=0; check "can_assign: cache expiry re-asks" "$(rc hive_can_assign $R bob)" 1; unset HIVE_ASSIGN_CACHE_SECS

# --- hive_assign
fresh
check "assign: with access it sticks" "$(rc hive_assign $R 7 bob)" 0
check "assign: and the issue has the assignee" "$(jq -r '.assignees[0].login' "$T/issue-7.json")" bob
fresh; touch "$T/noaccess.bob"
check "assign: no access returns 3" "$(rc hive_assign $R 7 bob)" 3
check "assign: no access never edits the issue" "$(edits)" 0
check "assign: no access says why" "$(hive_assign $R 7 bob 2>&1 | grep -c 'bob has no repo access to example/project')" 1
fresh; touch "$T/drop"
check "assign: a silently dropped assignee is detected (2)" "$(rc hive_assign $R 7 bob)" 2
check "assign: and says so" "$(hive_assign $R 7 bob 2>&1 | grep -c 'did not take effect')" 1
fresh; touch "$T/edit.fail"
check "assign: gh refusing returns 1" "$(rc hive_assign $R 7 bob)" 1
fresh; touch "$T/apierr"
check "assign: an API error on the access check still assigns" "$(rc hive_assign $R 7 bob)" 0
fresh; touch "$T/apierr" "$T/drop"
check "assign: API error + dropped assignee: the post-check catches it" "$(rc hive_assign $R 7 bob)" 2
fresh; : > "$T/gh.log"; hive_assign $R 7 bob alice >/dev/null 2>&1
check "assign: a swap removes the old assignee in the same edit" "$(grep -c -- '--remove-assignee alice --add-assignee bob' "$T/gh.log")" 1
check "assign: handle match ignores case" "$(fresh; rc hive_assign $R 7 Bob)" 0

rm -rf "$T"
echo "assign-access: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
