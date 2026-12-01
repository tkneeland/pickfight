#!/bin/bash
# Offline test for issue #242: TM eligibility needs repo access. hive_repo_access computes the fact (studio read, push on every
# stacked repo; 404/403 or push=false -> 0, a network blip is not judged) and caches it; hive-beacon.sh publishes repo_access=;
# hive_beacon / hive_tm_facts / hive_viable read a peer's repo_access=0 as not eligible, and no field (an old install) as eligible.
# Stub gh, no network.   bash tools/agents/tests/repo-access.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-repoaccess-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" "STUDIO_REPO=example/studio" || exit 1
mkdir -p "$T/bin" "$T/state" "$T/studio" "$T/gh"
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
# gh api repos/<owner/repo> -q .permissions.push: the answer comes from $GHD/<owner__repo>.access (push default, readonly, missing, forbidden, blip)
echo "gh $*" >> "$GHD/calls.log"
case $2 in
  repos/*/*/*) echo '[]'; exit 0;;
  repos/*)
    r=${2#repos/}; f="$GHD/${r/\//__}.access"; a=push; [ -f "$f" ] && a=$(cat "$f")
    case $a in
      push) echo true;; readonly) echo false;;
      missing) echo "gh: Not Found (HTTP 404)" >&2; exit 1;;
      forbidden) echo "gh: Resource not accessible (HTTP 403)" >&2; exit 1;;
      blip) echo "dial tcp: connection reset" >&2; exit 1;;
      ratelimit) echo "gh: API rate limit exceeded for user ID 1. (HTTP 403)" >&2; exit 1;;
      secondary) echo "gh: You have exceeded a secondary rate limit. (HTTP 403)" >&2; exit 1;;
      ratelimit-lc) echo "gh: HTTP 403: Rate Limit hit, retry later" >&2; exit 1;;
      hang) exec sleep 20;;
    esac;;
  *) echo '[]';;
esac
STUB
chmod +x "$T/bin/gh"; hive_stub_jq "$T/bin"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/curl"; chmod +x "$T/bin/curl"
git init -q "$T/root"; git -C "$T/root" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state HIVE_STUDIO_CACHE=$T/studio REPO_PATH=$T/root GHD=$T/gh
hive_require_stub "$T/bin" gh
S=$T/state; INBOX=$S/msg-inbox.log
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
env_do() { HIVE_ACCOUNT=$1 bash -c '. "$1/hive-env.sh" || exit 1; eval "$2"' _ "$AG" "$2"; }
touch "$T/studio/.synced-at"
printf 'example/hive\nexample/project\nexample/game2\n' > "$T/studio/projects.conf"
printf '# queue\nalice=on\nbob=on\n' > "$T/studio/accounts-active.conf"
acc() { rm -f "$S/.repo-access"; env_do alice 'hive_repo_access; echo "${ra_v:-none}"'; }

# 1 hive_repo_access
check "all readable and pushable: 1" "$(acc)" 1
echo missing > "$GHD/example__studio.access"
check "studio repo 404: 0" "$(acc)" 0
echo readonly > "$GHD/example__studio.access"
check "read-only studio repo is enough: 1" "$(acc)" 1
echo forbidden > "$GHD/example__game2.access"
check "stacked repo 403: 0" "$(acc)" 0
rm -f "$GHD/example__game2.access"; echo readonly > "$GHD/example__hive.access"
check "read-only stacked repo: 0" "$(acc)" 0
rm -f "$GHD/example__hive.access"; echo blip > "$GHD/example__hive.access"
check "a network blip is not judged: unknown" "$(acc)" none
echo "$(( $(date +%s) - 10 )) 0" > "$S/.repo-access"
check "a blip keeps the last (stale) value" "$(env_do alice 'HIVE_ACCESS_TTL_SECS=1 hive_repo_access; echo "$ra_v"')" 0
rm -f "$GHD/example__hive.access"
# a rate-limit 403 (any wording) is a blip, not no-access: unknown with no cache, the last value kept with one, nothing cached
for rl in ratelimit secondary ratelimit-lc; do
  echo $rl > "$GHD/example__game2.access"
  check "$rl 403 is not judged: unknown" "$(acc)" none
  check "$rl 403 caches nothing" "$([ -f "$S/.repo-access" ] && echo cached || echo none)" none
  echo "$(( $(date +%s) - 10 )) 1" > "$S/.repo-access"
  check "$rl 403 keeps the last value (1)" "$(env_do alice 'HIVE_ACCESS_TTL_SECS=1 hive_repo_access; echo "$ra_v"')" 1
  check "$rl 403 does not overwrite the cache" "$(cut -d' ' -f2 "$S/.repo-access")" 1
done
rm -f "$GHD/example__game2.access"
# a gh that hangs is killed by hive_timeout and counts as a blip too
echo hang > "$GHD/example__game2.access"
check "a hung gh is a blip: unknown" "$(rm -f "$S/.repo-access"; env_do alice 'HIVE_GH_TIMEOUT=1 hive_repo_access; echo "${ra_v:-none}"')" none
echo "$(( $(date +%s) - 10 )) 1" > "$S/.repo-access"
check "a hung gh keeps the last value (1)" "$(env_do alice 'HIVE_GH_TIMEOUT=1 HIVE_ACCESS_TTL_SECS=1 hive_repo_access; echo "$ra_v"')" 1
rm -f "$GHD/example__game2.access"
# cache: fresh answer is reused with no gh call, stale one is recomputed
: > "$GHD/calls.log"; echo "$(date +%s) 0" > "$S/.repo-access"
check "a fresh cache is reused" "$(env_do alice 'hive_repo_access; echo "$ra_v"')" 0
check "...with no gh call" "$(grep -c . "$GHD/calls.log")" 0
echo "$(( $(date +%s) - 4000 )) 0" > "$S/.repo-access"
check "a stale cache is recomputed" "$(env_do alice 'hive_repo_access; echo "$ra_v"')" 1
rm -f "$S/.repo-access"

# 2 a peer's beacon: repo_access=0 is not viable and not eligible; no field stays viable
now=$(date +%s)
iso() { env_do alice "TZ=UTC hive_epoch_fmt $1 +%Y-%m-%dT%H:%M:%SZ"; }
far=$(iso $((now + 4 * 86400))); r5=$(iso $((now + 3600)))
usage() { echo "$((now - 60))|$1|USAGE|10% 20% $far r5=$r5 agents=1 $2"; }
{ usage bob "repo_access=0"; } > "$INBOX"
check "peer repo_access=0: hive_viable says no" "$(env_do alice 'hive_viable bob && echo viable || echo no')" no
check "peer repo_access=0: the fact is 0" "$(env_do alice 'hive_tm_facts' | awk '$2=="bob"{print $NF}')" 0
{ usage bob "repo_access=1"; } > "$INBOX"
check "peer repo_access=1: viable" "$(env_do alice 'hive_viable bob && echo viable || echo no')" viable
check "peer repo_access=1: the fact is 1" "$(env_do alice 'hive_tm_facts' | awk '$2=="bob"{print $NF}')" 1
{ usage bob ""; } > "$INBOX"
check "peer with no field (old install): viable" "$(env_do alice 'hive_viable bob && echo viable || echo no')" viable
check "peer with no field: the fact is 1" "$(env_do alice 'hive_tm_facts' | awk '$2=="bob"{print $NF}')" 1
# the rule on those facts: alice (leased, no access) loses the role to bob
printf '%s|alice|TICK|ok\n%s|bob|TICK|ok\n' "$((now - 30))" "$((now - 30))" >> "$INBOX"
{ usage alice "repo_access=0"; usage bob ""; printf '%s|alice|TICK|ok\n%s|bob|TICK|ok\n' "$((now - 30))" "$((now - 30))"; } > "$INBOX"
env_do carol 'hive_tm_eval; echo "$tm_holder $tm_reason"' > "$T/verdict"
check "the role skips a leased account without repo access" "$(cat "$T/verdict")" "bob leased"

# 3 own beacon: repo_access= is published, only when known, and a change makes it due
base=1794663000
printf '{"rate_limits":{"five_hour":{"used_percentage":10,"resets_at":%s},"seven_day":{"used_percentage":20,"resets_at":%s}}}' $((base + 10000)) $((base + 400000)) > "$S/usage-snapshot.json"
echo "HIVE_MSG_TOPIC=hive-testtopic" > "$S/msg.conf"
printf '%s\n' '#!/bin/bash' 'echo "curl $* | $(cat | tr "\n" " ")" >> "$HIVE_TEST_LOG"; w=""; while [ $# -gt 0 ]; do [ "$1" = -w ] && w=$2; shift; done; [ -n "$w" ] && printf 200; exit 0' > "$T/bin/curl"
export HIVE_TEST_LOG=$T/sent.log HIVE_READY_REFRESH=0 WATCH_PEERS=bob; : > "$HIVE_TEST_LOG"; : > "$GHD/calls.log"
beacon() { HIVE_ACCOUNT=alice HIVE_NOW=$((base + $1 * 60)) bash "$AG/hive-beacon.sh" >/dev/null 2>&1; }   # beacon <minutes after base>
usage_lines() { grep -c ' USAGE ' "$HIVE_TEST_LOG"; true; }
last_usage() { grep ' USAGE ' "$HIVE_TEST_LOG" | tail -n 1; }
rm -f "$S/.repo-access" "$S/.usage-last-sent" "$S/.usage-access-sent" "$GHD/"*.access
beacon 0
check "own beacon: USAGE sent" "$(usage_lines)" 1
case $(last_usage) in *" repo_access=1"*) check "own beacon: repo_access=1" ok ok;; *) check "own beacon: repo_access=1 ($(last_usage))" no ok;; esac
echo missing > "$GHD/example__studio.access"
beacon 20; check "cached an hour: a 20 min later beacon sends nothing" "$(usage_lines)" 1
beacon 61
check "access lost: the change is due and sent" "$(usage_lines)" 2
case $(last_usage) in *" repo_access=0"*) check "own beacon: repo_access=0" ok ok;; *) check "own beacon: repo_access=0 ($(last_usage))" no ok;; esac
check "own beacon: hive_beacon reads its own cache as 0" "$(env_do alice 'hive_beacon alice; echo "$b_access"')" 0

echo "repo-access: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
