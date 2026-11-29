#!/bin/bash
# Offline test for hive-priority-migrate.sh (#132): dry run by default (no writes), --apply creates the missing labels and
# maps p1 -> high, p2 -> medium, p3 -> low, a re-run is safe. gh is a stub that records calls; nothing touches GitHub.
#   bash tools/agents/tests/priority-migrate.sh
AGD=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-prio-migrate-test.XXXXXX") && [ -d "$T" ] || { echo "priority-migrate: no scratch dir" >&2; exit 1; }
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
echo "gh $*" >> "$LOG"
case "$1 $2" in
  "label list") printf 'bug\nhigh\np1\np2\np3\n';;
  "issue list") while [ $# -gt 0 ]; do [ "$1" = -l ] && lab=$2; shift; done
    case $lab in p1) echo 11; echo 12;; p2) echo 21;; p3) echo 31;; esac;;
esac
exit 0
STUB
chmod +x "$T/bin/gh"
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
export LOG=$T/log
run() { : > "$LOG"; PATH="$T/bin:$PATH" bash "$AGD/hive-priority-migrate.sh" "$@"; }
out=$(run example/game); rc=$?
check "dry run exit" $rc 0
check "dry run writes nothing" "$(grep -c -e 'label create' -e 'issue edit' "$LOG")" 0
case $out in *"#11: p1 -> high"*"#12: p1 -> high"*"#21: p2 -> medium"*"#31: p3 -> low"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL dry run plan: $out";; esac
case $out in *"dry run only"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL dry run note";; esac
out=$(run --apply example/game); rc=$?
check "apply exit" $rc 0
check "apply creates only the missing labels" "$(grep 'label create' "$LOG" | sed 's/ --color.*//' | tr '\n' ';')" "gh label create critical -R example/game;gh label create medium -R example/game;gh label create low -R example/game;"
check "apply p1 -> high" "$(grep -c 'issue edit 11 -R example/game --add-label high --remove-label p1' "$LOG")" 1
check "apply p2 -> medium" "$(grep -c 'issue edit 21 -R example/game --add-label medium --remove-label p2' "$LOG")" 1
check "apply p3 -> low" "$(grep -c 'issue edit 31 -R example/game --add-label low --remove-label p3' "$LOG")" 1
check "apply searches open and closed" "$(grep -c 'issue list -R example/game -s all' "$LOG")" 3
run >/dev/null; check "default repos: all five" "$(grep -c 'label list' "$LOG")" 5
echo "priority-migrate: $pass passed, $fail failed"; [ $fail -eq 0 ]
