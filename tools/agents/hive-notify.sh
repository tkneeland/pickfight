#!/bin/bash
# Usage: hive-notify.sh <FIRE|DIGEST|DONE|FILED> "<one line>"
# Appends a tagged line to the outbox the main terminal watches (hive-outbox-wait.sh). Zero tokens.
. "$(dirname "$0")/hive-env.sh" || exit 1
[ $# -ge 2 ] || { sed -n '2,3p' "$0"; exit 2; }
tag=$1; shift
line="[$tag] $*"
# issue #273: a DIGEST identical to the outbox's last line, written under an hour ago, is dropped (2026-12-01 9:00 wrote it
# twice); FIRE/DONE/FILED repeat on purpose, and the same digest the next day still goes out
if [ "$tag" = DIGEST ] && [ -f "$HIVE_OUTBOX" ] && [ "$(tail -n 1 "$HIVE_OUTBOX" | tr -d '\r')" = "$line" ] \
   && [ -n "$(find "$HIVE_OUTBOX" -mmin -60 2>/dev/null)" ]; then exit 0; fi
hive_outbox "$tag" "$*"
