#!/bin/bash
# Regression guard for issue #273: the hive posted a digest to the project's Discord #hive at 9:00 ET on 2026-12-01 although
# hive messaging is hub-only. Posting is now refused in ONE place (dcurl in hive-discord-env.sh). This test fails if
#  1 any script, workflow or hub source outside that file talks to discord.com / a webhook, or runs its own curl at Discord;
#  2 dcurl stops refusing writes (POST/PUT/PATCH/DELETE, any body), or stops allowing reads;
#  3 an entry point (hive-discord.sh post, hive-discord-bugs.sh reply/ack, hive-dev-idle-alert.sh --post, hive-failover.sh
#    takeover, hive-succession.sh's notices) still reaches Discord with a write;
#  4 the generated AT session prompt tells the session to post anything to Discord;
#  5 the hive-notify.sh DIGEST dedupe regresses (the 2026-12-01 digest was written twice).
# Offline: a stub curl records every call. macOS, Linux and Git Bash.   bash tools/agents/tests/discord-post-guard.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-dpg-test.XXXXXX") || exit 1; hive_test_guard
unset HIVE_DISCORD_ALLOW_POST   # the point of this test: the default, as production runs it
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }

# ---- 1 static scan ------------------------------------------------------------------------------------------------------------
SRC=$HIVE_TEST_SRC; ROOT=$(cd "$SRC/../.." && pwd); ALLOWED=hive-discord-env.sh
hits=""
for f in $(cd "$ROOT" && find template install.sh tests hub/src .github -type f \( -name '*.sh' -o -name '*.ps1' -o -name '*.mjs' -o -name '*.js' -o -name '*.ts' -o -name '*.tsx' -o -name '*.yml' -o -name '*.yaml' -o -name '*.cmd' -o -name '*.plist' \) 2>/dev/null); do
  case ${f##*/} in "$ALLOWED"|discord-post-guard.sh) continue;; esac
  # the endpoint, a webhook URL, or a curl/fetch/Invoke-RestMethod/Invoke-WebRequest line that names Discord
  if grep -nEi 'discord(app)?\.com|discord\.gg|/api/webhooks|hooks\.slack|(^|[^a-zA-Z_])(curl|wget|fetch|axios|Invoke-RestMethod|Invoke-WebRequest|iwr|irm)[^a-zA-Z_].*discord' "$ROOT/$f" >/dev/null 2>&1; then hits="$hits $f"; fi
done
check "no script reaches Discord outside $ALLOWED (found:$hits)" "$hits" ""
# the only curl in the Discord scripts is dcurl: no bare curl in the other Discord scripts
bare=""
for f in hive-discord.sh hive-discord-bugs.sh hive-failover.sh hive-dev-idle-alert.sh hive-succession.sh hive-notify.sh; do
  grep -nE '(^|[^a-zA-Z_])curl([^a-zA-Z_]|$)' "$SRC/$f" | grep -v '^[0-9]*:\s*#' >/dev/null && bare="$bare $f"
done
check "no bare curl in the Discord scripts (found:$bare)" "$bare" ""
# every dcurl caller is a known one, so a new writer has to be added here on purpose
callers=$(cd "$SRC" && grep -lE '(^|[^a-zA-Z_])dcurl ' *.sh | grep -vx "$ALLOWED" | tr '\n' ' ')
check "dcurl callers" "$callers" "hive-discord-bugs.sh hive-discord.sh hive-failover.sh "

# ---- 2 dcurl itself -----------------------------------------------------------------------------------------------------------
mkdir -p "$T/bin" "$T/state"
cat > "$T/bin/curl" <<EOF
#!/bin/bash
case " \$* " in *" -K "*) cfg=\$(cat);; *) cfg=;; esac
printf '%s | %s\n' "\$(printf '%s\n' "\$cfg" | sed -n 's/^url = "\(.*\)"/\1/p')" "\$*" >> "$T/curl.log"
case " \$* " in *" -w "*) printf 200; exit;; esac
echo '[]'
EOF
chmod +x "$T/bin/curl"; export PATH=$T/bin:$PATH; hive_require_stub "$T/bin" curl
: > "$T/curl.log"
( HIVE_STATE=$T/state; . "$SRC/hive-discord-env.sh"
  HIVE_DISCORD_TOKEN=tok
  r=$(dcurl "/channels/1/messages" -X POST -H "Content-Type: application/json" -d '{"content":"x"}' 2>/dev/null); echo "post:$?:${r:0:20}"
  r=$(dcurl "/channels/1/messages/2/reactions/x/@me" -X PUT 2>/dev/null); echo "put:$?"
  r=$(dcurl "/channels/1" -X PATCH -d '{}' 2>/dev/null); echo "patch:$?"
  r=$(dcurl "/channels/1/messages/2" -X DELETE 2>/dev/null); echo "delete:$?"
  r=$(dcurl "/channels/1/messages" -d '{"content":"x"}' 2>/dev/null); echo "body-only:$?"
  r=$(dcurl "/channels/1/messages?limit=5" 2>/dev/null); echo "get:$?:$r"
  r=$(dcurl "/guilds/1/channels" -X GET 2>/dev/null); echo "xget:$?:$r"
  for f in "-XPOST" "--request DELETE" "--request=PATCH" "-d{}" "-Fk=v" "--json {}"; do dcurl "/channels/1" $f >/dev/null 2>&1; echo "alt:$?"; done ) > "$T/out.txt"
