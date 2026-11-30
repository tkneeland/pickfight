#!/bin/bash
# Usage: hive-automerge-stack.sh <owner/repo>
# Zero-token merger for a stacked repo with no hive install of its own (the hive's own repo, the studio's): hive-watchdog.sh
# starts one per such repo on the triagemaster's machine. The gate IS hive-automerge.sh's (hive_pr_gate in hive-env.sh, one
# copy for both): open, non-draft, MERGEABLE, not review-blocked, review-passed and still covering the head, conflict-risk
# (PR, closed issue or ticket) only while this account is the triagemaster, review-pass provenance, no hive-file edit without
# hive-install, every check passed (none = no merge unless REQUIRE_CI=0). Every read fails closed. Merges the head the gate
# judged (--match-head-commit) with this install's MERGE_METHOD and deletes the branch. Loops every 2 min; HIVE_AUTOMERGE_ONCE=1: one pass.
repo=${1:-}; case $repo in */*) ;; *) echo "usage: hive-automerge-stack.sh <owner/repo>" >&2; exit 2;; esac
export PATH="$PATH:$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin"
. "$(dirname "$0")/hive-env.sh" || exit 1
L=${HIVE_AUTOMERGE_LOG:-$HIVE_STATE/automerge-stack.log}
while true; do
  nums=$(gh pr list -R "$repo" -s open --json number,isDraft -q '.[] | select(.isDraft | not) | .number' 2>/dev/null </dev/null) || nums=
  for n in $nums; do
    if hive_pr_gate "$repo" "$n" </dev/null; then
      hive_merge_pr "$repo" "$n" </dev/null && echo "$(date '+%F %T') MERGED $repo#$n" >> "$L"
    elif [ "$HIVE_GATE_KIND" = held ]; then
      [ -e "$HIVE_STATE/held/${repo//\//__}-$n" ] || { mkdir -p "$HIVE_STATE/held"; : > "$HIVE_STATE/held/${repo//\//__}-$n"; echo "$(date '+%F %T') HELD $repo#$n $HIVE_GATE_WHY" >> "$L"; }
    fi
  done
  [ "${HIVE_AUTOMERGE_ONCE:-}" = 1 ] && exit 0
  sleep 120
done
