#!/bin/bash
# Runs every offline test in this folder (no network). Exit 0 only when all pass.   bash tools/agents/tests/all.sh
# Leak check (issue #243): every test runs with TMPDIR set to a per-run dir (hive-allrun.XXXXXX), so every fixture a test makes,
# whatever its name, lives under it. After each test, any process whose command line names THIS run's dir fails the test and is
# killed. Processes of other runs (another worktree's all.sh, a test run by hand) are never touched: their dirs are not ours.
d=$(cd "$(dirname "$0")" && pwd); bad=""
. "$d/lib.sh"
RUN=$(mktemp -d "${TMPDIR:-/tmp}/hive-allrun.XXXXXX") || exit 1
RUN_NAME=${RUN##*/}
trap 'hive_sweep "$RUN_NAME" >/dev/null; rm -rf "$RUN"' EXIT
export TMPDIR=$RUN
for t in "$d"/*.sh; do
  case ${t##*/} in all.sh|lib.sh) continue;; esac
  if out=$(bash "$t" 2>&1); then ok=1; else ok=0; fi
  leaked=$(hive_pids_grep F "$RUN_NAME" | tr '\n' ' ')
  if [ -n "${leaked// /}" ]; then
    hive_sweep "$RUN_NAME" >/dev/null
    out="$out
FAIL leaked fixture processes (pids $leaked) outlived ${t##*/}"; ok=0
  fi
  if [ "$ok" = 1 ]; then echo "PASS ${t##*/}: $(printf '%s\n' "$out" | tail -n 1)"
  else echo "FAIL ${t##*/}"; printf '%s\n' "$out" | grep -E 'FAIL|failed' | sed 's/^/    /'; bad="$bad ${t##*/}"; fi
done
[ -z "$bad" ] && echo "all tests passed" || { echo "failed:$bad"; exit 1; }
