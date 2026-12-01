#!/bin/bash
# Usage: hive-stack.sh list | next | triage | review | claim <owner/repo> <n> | checkout <owner/repo>
# The studio's project priority stack (hive.md rule 28): the studio repo's hive/projects.conf, edited from the hub, top line
# first. Workers take tickets by priority first (critical, high, medium or unlabelled, low), then project rank, then oldest (grill R3 Q3,
# #131): a high anywhere beats a medium in the hive, and among equal priorities a higher-ranked repo comes first.
#   list               the stack, one repo per line (this game's REPO appended when the stack doesn't list it)
#   next               the best ready ticket this account may take in ANOTHER stacked repo: "<repo> <n> <title>", exit 0.
#                      Every repo in the stack is weighed, this game included: best priority wins, then the higher-ranked
#                      repo, then the oldest. Exit 1 when the winner is in this game (take this game's ticket as usual) or
#                      no repo has one. In a hive game (its repo has a hive.conf) only tickets its
#                      triagemaster assigned to this account count (rule 5). In a repo with no hive of its own (the hive's
#                      own repo, claude-hive) any open ready-for-agent ticket counts that nobody is assigned to or claimed
#                      in the last 24h.
#   ready              "<repo> <n>" per stacked repo (this game's too): how many ready tickets this account may take there (the same
#                      test as next); "<repo> ?" when GitHub could not be read. hive-status-refresh.sh caches the total in
#                      $HIVE_STATE/ready-stack.txt for the pace governor's floor of one worker (issue #184); never run per beacon tick.
#   triage             one triagemaster for the whole studio (rule 7): on its machine, "<repo> <n> <title>" for each open
#                      issue in EVERY repo in the stack (self-serve and hive games alike, this game included) that is not
#                      triaged yet (no ready-for-agent, ready-for-human, needs-info or wontfix label, so needs-triage and
#                      unlabelled ones), exit 0; on any other machine, or with none, exit 1.
#   review             on that same machine: "<repo> <n> <title>" for each open, non-draft PR in every stacked repo that is
#                      not marked review-passed or review-blocked yet, the triagemaster's own included (it reviews and
#                      merges them, rules 12 and 28), exit 0; on any other machine, or with none, exit 1.
#   claim <repo> <n>   take such a self-serve ticket: refuses one already assigned or claimed; assigns this account and
#                      comments "[CLAIM] <account>". Exit 1 when someone else has it.
#   checkout <repo>    (never switches branches: see #175) a clone of the repo for working its tickets, in $HIVE_CHECKOUT_DIR/<repo-name> (default: beside this
#                      game's checkout; never under ~/.claude, where headless sessions cannot edit), fetched
#                      and on its default branch; prints the path. An old clone under ~/.claude/hive/checkouts is moved
#                      when clean, else left alone with a note. Work there in a worktree, never on its default branch.
# Without STUDIO_REPO (or an empty stack) nothing ranks above this game: next exits 1.
. "$(dirname "$0")/hive-env.sh" || exit 2
cmd=${1:-}
stack_file=$HIVE_STUDIO_CACHE/projects.conf
lc() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

