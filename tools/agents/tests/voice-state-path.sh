#!/bin/bash
# Regression test for #289 (Windows): when HIVE_STATE is not in hive-voice.mjs's environment it asks bash for it, and Git Bash answers
# /c/Users/x/.claude/hive/... Node on Windows reads that as the folder C:\c\Users\x\... and creates it, so the runner's voice.log,
# hub-link and peer-ticks.txt landed in a dead folder. The runner now asks `cygpath -m` first. Offline: a stub hive-env.sh and a
# stub cygpath; the runner is pointed at a closed port and killed once its voice.log exists.   bash tools/agents/tests/voice-state-path.sh
AG=$(cd "$(dirname "$0")/.." && pwd)
command -v node >/dev/null 2>&1 || { echo "voice-state-path: SKIP, no node on PATH"; exit 0; }
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-voicepath-test.XXXXXX") && [ -d "$T" ] || { echo "voice-state-path: cannot make a scratch dir" >&2; exit 1; }
RP=""; trap '[ -n "$RP" ] && kill -9 $RP 2>/dev/null; sleep 0.3; rm -rf "$T" 2>/dev/null; true' EXIT
NODE=(node)
node -e 'process.exit(typeof WebSocket === "undefined" ? 1 : 0)' 2>/dev/null || NODE=(node --experimental-websocket)
"${NODE[@]}" -e 'process.exit(typeof WebSocket === "undefined" ? 1 : 0)' 2>/dev/null || { echo "voice-state-path: SKIP, node has no WebSocket"; exit 0; }
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
wait_for_file() { for _ in $(seq 1 60); do [ -f "$1" ] && return 0; sleep 0.1; done; return 1; }
mkdir -p "$T/bin" "$T/ag"
cp "$AG/hive-voice.mjs" "$AG/hive-voice-gh.sh" "$T/ag/"
# the bash form of the state dir (what hive-env.sh prints) and the native form node can open
POSIX=$T/posix; NATIVE=$T/native
mkdir -p "$POSIX" "$NATIVE"
NATIVE_FOR_NODE=$NATIVE; command -v cygpath >/dev/null 2>&1 && NATIVE_FOR_NODE=$(cygpath -m "$NATIVE")
printf 'HIVE_STATE=%s\nexport HIVE_STATE\n' "$POSIX" > "$T/ag/hive-env.sh"
run_runner() { # run_runner <state dir to watch>: start the runner without HIVE_STATE, wait for its voice.log there, stop it
  ( cd "$T" && exec env -u HIVE_STATE -u HIVE_STATE_DIR PATH="$T/bin:$PATH" HIVE_ACCOUNT=alice HUB_URL=http://127.0.0.1:9 HUB_VOICE_TOKEN=x \
      "${NODE[@]}" "$T/ag/hive-voice.mjs" >/dev/null 2>&1 ) & RP=$!
  wait_for_file "$1/voice.log"; local rc=$?
  kill -9 $RP 2>/dev/null; wait $RP 2>/dev/null; RP=""
  return $rc
}

# 1. cygpath present: the converted folder gets the log, the bash-form folder stays empty
printf '#!/bin/bash\n[ "$1" = -m ] && [ "$2" = "%s" ] && { echo "%s"; exit 0; }\nexit 1\n' "$POSIX" "$NATIVE_FOR_NODE" > "$T/bin/cygpath"; chmod +x "$T/bin/cygpath"
run_runner "$NATIVE"; check "cygpath -m: state is the converted folder" "$([ -f "$NATIVE/voice.log" ] && echo yes || echo no)" "yes"
check "cygpath -m: the bash-form folder is not used" "$([ -f "$POSIX/voice.log" ] && echo yes || echo no)" "no"

# 2. cygpath missing or failing (macOS, Linux): the path from hive-env.sh is used as is. Not run on Windows, where that form is the bug.
case $(uname -s) in
  MINGW*|MSYS*|CYGWIN*) echo "SKIP bash-form fallback: Windows" ;;
  *) rm -f "$NATIVE/voice.log"; printf '#!/bin/bash\nexit 1\n' > "$T/bin/cygpath"
     run_runner "$POSIX"; check "no cygpath: state is the path hive-env.sh gave" "$([ -f "$POSIX/voice.log" ] && echo yes || echo no)" "yes";;
esac
echo "voice-state-path: $pass passed, $fail failed"
[ "$fail" = 0 ]
