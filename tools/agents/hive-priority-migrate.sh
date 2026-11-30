#!/bin/bash
# Usage: hive-priority-migrate.sh [--apply] [repo...]
# One-time migration of ticket priorities (grill R4, #132): p1 -> high, p2 -> medium, p3 -> low, in every repo.
# Creates the labels critical, high, medium and low when missing, then relabels every issue and PR that carries an old label
# (open AND closed). DRY RUN by default: it only prints what it would do. --apply makes the changes. Re-running is safe: an
# item that already has the new label only loses the old one. The old p1/p2/p3 labels are left in place (rollout step c:
# delete them once every game has the new scripts installed).
# Default repos: tkneeland/claude-hive studio derelict pickfight match3 (all under tkneeland).
# HIVE_PRIORITY_MIGRATE_LIMIT caps the issues fetched per old label (default 1000).
# Bash 3.2 compatible. Needs gh with write access to each repo.
apply=0
if [ "${1:-}" = --apply ]; then apply=1; shift; fi
[ "${1:-}" = --help ] && { sed -n 2,11p "$0"; exit 0; }
repos=("$@")
[ ${#repos[@]} -gt 0 ] || repos=(tkneeland/claude-hive tkneeland/studio tkneeland/derelict tkneeland/pickfight tkneeland/match3)
limit=${HIVE_PRIORITY_MIGRATE_LIMIT:-1000}
mode="DRY RUN"; [ "$apply" = 1 ] && mode=APPLY
new_of() { case $1 in p1) echo high;; p2) echo medium;; p3) echo low;; esac; }
color_of() { case $1 in critical) echo B60205;; high) echo D93F0B;; medium) echo FBCA04;; low) echo 0E8A16;; esac; }
rc=0
for repo in "${repos[@]}"; do
  echo "== $repo ($mode)"
  have=$(gh label list -R "$repo" -L 200 --json name -q '.[].name' 2>/dev/null) || { echo "  cannot read labels of $repo" >&2; rc=1; continue; }
  for l in critical high medium low; do
    printf '%s\n' "$have" | grep -qx "$l" && continue
    echo "  label create $l"
    if [ "$apply" = 1 ]; then gh label create "$l" -R "$repo" --color "$(color_of "$l")" >/dev/null || { echo "  FAILED creating $l" >&2; rc=1; }; fi
  done
  for old in p1 p2 p3; do
    new=$(new_of "$old")
    nums=$(gh issue list -R "$repo" -s all -l "$old" -L "$limit" --json number -q '.[].number' 2>/dev/null) || { echo "  cannot list $old in $repo" >&2; rc=1; continue; }
    for n in $nums; do
      echo "  #$n: $old -> $new"
      if [ "$apply" = 1 ]; then gh issue edit "$n" -R "$repo" --add-label "$new" --remove-label "$old" >/dev/null || { echo "  FAILED #$n" >&2; rc=1; }; fi
    done
  done
done
[ "$apply" = 1 ] || echo "dry run only; re-run with --apply to make these changes"
exit $rc
