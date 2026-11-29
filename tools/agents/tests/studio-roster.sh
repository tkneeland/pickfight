#!/bin/bash
# Offline test for the studio roster (epic #44): account confs in the studio repo's accounts/<handle>.conf, cached by
# hive_studio_sync, read by hive-env.sh (hive_acct_path, hive_handles, hive_rank_of, hive_conf_of), with the game repo's
# tools/agents/accounts/<handle>.conf as the fallback so no machine breaks mid-rollout; hive-roster.sh status|retire.
# gh is stubbed (no network); scratch state and cache.   bash tools/agents/tests/studio-roster.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-roster-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" "STUDIO_REPO=example/studio" || exit 1
mkdir -p "$T/bin" "$T/state" "$T/cache" "$T/remote"
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
# gh api repos/example/studio/contents/accounts [--jq ...] lists $HIVE_TEST_REMOTE; .../accounts/<f> prints that file; others 404
echo "$*" >> "$HIVE_TEST_REMOTE/../gh.log"
[ -f "$HIVE_TEST_REMOTE/../down" ] && { echo "HTTP 502" >&2; exit 1; }
case "$*" in
  "api repos/example/studio/contents/accounts --jq"*) [ -f "$HIVE_TEST_REMOTE/../404" ] && { echo "Not Found (HTTP 404)"; exit 1; }; ls "$HIVE_TEST_REMOTE";;
  "api repos/example/studio/contents/accounts/"*) f=${2##*/}; [ -f "$HIVE_TEST_REMOTE/$f" ] && cat "$HIVE_TEST_REMOTE/$f" || { echo "Not Found (HTTP 404)"; exit 1; };;
  "api repos/example/studio/contents/hive/"*) echo "Not Found (HTTP 404)"; exit 1;;
  *) exit 1;;
esac
STUB
chmod +x "$T/bin/gh"; hive_stub_jq "$T/bin"
git init -q "$T/root"; git -C "$T/root" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state HIVE_STUDIO_CACHE=$T/cache REPO_PATH=$T/root HIVE_TEST_REMOTE=$T/remote
hive_require_stub "$T/bin" gh
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
env_do() { HIVE_ACCOUNT=$1 bash -c '. "$1/hive-env.sh" || exit 1; eval "$2"' _ "$AG" "$2"; }   # env_do <account> '<code>'
sync() { rm -f "$T/cache/.synced-at"; env_do alice 'hive_studio_sync'; }

# --- before any sync: the repo confs govern (no machine breaks mid-rollout)
check "fallback: rank from the repo conf" "$(env_do bob 'hive_rank_of bob')" 2
check "fallback: handles from the repo" "$(env_do alice 'hive_handles | tr "\n" " "')" "alice bob carol dave "
check "fallback: source" "$(env_do bob 'hive_acct_path bob; echo $acct_src')" repo

# --- the studio roster: bob moves to rank 7 with a new name; erin exists only in the studio; REPO_PATH in it is ignored
printf 'ROLE=dev\nSUCCESSION_RANK=7\nDISPLAY_NAME="Bobby"  # studio\nREPO_PATH=/nowhere/else\nINSTALL_CMD="echo hi"\nTZ=America/Chicago\n' > "$T/remote/bob.conf"
printf 'ROLE=dev\nSUCCESSION_RANK=5\nDISPLAY_NAME="Erin"\n' > "$T/remote/erin.conf"
printf 'ROLE=triagemaster\nSUCCESSION_RANK=1\nDISPLAY_NAME="Alice"\n' > "$T/remote/alice.conf"
printf 'README\n' > "$T/remote/README.md"
sync
check "synced: studio conf cached" "$(test -s "$T/cache/accounts/bob.conf" && echo yes)" yes
check "synced: non-conf files skipped" "$(test -e "$T/cache/accounts/README.md" && echo yes || echo no)" no
check "studio: source" "$(env_do bob 'hive_acct_path bob; echo $acct_src')" studio
check "studio: rank from the studio conf" "$(env_do bob 'hive_rank_of bob')" 7
check "studio: conf key (comment and quotes stripped)" "$(env_do bob 'hive_conf_of bob DISPLAY_NAME')" Bobby
check "studio: loaded settings win" "$(env_do bob 'echo $TZ')" America/Chicago
check "studio: REPO_PATH is per project, not taken from the studio conf" "$(env_do bob 'echo ${REPO_PATH:-unset}')" "$T/root"
check "studio: INSTALL_CMD is per project, not taken from the studio conf" "$(env_do bob 'echo ${INSTALL_CMD:-unset}')" unset
check "studio: an account with no studio conf falls back per handle" "$(env_do carol 'hive_acct_path carol; echo $acct_src')" repo
check "studio: handles are the union, each once" "$(env_do alice 'hive_handles | sort | tr "\n" " "')" "alice bob carol dave erin "
check "studio: an account only in the studio can run" "$(env_do erin 'echo $HIVE_ACCOUNT $SUCCESSION_RANK')" "erin 5"
check "studio: queue by rank across both sources" "$(env_do alice 'hive_queue | tr "\n" " "')" "alice carol dave erin bob "

