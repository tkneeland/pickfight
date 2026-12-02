#!/bin/bash
# Usage: hive-home-studio.sh [account]          (safe to re-run; zero tokens)
# Moves this machine's hive for one account from a game checkout to the studio checkout (claude-hive #290, owner 2026-12-01).
# The machine-wide daemons (watchdog, beacon and TM tick, msg, voice/hub runner, automergers, channel listeners) and the always-on
# session run from the studio checkout, which already holds the hive's settings (epic #44): no game checkout runs them, and none
# can block their updates (a game with local edits stopped its machine's self-update). Games keep the hive files their own
# sessions and workers use.
# Run from a game's install (REPO is not STUDIO_REPO). Runs itself: a game-based watchdog starts it in the detached screen
# hive-home-<account> (never inside its own tree, which this stops), and hive-install-watchdog.sh / hive-install-macos.sh run in
# a game hand over to it. Steps:
#   1 the studio checkout: $HIVE_CHECKOUT_DIR/<studio name> (beside the games), cloned when missing, pulled when idle. It must
#     have a hive install (tools/agents, hive.conf naming STUDIO_REPO); without one: exit 3 and nothing changes.
#   2 carries this account's machine config into the studio state dir, never overwriting: msg.conf (the studio-wide channel
#     topic), discord.conf and discord-bot-id (the bot), topic-key, hub-link, triagemaster, keepalive-args.txt (the unattended session's allowlist).
#   3 generates the studio launchers (hive-install-watchdog.sh; macOS: hive-install-macos.sh, the boot LaunchAgent) and starts
#     the studio watchdog.
#   4 retires this game's: its boot LaunchAgent (macOS), launchers, and screens (watchdog, boot, always-on session, beacon, msg,
#     voice), plus this account's automergers and channel listeners, which the studio watchdog restarts within a minute.
#     Windows: the studio's scheduled tasks replace this game's (windows/hive-install-task.ps1).
# Exit 0 moved (or already moved), 3 studio not ready, 1 error. Log: ~/.claude/hive/watchdog.log.
# HIVE_HOME_GAME=1 keeps a machine on its game checkout (no move). Test hooks: HIVE_WATCHDOG_DIR, HIVE_INSTALL_OS.
HIVE_DIR=$(cd "$(dirname "$0")" && pwd)
[ -n "${1:-}" ] && export HIVE_ACCOUNT=$1
. "$HIVE_DIR/hive-env.sh" >/dev/null || exit 1
WLOG=${HIVE_WATCHDOG_LOG:-$HOME/.claude/hive/watchdog.log}; mkdir -p "${WLOG%/*}"
say() { echo "$*"; echo "$(date '+%m-%d %I:%M %p') home-studio: $*" >> "$WLOG"; }
lc() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
[ -n "${STUDIO_REPO:-}" ] || { echo "hive-home-studio: no STUDIO_REPO in hive.conf: this install has no studio" >&2; exit 3; }
[ "$(lc "${REPO:-}")" != "$(lc "$STUDIO_REPO")" ] || { echo "hive-home-studio: already the studio checkout"; exit 0; }
[ "${HIVE_HOME_GAME:-0}" = 1 ] && { echo "hive-home-studio: HIVE_HOME_GAME=1: staying on $REPO"; exit 3; }
OS=${HIVE_INSTALL_OS:-$(uname -s)}
GAME=${HIVE_SLUG#*__}; D=${HIVE_WATCHDOG_DIR:-$HOME/.claude/hive}

# 1 the studio checkout
S=$HIVE_CHECKOUT_DIR/${STUDIO_REPO#*/}
if [ ! -d "$S/.git" ]; then
  mkdir -p "$HIVE_CHECKOUT_DIR" && hive_timeout 300 gh repo clone "$STUDIO_REPO" "$S" -- -q </dev/null >/dev/null 2>&1 \
    || { say "cannot clone $STUDIO_REPO into $S"; exit 1; }
  say "cloned $STUDIO_REPO into $S"
fi
smain=$(git -C "$S" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null); smain=${smain#origin/}
hive_checkout_idle "$S" "${smain:-main}" && hive_timeout 60 git -C "$S" pull -q --ff-only </dev/null >/dev/null 2>&1
srepo=$(sed -n 's/^REPO=//p' "$S/hive.conf" 2>/dev/null | head -n 1 | sed 's/[[:space:]]*#.*$//' | tr -d '"'"'"'\r')
if [ ! -f "$S/tools/agents/hive-watchdog.sh" ] || [ "$(lc "$srepo")" != "$(lc "$STUDIO_REPO")" ]; then
  echo "hive-home-studio: $S has no hive install yet (tools/agents and a hive.conf with REPO=$STUDIO_REPO); staying on $REPO" >&2; exit 3
fi
SNAME=${STUDIO_REPO#*/}; SSTATE=$HOME/.claude/hive/${STUDIO_REPO//\//__}/$HIVE_ACCOUNT

# 2 carry the machine config (never overwrite: a studio state that has its own wins)
mkdir -p "$SSTATE" || exit 1
for f in msg.conf discord.conf discord-bot-id topic-key hub-link triagemaster; do
  [ -f "$HIVE_STATE/$f" ] && [ ! -e "$SSTATE/$f" ] && cp -p "$HIVE_STATE/$f" "$SSTATE/$f" && say "carried $f into the studio state"
done

# the unattended session's allowlist (keepalive-args.txt: --allowedTools, --permission-mode, --add-dir <state>) is per machine and never
# committed; the studio session needs it or every hive script is refused in the headless run and its passes end in under a minute (the
# 2026-12-02 Windows test: three short passes, a crash loop). Same never-overwrite rule; its --add-dir names the game's state dir, so
# that path is rewritten to the studio's.
if [ -f "$HIVE_STATE/keepalive-args.txt" ] && [ ! -e "$SSTATE/keepalive-args.txt" ]; then
  _sslug=${STUDIO_REPO//\//__}
  # either separator: Windows writes C:\Users\x\.claude\hive\<slug>\<acct> (or C:/...); the one found is kept
  sed -E "s#hive([/\\\\])$HIVE_SLUG([/\\\\])$HIVE_ACCOUNT#hive\\1$_sslug\\2$HIVE_ACCOUNT#g" "$HIVE_STATE/keepalive-args.txt" > "$SSTATE/keepalive-args.txt" \
    && say "carried keepalive-args.txt into the studio state"
fi

# 3 the studio launchers, then its watchdog
( cd "$S" && HIVE_ACCOUNT=$HIVE_ACCOUNT HIVE_WATCHDOG_DIR=$D bash tools/agents/hive-install-watchdog.sh "$HIVE_ACCOUNT" ) >/dev/null \
  || { say "studio watchdog launchers not generated; staying on $REPO"; exit 1; }
case $OS in
  Darwin)
    ( cd "$S" && HIVE_WATCHDOG_DIR=$D bash tools/agents/hive-install-macos.sh "$HIVE_ACCOUNT" ) >/dev/null 2>&1 \
      || say "warning: the studio boot LaunchAgent was not installed (run: cd $S && bash tools/agents/hive-install-macos.sh $HIVE_ACCOUNT)";;
esac
case $OS in MINGW*|MSYS*|CYGWIN*) ;; *)
  command -v screen >/dev/null 2>&1 || { say "no screen: start the studio watchdog from your login script ($D/hive-watchdog-$SNAME-$HIVE_ACCOUNT.sh)"; exit 1; }
  screen -ls 2>/dev/null | grep -Eq "[0-9]\.hive-watchdog-$SNAME-$HIVE_ACCOUNT[[:space:]]" \
    || screen -dmS "hive-watchdog-$SNAME-$HIVE_ACCOUNT" bash "$D/hive-watchdog-$SNAME-$HIVE_ACCOUNT.sh"
  sleep 1
  screen -ls 2>/dev/null | grep -Eq "[0-9]\.hive-watchdog-$SNAME-$HIVE_ACCOUNT[[:space:]]" || { say "the studio watchdog did not start; staying on $REPO"; exit 1; }
  say "started the studio watchdog (hive-watchdog-$SNAME-$HIVE_ACCOUNT)";;
esac

# 4 retire this game's
[ "$OS" = Darwin ] && [ -f "$HIVE_DIR/hive-install-macos.sh" ] && HIVE_HOME_GAME=1 HIVE_WATCHDOG_DIR=$D bash "$HIVE_DIR/hive-install-macos.sh" "$HIVE_ACCOUNT" --uninstall >/dev/null 2>&1
rm -f "$D/hive-watchdog-$GAME-$HIVE_ACCOUNT.sh" "$D/hive-start-$GAME-$HIVE_ACCOUNT.command"
case $OS in MINGW*|MSYS*|CYGWIN*)
  # Windows: the studio's tasks are registered (step 3). Unregister this game's scheduled tasks for the account and stop its processes
  # (windows/hive-retire-game.ps1: found by the path they run, refuses unless the studio watchdog task exists). The studio watchdog
  # restarts msg, voice and the automergers within a minute. It also needs the studio's session task (HIVE_NO_SESSION=1: the
  # studio was installed with -NoSession).
  command -v powershell.exe >/dev/null 2>&1 || { say "no powershell.exe: $GAME's tasks were not retired; staying on $REPO"; exit 1; }
  _w() { cygpath -w "$1" 2>/dev/null || echo "$1"; }
  _rf=$(mktemp "${TMPDIR:-/tmp}/hive-retire.XXXXXX") || exit 1
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(_w "$HIVE_DIR/windows/hive-retire-game.ps1")" -Account "$HIVE_ACCOUNT" \
    -GameRoot "$(_w "$ROOT")" -StudioRoot "$(_w "$S")" -StateDir "$(_w "$HIVE_STATE")" ${HIVE_NO_SESSION:+-NoSession} > "$_rf" 2>&1; _rc=$?
  while IFS= read -r _l; do [ -n "$_l" ] && say "retire: ${_l%$'\r'}"; done < "$_rf"; rm -f "$_rf"
  [ "$_rc" = 0 ] || { say "the studio tasks are registered but $GAME's were not retired (rc $_rc); staying on $REPO"; exit 1; }
  say "moved $HIVE_ACCOUNT's hive to $S (the studio tasks replace $GAME's)"; exit 0;; esac
for s in watchdog boot at beacon msg voice; do
  hive_screen_stop "hive-$s-$GAME-$HIVE_ACCOUNT" && say "stopped hive-$s-$GAME-$HIVE_ACCOUNT"
done
# automergers and channel listeners are named by the repo they serve, not by the checkout that started them: stop them all for
# this account so the studio watchdog restarts each from the studio
for s in $(screen -ls 2>/dev/null | grep -oE "[0-9]+\.hive-(automerge|chan)-[^[:space:]]*-$HIVE_ACCOUNT([[:space:]]|$)" | sed 's/^[0-9]*\.//; s/[[:space:]]*$//' | sort -u); do
  hive_screen_stop "$s" && say "stopped $s (the studio watchdog restarts it)"
done
rm -f "$HIVE_STATE/watchdog-automergers" "$HIVE_STATE/watchdog-channels"
say "moved $HIVE_ACCOUNT's hive from $GAME to the studio checkout $S"
exit 0
