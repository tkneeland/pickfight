#!/bin/bash
# The studio roster migration (epic #44): account confs live in the studio repo (accounts/<handle>.conf), and a game repo's
# tools/agents/accounts/<handle>.conf is only the fallback while a machine has no cached studio copy.
#   hive-roster.sh status   per handle: where this machine reads its conf (studio|repo|none), and which keys differ between the
#                           repo conf and the studio conf (REPO_PATH and INSTALL_CMD are per project and never compared)
#   hive-roster.sh retire   delete this repo's account confs that the studio roster covers (the TM commits the deletion as a PR).
#                           Refuses unless STUDIO_REPO is set and every local handle has a non-empty cached studio conf; a conf
#                           that differs from the studio's is kept unless --force. _shared.conf and example-*.conf stay.
# Nothing here touches claims or state: claims are GitHub assignees (by handle), state is $HIVE_STATE.
# Runs on bash 3.2 and Git Bash.
. "$(dirname "$0")/hive-env.sh" || exit 1
A=$HIVE_DIR/accounts; C=$HIVE_STUDIO_CACHE/accounts
norm() { sed 's/[[:space:]]*#.*//; /^[[:space:]]*$/d; /^REPO_PATH=/d; /^INSTALL_CMD=/d' "$1" | sort; }
local_handles() { for f in "$A"/*.conf; do [ -e "$f" ] || continue; b=${f##*/}; b=${b%.conf}; case $b in _*|example-*) ;; *) echo "$b";; esac; done; }
case ${1:-status} in
  status)
    [ -n "$STUDIO_REPO" ] || echo "STUDIO_REPO is not set in hive.conf: every conf is read from this repo"
    for h in $(hive_handles); do
      hive_acct_path "$h"; l=$A/$h.conf; s=$C/$h.conf; note=""
      if [ -s "$s" ] && [ -f "$l" ]; then
        if [ "$(norm "$s")" = "$(norm "$l")" ]; then note="identical"; else note="differs: $(diff <(norm "$l") <(norm "$s") | sed -n 's/^[<>] \([A-Z_0-9]*\)=.*/\1/p' | sort -u | tr '\n' ' ')"; fi
      elif [ -s "$s" ]; then note="studio only"; else note="repo only (not in the studio cache yet)"; fi
      echo "$h  reads=$acct_src  $note"
    done;;
  retire)
    force=0; [ "${2:-}" = --force ] && force=1
    [ -n "$STUDIO_REPO" ] || { echo "hive-roster: STUDIO_REPO is not set; nothing to retire" >&2; exit 1; }
    for h in $(local_handles); do
      [ -s "$C/$h.conf" ] || { echo "hive-roster: $h has no cached studio conf (run: bash $HIVE_DIR/hive-beacon.sh, or wait 5 min); nothing deleted" >&2; exit 1; }
    done
    n=0
    for h in $(local_handles); do
      if [ "$force" != 1 ] && [ "$(norm "$C/$h.conf")" != "$(norm "$A/$h.conf")" ]; then echo "kept $h: differs from the studio conf (hive-roster.sh status; --force to delete anyway)"; continue; fi
      rm -f "$A/$h.conf"; echo "removed tools/agents/accounts/$h.conf"; n=$((n+1))
    done
    echo "$n removed. Commit the deletion; hive-drift ignores accounts/."
    ;;
  *) echo "usage: hive-roster.sh status|retire [--force]" >&2; exit 2;;
esac