# --- the repo conf alone still wins nothing once the studio has the handle, and a repo conf may keep REPO_PATH (no studio conf)
printf 'REPO_PATH=%s\n' "$T/root" >> "$AG/accounts/carol.conf"
check "repo conf keeps REPO_PATH" "$(env_do carol 'echo $REPO_PATH')" "$T/root"

# --- in-flight claims survive: claims are issue assignees by handle, state is $HIVE_STATE; the migration touches neither
mkdir -p "$T/state"; echo "claim-42" > "$T/state/stuck"
sync; check "state untouched by a sync" "$(cat "$T/state/stuck")" claim-42

# --- GitHub down: the last copy is kept; a 404 on the folder falls back to the repo confs; a deleted conf is dropped
touch "$T/down"; sync
check "gh down: cache kept" "$(env_do bob 'hive_rank_of bob')" 7
rm -f "$T/down"; rm -f "$T/remote/erin.conf"; sync
check "listing without erin: erin dropped" "$(test -e "$T/cache/accounts/erin.conf" && echo yes || echo no)" no
check "listing without erin: bob kept" "$(env_do bob 'hive_rank_of bob')" 7
touch "$T/404"; sync
check "404 on accounts/: back to the repo conf" "$(env_do bob 'hive_rank_of bob')" 2
rm -f "$T/404"; sync

# --- hive-roster.sh
out=$(env_do alice 'bash "$HIVE_DIR/hive-roster.sh" status')
case $out in *"bob  reads=studio  differs: "*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL status bob: $out";; esac
case $out in *"carol  reads=repo  repo only"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL status carol: $out";; esac
case $out in *REPO_PATH*) fail=$((fail+1)); echo "FAIL status lists REPO_PATH as a difference";; *) pass=$((pass+1));; esac
env_do alice 'bash "$HIVE_DIR/hive-roster.sh" retire' >/dev/null 2>&1; check "retire refused while a local handle is not in the studio" "$?" 1
check "retire refused: nothing deleted" "$(test -f "$AG/accounts/bob.conf" && echo kept)" kept
# add the missing handles to the studio; alice and bob differ or match
for h in carol dave; do cp "$AG/accounts/$h.conf" "$T/remote/$h.conf"; done
sync
out=$(env_do alice 'bash "$HIVE_DIR/hive-roster.sh" retire')
check "retire keeps a differing conf (bob)" "$(test -f "$AG/accounts/bob.conf" && echo kept)" kept
check "retire removes an identical conf (carol)" "$(test -f "$AG/accounts/carol.conf" && echo kept || echo gone)" gone
check "retire keeps _shared.conf" "$(test -f "$AG/accounts/_shared.conf" && echo kept)" kept
env_do alice 'bash "$HIVE_DIR/hive-roster.sh" retire --force' >/dev/null 2>&1
check "retire --force removes the rest" "$(ls "$AG/accounts" | grep -v '^_shared.conf$' | tr -d '\n')" ""
check "after retire the studio still serves every account" "$(env_do carol 'echo $HIVE_ACCOUNT $SUCCESSION_RANK')" "carol 3"
check "after retire: handles come from the studio" "$(env_do alice 'hive_handles | sort | tr "\n" " "')" "alice bob carol dave "

rm -rf "$T"
echo "studio-roster: $pass passed, $fail failed"; [ "$fail" = 0 ]