check "dcurl POST refused" "$(grep '^post:' "$T/out.txt")" 'post:1:{"code": 0, "message'
check "dcurl PUT refused" "$(grep '^put:' "$T/out.txt")" "put:1"
check "dcurl PATCH refused" "$(grep '^patch:' "$T/out.txt")" "patch:1"
check "dcurl DELETE refused" "$(grep '^delete:' "$T/out.txt")" "delete:1"
check "dcurl body without -X refused" "$(grep '^body-only:' "$T/out.txt")" "body-only:1"
check "dcurl GET still reads" "$(grep '^get:' "$T/out.txt")" "get:0:[]"
check "dcurl -X GET is a read (#282: hive-discord.sh api GET)" "$(grep '^xget:' "$T/out.txt")" "xget:0:[]"
check "attached and long forms are writes too (-XPOST, --request, -d{}, -Fk=v, --json)" "$(grep -c '^alt:1' "$T/out.txt")" 6
check "only the two GETs reached curl" "$(wc -l < "$T/curl.log" | tr -d ' ')" 2
( HIVE_STATE=$T/state; . "$SRC/hive-discord-env.sh"; HIVE_DISCORD_TOKEN=tok; HIVE_DISCORD_ALLOW_POST=1
  dcurl "/channels/1/messages" -X POST -d '{}' >/dev/null 2>&1; echo $? ) > "$T/out2.txt"
check "explicit HIVE_DISCORD_ALLOW_POST=1 opens the gate (tests only)" "$(cat "$T/out2.txt")" 0

# ---- 3 entry points -----------------------------------------------------------------------------------------------------------
hive_fixture "$T" || exit 1
export HIVE_STATE_DIR=$T/state HIVE_ACCOUNT=alice
printf 'HIVE_DISCORD_TOKEN=tok\nHIVE_DISCORD_ID_bob=222\n' > "$T/state/discord.conf"
writes() { grep -cE -- '-X (POST|PUT|PATCH|DELETE)|(^| )-d ' "$T/curl.log"; }
: > "$T/curl.log"
bash "$AG/hive-discord.sh" post 3000000000000000002 "hello" >/dev/null 2>&1; check "hive-discord.sh post refused" $? 1
bash "$AG/hive-discord.sh" create text newchan >/dev/null 2>&1; check "hive-discord.sh create refused" $? 1
bash "$AG/hive-discord.sh" api POST /channels/1/messages '{"content":"x"}' >/dev/null 2>&1; check "hive-discord.sh api POST refused" $? 1
bash "$AG/hive-discord-bugs.sh" reply 4000000000000009900 "thanks" >/dev/null 2>&1; check "hive-discord-bugs.sh reply exits 0 (marks handled, posts nothing)" $? 0
check "reply is marked handled" "$(grep -c 4000000000000009900 "$T/state/.discord-bugs-handled")" 1
bash "$AG/hive-discord-bugs.sh" ack 4000000000000009901 "chat" >/dev/null 2>&1
bash "$AG/hive-discord-bugs.sh" --dev reply 4000000000000009902 "status" >/dev/null 2>&1
bash "$AG/hive-dev-idle-alert.sh" bob 130 "#1, PR #2" --post >/dev/null 2>&1; check "dev idle alert --post refuses (exit 2, throttle kept)" $? 2
bash "$AG/hive-failover.sh" takeover 4000000000000009903 >/dev/null 2>&1; check "failover takeover refuses (exit 2)" $? 2
check "no write reached curl from any entry point" "$(writes)" 0
# succession: a notice goes to the outbox, never to Discord
check "hive-succession.sh posts through the guard only" "$(grep -c 'hive_discord_post_ok &&' "$AG/hive-succession.sh")" 1

# ---- 4 the AT session prompt --------------------------------------------------------------------------------------------------
prompt=$(bash "$AG/hive-keepalive.sh" --print-prompt 2>/dev/null)
check "prompt never tells the session to post to Discord" "$(printf '%s' "$prompt" | grep -ciE 'also post(ed)? (it )?to #|hive-discord\.sh post|posted to #')" 0
check "prompt says Discord is off limits for hive messages" "$(printf '%s' "$prompt" | grep -c 'never to Discord')" 2

# ---- 5 digest dedupe ----------------------------------------------------------------------------------------------------------
ob=$T/state/outbox.log; rm -f "$ob"
bash "$AG/hive-notify.sh" DIGEST "1 open decision on #1: #154" ; bash "$AG/hive-notify.sh" DIGEST "1 open decision on #1: #154"
check "a duplicate DIGEST is written once" "$(grep -c '^\[DIGEST\]' "$ob")" 1
bash "$AG/hive-notify.sh" DIGEST "a different digest"; check "a different DIGEST is written" "$(grep -c '^\[DIGEST\]' "$ob")" 2
bash "$AG/hive-notify.sh" DONE "#1 x (PR #2)"; bash "$AG/hive-notify.sh" DONE "#1 x (PR #2)"
check "other tags are not deduped" "$(grep -c '^\[DONE\]' "$ob")" 2

# ---- 6 dev-channel failover retired with posting (#283) --------------------------------------------------------------------------
: > "$T/curl.log"
out=$(bash "$AG/hive-failover.sh" check 2>/dev/null); rc=$?
check "failover check is silent while posting is off (#283)" "$rc:$out" "1:"
check "  and reads nothing from Discord" "$(wc -l < "$T/curl.log" | tr -d ' ')" 0
check "the watcher's failover call needs HIVE_DISCORD_ALLOW_POST=1" "$(grep -c 'HIVE_DISCORD_ALLOW_POST:-0}" = 1 \] && ! hive_is_triagemaster' "$AG/hive-triage-watch.sh")" 1

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
