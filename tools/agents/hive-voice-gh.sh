#!/usr/bin/env bash
# hive-voice-gh.sh: the only way the voice runner (hive-voice.mjs) may write to GitHub (issue #256).
#   hive-voice-gh.sh create  --repo <owner/name> --title <text> --body <text> [--label <name>]...
#   hive-voice-gh.sh comment --repo <owner/name> <number> --body <text>
# `gh issue create/comment` read a local file or stdin through --body-file / -F / --template / `-`, and a prompt injection in
# the chat context could publish a secret that way (`--body-file ~/.config/gh/hosts.yml`). So this wrapper is a whitelist,
# not a blacklist: it accepts ONLY the exact flags above, each followed by its value as a separate argument, and refuses
# everything else (any `--flag=value` spelling, `-Fx`, `-F x`, `--body-file`, `--template`, `-` ...) before gh is run.
# gh is then built from scratch from the validated values with stdin closed, so no spelling variant can reach it.
set -u
die() { echo "hive-voice-gh: $*" >&2; exit 2; }
[ $# -ge 1 ] || die "usage: create|comment --repo <owner/name> [<number>] [--title T] --body B [--label L]..."
mode=$1; shift
case $mode in create|comment) ;; *) die "unknown command '$mode' (only create and comment)";; esac
repo= ; num= ; title= ; body= ; have_body=0 ; labels=()
while [ $# -gt 0 ]; do
  case $1 in
    --repo|-R) [ $# -ge 2 ] || die "$1 needs a value"; [ -z "$repo" ] || die "--repo given twice"; repo=$2; shift 2;;
    --title)   [ $# -ge 2 ] || die "--title needs a value"; [ "$mode" = create ] || die "--title is only for create"; [ -z "$title" ] || die "--title given twice"; title=$2; shift 2;;
    --body)    [ $# -ge 2 ] || die "--body needs a value"; [ "$have_body" = 0 ] || die "--body given twice"; body=$2; have_body=1; shift 2;;
    --label)   [ $# -ge 2 ] || die "--label needs a value"; [ "$mode" = create ] || die "--label is only for create"; labels+=("$2"); shift 2;;
    -*) die "refused flag '$1': only --repo, --title, --body and --label are accepted, each with a separate value (no file or stdin input)";;
    *) [ "$mode" = comment ] && [ -z "$num" ] || die "unexpected argument '$1'"; num=$1; shift;;
  esac
done
[[ $repo =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || die "--repo <owner/name> is required"
[ "$have_body" = 1 ] && [ -n "$body" ] || die "--body <text> is required"
if [ "$mode" = create ]; then
  [ -n "$title" ] || die "--title <text> is required"
  for l in "${labels[@]+"${labels[@]}"}"; do [[ $l =~ ^[A-Za-z0-9._:\ -]+$ ]] || die "bad label '$l'"; done
  args=(issue create -R "$repo" --title "$title" --body "$body")
  for l in "${labels[@]+"${labels[@]}"}"; do args+=(--label "$l"); done
else
  [[ $num =~ ^[0-9]+$ ]] || die "an issue number is required"
  args=(issue comment "$num" -R "$repo" --body "$body")
fi
exec gh "${args[@]}" </dev/null