stack() {
  local l seen=" "
  if [ -n "$STUDIO_REPO" ] && [ -s "$stack_file" ]; then
    while IFS= read -r l || [ -n "$l" ]; do
      l=${l%%#*}; l=${l//[[:space:]]/}
      case $l in */*) ;; *) continue;; esac
      case "$seen" in *" $(lc "$l") "*) continue;; esac
      seen+="$(lc "$l") "; echo "$l"
    done < "$stack_file"
  fi
  [ -n "${REPO:-}" ] && case "$seen" in *" $(lc "$REPO") "*) ;; *) echo "$REPO";; esac
}

# a repo with its own hive (a hive.conf at its root) has a triagemaster who assigns; cached a day per repo
has_hive() {
  local f="$HIVE_STUDIO_CACHE/.has-hive.$(lc "${1/\//__}")" v m
  m=$(hive_mtime "$f" || echo 0)
  if [ $(( $(date +%s) - ${m:-0} )) -lt 86400 ] && read -r v < "$f" 2>/dev/null; then [ "$v" = 1 ]; return; fi
  if gh api "repos/$1/contents/hive.conf" --silent 2>/dev/null; then v=1
  else case $(gh api "repos/$1/contents/hive.conf" 2>&1) in *"Not Found"*|*404*) v=0;; *) return 0;; esac; fi
  mkdir -p "$HIVE_STUDIO_CACHE" && echo "$v" > "$f"
  [ "$v" = 1 ]
}

# "<p>\t<n>\t<title>" (p: 1-4 for critical, high, medium, low; unlabelled counts as medium; the old p1, p2, p3 map to high, medium, low until #132 retires them) for each ready ticket this account may take in a repo, best first
ready_in() {
  local repo=$1 me; me=$(lc "$HIVE_ACCOUNT")
  local rc=0; hive_can_assign "$repo" "$HIVE_ACCOUNT" || rc=$?; [ $rc = 1 ] && return 0   # no repo access: GitHub would drop the assignee (#225)
  local q='[.[] | {n: .number, t: .title, a: [.assignees[].login | ascii_downcase], p: ([.labels[].name] | if index("critical") then 1 elif (index("high") or index("p1")) then 2 elif (index("low") or index("p3")) and ((index("medium") or index("p2")) | not) then 4 else 3 end)}]'
  local all; all=$(gh issue list -R "$repo" -s open -l ready-for-agent -L 100 --json number,title,assignees,labels -q "$q" 2>/dev/null) || return 1
  if has_hive "$repo"; then
    printf '%s' "$all" | jq -r --arg me "$me" '[.[] | select(.a | index($me))] | sort_by(.p, .n) | .[] | "\(.p)\t\(.n)\t\(.t)"'
  else
    printf '%s' "$all" | jq -r --arg me "$me" '[.[] | select((.a | length) == 0 or (.a | index($me)))] | sort_by(.p, .n) | .[] | "\(.p)\t\(.n)\t\(.t)"' |
      while IFS=$'\t' read -r p n t; do
        claimed_by_other "$repo" "$n" && continue
        printf '%s\t%s\t%s\n' "$p" "$n" "$t"
      done
  fi
}

# true when someone other than this account wrote "[CLAIM]" on the issue in the last 24h
claimed_by_other() {
  local since; since=$(( $(date +%s) - 86400 ))
  gh api "repos/$1/issues/$2/comments?per_page=100" -q ".[] | select(.body | startswith(\"[CLAIM]\")) | \"\(.user.login) \(.created_at)\"" 2>/dev/null |
    while read -r who at; do
      [ "$(lc "$who")" = "$(lc "$HIVE_ACCOUNT")" ] && continue
      t=$(hive_iso2epoch "$at")
      [ "${t:-0}" -ge "$since" ] && { echo x; break; }
    done | grep -q x
}

case $cmd in
  list) hive_studio_sync; stack ;;
  ready)
    hive_studio_sync
    while read -r repo; do
      if out=$(ready_in "$repo" </dev/null); then
        c=0; while IFS= read -r l; do [ -n "$l" ] && c=$((c + 1)); done <<EOT
$out
EOT
        echo "$repo $c"
      else echo "$repo ?"; fi
    done < <(stack) ;;
  triage|review)
    hive_studio_sync
    hive_is_triagemaster || exit 1
    out=""
    while read -r repo; do
      if [ "$cmd" = triage ]; then
        out+=$(gh issue list -R "$repo" -s open -L 100 --json number,title,labels \
          -q '.[] | select([.labels[].name] | any(. == "ready-for-agent" or . == "ready-for-human" or . == "needs-info" or . == "wontfix") | not) | "'"$repo"' \(.number) \(.title)"' 2>/dev/null </dev/null)
      else
        out+=$(gh pr list -R "$repo" -s open -L 100 --json number,title,labels,isDraft \
          -q '.[] | select((.isDraft | not) and ([.labels[].name] | any(. == "review-passed" or . == "review-blocked") | not)) | "'"$repo"' \(.number) \(.title)"' 2>/dev/null </dev/null)
      fi
      out+=$'\n'
    done < <(stack)
    out=$(printf '%s' "$out" | sed '/^$/d')
    [ -n "$out" ] && { echo "$out"; exit 0; }
    exit 1 ;;
  next)
    hive_studio_sync
    # priority first, then stack rank (the walk order), then oldest (ready_in's order): a strictly better priority
    # further down the stack beats the current best; a tie keeps the higher-ranked repo. critical is the best there is.
    best_p=9 best=""
    while read -r repo; do
      first=$(ready_in "$repo" | head -n 1)
      [ -n "$first" ] || continue
      p=${first%%$'\t'*}
      [ "$p" -lt "$best_p" ] || continue
      best_p=$p
      if [ "$(lc "$repo")" = "$(lc "${REPO:-}")" ]; then best=""; else best="$repo ${first#*$'\t'}"; fi
      [ "$p" -le 1 ] && break
    done < <(stack)
    [ -n "$best" ] && { printf '%s\n' "${best/$'\t'/ }"; exit 0; }
    exit 1 ;;
  claim)
    repo=${2:-}; n=${3:-}
    case $repo in */*) ;; *) echo "usage: hive-stack.sh claim <owner/repo> <n>" >&2; exit 2;; esac
    case $n in ''|*[!0-9]*) echo "usage: hive-stack.sh claim <owner/repo> <n>" >&2; exit 2;; esac
    who=$(gh issue view "$n" -R "$repo" --json assignees -q '[.assignees[].login] | join(" ")' 2>/dev/null) || { echo "cannot read $repo#$n" >&2; exit 2; }
    for a in $who; do [ "$(lc "$a")" = "$(lc "$HIVE_ACCOUNT")" ] || { echo "$repo#$n is assigned to $a" >&2; exit 1; }; done
    claimed_by_other "$repo" "$n" && { echo "$repo#$n was claimed by someone else in the last 24h" >&2; exit 1; }
    hive_assign "$repo" "$n" "$HIVE_ACCOUNT" || exit 2
    gh issue comment "$n" -R "$repo" --body "[CLAIM] $HIVE_ACCOUNT (project stack: $repo ranks above ${REPO:-this game})" >/dev/null || exit 2
    echo "claimed $repo#$n" ;;
  checkout)
    repo=${2:-}
    case $repo in */*) ;; *) echo "usage: hive-stack.sh checkout <owner/repo>" >&2; exit 2;; esac
    dir=$HIVE_CHECKOUT_DIR/${repo#*/}
    # migrate a clone from the old home, ~/.claude/hive/checkouts/<owner__repo> (headless sessions cannot edit under ~/.claude)
    old=$HOME/.claude/hive/checkouts/${repo/\//__}
    if [ -d "$old/.git" ] && [ "$old" != "$dir" ]; then
      if [ -e "$dir" ]; then echo "note: old clone $old left in place ($dir exists); remove it by hand once nothing needs it" >&2
      elif [ -n "$(git -C "$old" status --porcelain 2>/dev/null)" ] || [ -n "$(git -C "$old" log --branches --not --remotes -n 1 2>/dev/null)" ] \
        || [ "$(git -C "$old" worktree list 2>/dev/null | wc -l)" -gt 1 ]; then
        echo "note: old clone $old has uncommitted changes, unpushed commits or worktrees; left in place, using a fresh clone at $dir" >&2
      else mkdir -p "$HIVE_CHECKOUT_DIR" && mv "$old" "$dir" && echo "note: moved clone $old -> $dir" >&2; fi
    fi
    if [ -d "$dir/.git" ]; then
      # never switch the branch of a clone someone may be working in (#175): fetch is always safe; fast-forward only a clean clone
      # already on the default branch. Otherwise leave it alone: callers work in a worktree off it, so any state will do.
      git -C "$dir" fetch -q origin || { echo "cannot update $dir" >&2; exit 2; }
      db=$(git -C "$dir" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')
      if [ -n "$db" ] && hive_checkout_idle "$dir" "$db"; then git -C "$dir" merge -q --ff-only "origin/$db" || { echo "cannot update $dir" >&2; exit 2; }
      else echo "note: $dir is dirty or not on ${db:-its default branch}: fetched only, branch untouched" >&2; fi
    else
      mkdir -p "$HIVE_CHECKOUT_DIR" && gh repo clone "$repo" "$dir" -- -q || { echo "cannot clone $repo" >&2; exit 2; }
    fi
    echo "$dir" ;;
  *) sed -n '2,/^[^#]/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2 ;;
esac
