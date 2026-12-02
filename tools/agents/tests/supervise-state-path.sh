#!/bin/bash
# Regression test for #289: `hive-supervise.sh state` is what the Windows .ps1 scripts ask for the state folder. Git Bash answers
# /c/Users/x/.claude/hive/... (a different folder to Windows tools, which read it as C:\c\Users\x\...), so it prints `cygpath -m`'s form
# C:/Users/x/... where cygpath exists, and the path as is where it does not (macOS, Linux). Stub cygpath, scratch state.
#   bash tools/agents/tests/supervise-state-path.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-supstate-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
mkdir -p "$T/bin" "$T/state"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
trap 'hive_test_cleanup' EXIT
export HIVE_STATE_DIR=$T/state HIVE_ACCOUNT=alice
# no cygpath on PATH can't be forced where a real one exists, so a failing stub stands for "absent"
printf '#!/bin/bash\nexit 1\n' > "$T/bin/cygpath"; chmod +x "$T/bin/cygpath"
check "no usable cygpath: the path as is" "$(PATH="$T/bin:$PATH" bash "$AG/windows/hive-supervise.sh" state 2>/dev/null | tail -n 1)" "$T/state"
printf '#!/bin/bash\n[ "$1" = -m ] && { echo "C:/converted/state"; exit 0; }\nexit 1\n' > "$T/bin/cygpath"
check "cygpath -m: its form is printed" "$(PATH="$T/bin:$PATH" bash "$AG/windows/hive-supervise.sh" state 2>/dev/null | tail -n 1)" "C:/converted/state"
echo "supervise-state-path: $pass passed, $fail failed"
[ "$fail" = 0 ]
