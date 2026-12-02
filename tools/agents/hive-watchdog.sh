#!/bin/bash
# Usage: hive-watchdog.sh [--once]
# The per-machine watchdog (claude-hive #121), zero tokens: every minute it reads the studio's project stack (hive-stack.sh
# list: STUDIO_REPO's hive/projects.conf, cached, plus this install's own REPO) and starts, in detached screens, whatever
# daemon is missing. A repo added to the stack gets its daemons on the next tick; nothing is hand-edited. Nothing here calls
# claude except by starting the headless session (hive-at-headless.sh), which is the one always-on session of this machine.
#   always-on session   hive-at-<repo>-<account>  one headless AT/TM pass loop (hive-at-headless.sh), unless a keepalive
#                       session (hive-<repo>-<account>) already runs. One session covers the whole studio, not one per game.
#   beacon              hive-beacon-<repo>-<account>  hive-supervise.sh beacon: the USAGE beacon and the TM tick (hive-tm-tick.sh) every
#                       5 min. Without it only an interactive status line sends them, so a headless-only machine never ticks and can
#                       never hold the triagemaster lease (2026-12-01: tommykneeland and agage-JG held no lease while online).
#   msg, voice          hive-msg-/hive-voice-<repo>-<account>  hive-supervise.sh msg|voice of this install (they exit on their own
#                       where there is no channel or hub, so a restart attempt each minute is harmless)
#   automerger          hive-automerge-<repo>-<account>  one per stacked repo, only while this account holds the triagemaster
#                       role (hive.md rule 7): started when it takes the role, stopped within a minute when the role moves.
#                       A repo with a hive install of its own checked out beside this one (hive.conf, tools/agents and this
#                       account's conf) runs that hive's hive-automerge.sh; any other stacked repo (the hive's own, the
#                       studio's) runs hive-automerge-stack.sh, the same gate with gh alone.
#   hive channel        a stacked repo with no hive install of its own (claude-hive itself, the studio repo) still has a channel its
#                       hub tab relays ASKs into. While this account holds the role, the watchdog runs hive-supervise.sh msg (the
#                       listener, no heartbeat) on that repo's state dir ~/.claude/hive/<owner>__<repo>/<account>/ (screen
#                       hive-chan-<repo>-<account>), once its msg.conf has a topic. Its wake lines go to this install's
#                       msg-wake.txt (HIVE_MSG_WAKE), so the studio TM session wakes. The topic is created by hand (hive-msg.sh init
#                       there), shared out of band, and sent to the hub by hive-voice.mjs; the watchdog never creates one.
#   legacy              the hand-written stopgap screen hive-automerge-extra-<account> is quit on sight (its job is now the above);
#                       also remove ~/.claude/hive/hive-automerge-extra.sh. Windows: windows/hive-watchdog.ps1, same rules.
#   caffeinate (macOS)  hive-caffeinate-<account>  keeps the machine awake while the hive runs (the display may sleep)
# --once: one tick, then exit (tests; also a manual "start whatever is missing"). Log: ~/.claude/hive/watchdog.log
# Generated wrapper: install.sh runs hive-install-watchdog.sh, which writes ~/.claude/hive/hive-watchdog-<repo>-<account>.sh
# and a login starter for this machine; this file is vendored and refreshed by install.sh like every other script.
export PATH="$PATH:$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
. "$(dirname "$0")/hive-env.sh" || exit 1
WLOG=${HIVE_WATCHDOG_LOG:-$HOME/.claude/hive/watchdog.log}; mkdir -p "${WLOG%/*}"
NAME=${HIVE_SLUG#*__}
log() { echo "$(date '+%m-%d %I:%M %p') $*" >> "$WLOG"; }
lc() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
up() { screen -ls 2>/dev/null | grep -Eq "[0-9]\.($1)[[:space:]]"; }
start() {  # start <screen name> <why> <command...>
  local n=$1 w=$2; shift 2
  screen -dmS "$n" "$@" && log "started $w ($n)"
}
# hive_screen_stop, not a bare `screen -X quit`: on macOS that leaves the window's command running (see hive-env.sh)
stop() { hive_screen_stop "$1" && log "stopped $2 ($1)"; }
# a hive install of its own, checked out beside this one, that this account can run
own_hive() {  # <owner/repo> -> prints its checkout dir
  local d
  if [ "$(lc "$1")" = "$(lc "${REPO:-}")" ]; then d=$ROOT; else d=$HIVE_CHECKOUT_DIR/${1#*/}; fi
  [ -f "$d/hive.conf" ] && [ -f "$d/tools/agents/windows/hive-supervise.sh" ] && { [ -f "$d/tools/agents/accounts/$HIVE_ACCOUNT.conf" ] || { [ -n "$STUDIO_REPO" ] && [ -s "$HIVE_STUDIO_CACHE/accounts/$HIVE_ACCOUNT.conf" ]; }; } || return 1
  echo "$d"
}

tick() {
  local tm=0 repo d n c
  hive_is_triagemaster && tm=1
  # leftovers outside their screen (hive_orphans_stop) first: they hold the locks the daemons started below need
  local o; while read -r o; do [ -n "$o" ] && log "stopped a leftover hive process outside its screen: $o"; done <<EOF
$(hive_orphans_stop)
EOF
  # the hand-written stopgap merger of claude-hive #121 (hive-automerge-extra.sh): replaced by the per-repo ones below
  up "hive-automerge-extra-$HIVE_ACCOUNT" && stop "hive-automerge-extra-$HIVE_ACCOUNT" "the legacy stopgap automerger"
  local stacked=" " recorded=$HIVE_STATE/watchdog-automergers chans=$HIVE_STATE/watchdog-channels chan_slug chan_dir
  if [ "$HIVE_OS" = Darwin ] && command -v caffeinate >/dev/null 2>&1; then
    up "hive-caffeinate-$HIVE_ACCOUNT" || start "hive-caffeinate-$HIVE_ACCOUNT" caffeinate caffeinate -is
  fi
  up "hive-at-$NAME-$HIVE_ACCOUNT|hive-at-$HIVE_ACCOUNT|hive-$NAME-$HIVE_ACCOUNT" \
    || start "hive-at-$NAME-$HIVE_ACCOUNT" "always-on session" bash "$HIVE_DIR/hive-at-headless.sh"
  for n in beacon msg voice; do
    up "$(hive_screen $n)" || start "$(hive_screen $n)" "$n supervisor" bash -c "cd $(printf %q "$ROOT") && exec bash tools/agents/windows/hive-supervise.sh $n"
  done
  while read -r repo; do
    [ -n "$repo" ] || continue
    stacked+="${repo#*/} "
    n=$(hive_automerger_screen "$repo")
    # every other stacked repo's channel: a listener while this account holds the role, else stopped. One watchdog runs per machine
    # and account (from the studio checkout, #290), so no other checkout's watchdog listens for a repo with a hive install of its own.
    if [ "$(lc "$repo")" != "$(lc "${REPO:-}")" ]; then
      chan_slug=${repo//\//__}; chan_dir=$HOME/.claude/hive/$chan_slug/$HIVE_ACCOUNT; c=hive-chan-${repo#*/}-$HIVE_ACCOUNT
      if [ $tm = 1 ] && grep -qs '^HIVE_MSG_TOPIC=.' "$chan_dir/msg.conf"; then
        up "$c" || {
          grep -qxF "${repo#*/}" "$chans" 2>/dev/null || echo "${repo#*/}" >> "$chans"
          start "$c" "channel listener of $repo" env HIVE_STATE_DIR="$chan_dir" HIVE_MSG_LISTEN_ONLY=1 HIVE_MSG_WAKE="$HIVE_STATE/msg-wake.txt" \
            bash -c "cd $(printf %q "$ROOT") && exec bash tools/agents/windows/hive-supervise.sh msg"; }
      else up "$c" && stop "$c" "channel listener of $repo (not the triagemaster)"; fi
    fi
    if [ $tm = 0 ]; then up "$n" && stop "$n" "automerger of $repo (not the triagemaster)"; continue; fi
    up "$n" && continue
    grep -qxF "${repo#*/}" "$recorded" 2>/dev/null || echo "${repo#*/}" >> "$recorded"
    if d=$(own_hive "$repo"); then
      start "$n" "automerger of $repo" bash -c "cd $(printf %q "$d") && exec bash tools/agents/windows/hive-supervise.sh automerge"
    else
      start "$n" "gh-only automerger of $repo" bash "$HIVE_DIR/hive-automerge-stack.sh" "$repo"
    fi
  done < <(bash "$HIVE_DIR/hive-stack.sh" list 2>/dev/null)
  # a repo that left the stack: stop the automerger this watchdog started for it (only when the stack was read at all)
  if [ "$stacked" != " " ] && [ -f "$recorded" ]; then
    local keep=""
    while read -r n; do
      [ -n "$n" ] || continue
      case "$stacked" in *" $n "*) keep+="$n"$'\n'; continue;; esac
      stop "hive-automerge-$n-$HIVE_ACCOUNT" "automerger of $n (no longer in the stack)"
    done < "$recorded"
    printf '%s' "$keep" > "$recorded"
  fi
  if [ "$stacked" != " " ] && [ -f "$chans" ]; then
    local keepc=""
    while read -r n; do
      [ -n "$n" ] || continue
      case "$stacked" in *" $n "*) keepc+="$n"$'\n'; continue;; esac
      stop "hive-chan-$n-$HIVE_ACCOUNT" "channel listener of $n (no longer in the stack)"
    done < "$chans"
    printf '%s' "$keepc" > "$chans"
  fi
}

# Self-update (2026-12-01: a machine ran 12-day-old hive code and nothing noticed). Every WATCHDOG_PULL_SECS (default 300) the checkout
# is pulled, fast-forward only and only while it is idle (on MAIN_BRANCH, no tracked edits: hive_checkout_idle), bounded to 60 s. When
# the hive version in tools/agents/MANIFEST changes, the daemons this watchdog runs (beacon, msg, voice, automergers, channel listeners)
# are quit so the next tick starts them on the new code, and the watchdog re-execs itself. The headless session restarts itself
# (hive-at-headless.sh). A checkout that is not idle is never touched: its beacon says hive=<sha>-modified and the hub shows it red.
WATCHDOG_PULL_SECS=${WATCHDOG_PULL_SECS:-300}
# the hive code this watchdog (and the daemons it started) runs: compared with the checkout after every pull, so a pull made by
# someone else (the headless session pulls every minute) still counts as new code
WD_V0=${HIVE_WATCHDOG_V0-$(hive_manifest_version)}
self_update() {
  local after s n
  if hive_checkout_idle "$ROOT"; then
    if command -v timeout >/dev/null 2>&1; then timeout 60 git -C "$ROOT" pull -q --ff-only >/dev/null 2>&1
    else git -C "$ROOT" pull -q --ff-only >/dev/null 2>&1; fi
  fi
  after=$(hive_manifest_version)
  [ -n "$after" ] && [ "$after" != "$WD_V0" ] || return 1
  log "hive code ${WD_V0:-none} -> $after: restarting this account's daemons on it"
  # exact names (a handle may be another's hyphen suffix): this install's beacon/msg/voice, and the automergers and channel
  # listeners this watchdog recorded starting
  for s in $(hive_screen beacon) $(hive_screen msg) $(hive_screen voice); do up "$s" && stop "$s" "for the new hive code"; done
  for n in $(cat "$HIVE_STATE/watchdog-automergers" 2>/dev/null); do up "hive-automerge-$n-$HIVE_ACCOUNT" && stop "hive-automerge-$n-$HIVE_ACCOUNT" "for the new hive code"; done
  for n in $(cat "$HIVE_STATE/watchdog-channels" 2>/dev/null); do up "hive-chan-$n-$HIVE_ACCOUNT" && stop "hive-chan-$n-$HIVE_ACCOUNT" "for the new hive code"; done
  WD_V0=$after
  return 0
}

# Studio home (#290): a watchdog running from a game checkout hands this machine's hive over to the studio checkout. It starts
# hive-home-studio.sh in its own detached screen (that script stops this watchdog's screen, so it must not run in this tree), at
# most every HOME_STUDIO_SECS (default 1800) while it has not happened: until the studio has a hive install it exits 3 and this
# watchdog keeps running everything as before. HIVE_HOME_GAME=1 keeps a machine on its game checkout.
HOME_STUDIO_SECS=${HOME_STUDIO_SECS:-1800}
home_studio() {
  [ -n "${STUDIO_REPO:-}" ] && [ "$(lc "${REPO:-}")" != "$(lc "$STUDIO_REPO")" ] && [ "${HIVE_HOME_GAME:-0}" != 1 ] || return 0
  [ -f "$HIVE_DIR/hive-home-studio.sh" ] && command -v screen >/dev/null 2>&1 || return 0
  local m=$HIVE_STATE/.home-studio-tried
  [ -f "$m" ] && [ "$(hive_file_age "$m")" -lt "$HOME_STUDIO_SECS" ] && return 0
  up "hive-home-$HIVE_ACCOUNT" && return 0
  touch "$m"
  start "hive-home-$HIVE_ACCOUNT" "the move to the studio checkout" bash "$HIVE_DIR/hive-home-studio.sh" "$HIVE_ACCOUNT"
}

[ "${1:-}" = --once ] && { tick; exit 0; }
[ "${1:-}" = --update-once ] && { self_update; exit $?; }
last_pull=0
while true; do
  tick
  home_studio
  if [ $(( $(date +%s) - last_pull )) -ge "$WATCHDOG_PULL_SECS" ]; then
    last_pull=$(date +%s)
    self_update && exec bash "$HIVE_DIR/hive-watchdog.sh"
  fi
  sleep 60
done
