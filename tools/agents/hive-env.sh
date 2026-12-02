# Source me (bash). Resolves the account and loads hive.conf, accounts/_shared.conf and accounts/<handle>.conf.
# Account: env HIVE_ACCOUNT, else `gh api user -q .login` (cached 1 h). Exports HIVE_ACCOUNT, HIVE_DIR, HIVE_STATE (per repo and
# account local state dir), REPO, ROOT (main checkout), TZ, HIVE_TZ and every conf setting. Defines the hive_* helpers below.
# Runs on macOS (BSD date/stat, bash 3.2), Linux and Git Bash on Windows (GNU date/stat): the shims below pick the form.
# Fork budget (issue #338): every hive script sources this file, and a process spawn costs ~10x more on Git Bash, so the
# load path below uses parameter expansion instead of dirname/basename, and the platform probes (uname, GNU date, jq CRLF) and
# the checkout root run once per process tree: they are exported, and a child script that finds them set reuses them.
_s=${BASH_SOURCE[0]:-$0}; case $_s in */*) _s=${_s%/*}; [ -n "$_s" ] || _s=/;; *) _s=.;; esac
HIVE_DIR=$(cd "$_s" && pwd)
[ -n "${HIVE_OS:-}" ] || HIVE_OS=$(uname -s)
if [ -z "${HIVE_GNU:-}" ]; then   # a real probe (a Mac with GNU date first on PATH is GNU)
  if date --version >/dev/null 2>&1; then HIVE_GNU=1; else HIVE_GNU=0; fi
fi
export HIVE_OS HIVE_GNU

# ---- portable date/stat/sed/jq shims ---------------------------------------------------------------------
hive_fmt()       { local e=${1%.*}; if [ "$HIVE_GNU" = 1 ]; then date -d "@$e" "$2"; else date -r "$e" "$2"; fi; }   # epoch '+fmt'
hive_epoch_fmt() { hive_fmt "$@"; }
hive_mtime()     { if [ "$HIVE_GNU" = 1 ]; then stat -c %Y "$1" 2>/dev/null; else stat -f %m "$1" 2>/dev/null; fi; }   # file mtime, epoch s
# 2026-10-22T15:00:42Z -> epoch. hive_iso2epoch prints 0 on bad input; hive_iso_to_epoch fails instead.
hive_iso_to_epoch() { if [ "$HIVE_GNU" = 1 ]; then date -u -d "$1" +%s 2>/dev/null; else date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null; fi; }
hive_iso2epoch() { hive_iso_to_epoch "$1" || echo 0; }
hive_sed_i()     { if [ "$HIVE_OS" = Darwin ]; then sed -i '' "$@"; else sed -i "$@"; fi; }
hive_desktop_notify() {  # title message; best effort
  if command -v osascript >/dev/null 2>&1; then osascript -e "display notification \"$2\" with title \"$1\"" 2>/dev/null
  elif command -v notify-send >/dev/null 2>&1; then notify-send "$1" "$2" 2>/dev/null; fi; return 0; }
# Windows jq.exe ends lines with CRLF, which survives $(...) and breaks every comparison; --binary turns that off. Only wrapped when needed.
if [ -z "${HIVE_JQ_CRLF:-}" ]; then   # probed once per process tree, and only where jq.exe can exist (Windows)
  HIVE_JQ_CRLF=0
  case $HIVE_OS in MINGW*|MSYS*|CYGWIN*) case "$(command jq -n -r '"x","y"' 2>/dev/null)" in *$'\r'*) HIVE_JQ_CRLF=1;; esac;; esac
  export HIVE_JQ_CRLF
fi
[ "$HIVE_JQ_CRLF" = 1 ] && jq() { command jq -b "$@"; }
# hive_posix_tz <zone>: Git Bash (MSYS) has no zoneinfo and silently falls back to UTC for IANA names. On GNU date, when the
# zone prints as GMT, translate the common ones to POSIX rules (correct on every platform). Anything else passes through.
hive_posix_tz() {
  [ "$HIVE_GNU" = 1 ] && [ -n "$1" ] && [ "$(TZ=$1 date +%Z)" = GMT ] || { echo "$1"; return; }
  case $1 in
    America/New_York|America/Detroit|America/Toronto|US/Eastern) echo EST5EDT,M3.2.0,M11.1.0;;
    America/Chicago|US/Central) echo CST6CDT,M3.2.0,M11.1.0;;
    America/Denver|US/Mountain) echo MST7MDT,M3.2.0,M11.1.0;;
    America/Los_Angeles|US/Pacific) echo PST8PDT,M3.2.0,M11.1.0;;
    America/Phoenix) echo MST7;;
    Europe/London|Europe/Dublin|Europe/Lisbon) echo GMT0BST,M3.5.0/1,M10.5.0;;
    Europe/Berlin|Europe/Paris|Europe/Madrid|Europe/Rome|Europe/Amsterdam|Europe/Stockholm|Europe/Warsaw|CET) echo CET-1CEST,M3.5.0,M10.5.0/3;;
    Asia/Kolkata) echo IST-5:30;;
    Asia/Tokyo) echo JST-9;;
    Australia/Sydney|Australia/Melbourne) echo AEST-10AEDT,M10.1.0,M4.1.0/3;;
    *) echo "$1";;
  esac
}

# ---- account and conf ------------------------------------------------------------------------------------
# HIVE_ROOT: the main checkout these scripts live in; for a private install outside any repo, the install dir (tools/agents/../..)
case ${HIVE_ROOT_CACHE:-} in   # "<HIVE_DIR>|<root>", exported: a child script of the same checkout skips the git call
  "$HIVE_DIR|"*) HIVE_ROOT=${HIVE_ROOT_CACHE#*|};;
  *) HIVE_ROOT=$(git -C "$HIVE_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && HIVE_ROOT=${HIVE_ROOT%/*} || HIVE_ROOT=$(cd "$HIVE_DIR/../.." && pwd)
     HIVE_ROOT_CACHE="$HIVE_DIR|$HIVE_ROOT"; export HIVE_ROOT_CACHE;;
esac
HIVE_CONF=${HIVE_CONF:-$HIVE_ROOT/hive.conf}
if [ ! -f "$HIVE_CONF" ]; then echo "hive-env: no hive.conf at $HIVE_CONF (copy it from the template, or set HIVE_CONF)" >&2; return 1 2>/dev/null || exit 1; fi
if [ -z "${HIVE_ACCOUNT:-}" ]; then
  _c=$HOME/.claude/hive/.account-cache; _m=$(hive_mtime "$_c" || echo 0)
  if [ -f "$_c" ] && [ $(( $(date +%s) - ${_m:-0} )) -lt 3600 ]; then HIVE_ACCOUNT=$(cat "$_c")
  else HIVE_ACCOUNT=$(gh api user -q .login 2>/dev/null); [ -n "$HIVE_ACCOUNT" ] && { mkdir -p "$HOME/.claude/hive"; echo "$HIVE_ACCOUNT" > "$_c"; }; fi
fi
export HIVE_ACCOUNT HIVE_DIR
. "$HIVE_CONF"
# The roster (epic #44, grill round 6): account confs live in the studio repo (accounts/<handle>.conf, cached by
# hive_studio_sync into $HIVE_STUDIO_CACHE/accounts/). A game repo's tools/agents/accounts/<handle>.conf is the fallback while
# a machine has no cached studio copy yet, so a rollout never breaks a machine mid-way (and rolling back is deleting the cache).
# hive_acct_path <handle> sets acct_path (and acct_src: studio|repo) with no forks; hive_shared_path sets shared_path.
: "${STUDIO_REPO:=}" "${HIVE_STUDIO_CACHE:=$HOME/.claude/hive/studio}"
hive_acct_path() {
  if [ -n "$STUDIO_REPO" ] && [ -s "$HIVE_STUDIO_CACHE/accounts/$1.conf" ]; then acct_path=$HIVE_STUDIO_CACHE/accounts/$1.conf; acct_src=studio
  else acct_path=$HIVE_DIR/accounts/$1.conf; acct_src=repo; fi
}
hive_shared_path() {
  if [ -n "$STUDIO_REPO" ] && [ -s "$HIVE_STUDIO_CACHE/accounts/_shared.conf" ]; then shared_path=$HIVE_STUDIO_CACHE/accounts/_shared.conf
  else shared_path=$HIVE_DIR/accounts/_shared.conf; fi
}
hive_acct_path "${HIVE_ACCOUNT:-none}"
if [ ! -f "$acct_path" ]; then
  echo "hive-env: no account conf for ${HIVE_ACCOUNT:-<unknown>} (studio accounts/${HIVE_ACCOUNT:-<handle>}.conf or tools/agents/accounts/${HIVE_ACCOUNT:-<handle>}.conf; set HIVE_ACCOUNT or add the conf)" >&2; return 1 2>/dev/null || exit 1
fi
hive_shared_path
# REPO_PATH and INSTALL_CMD are per project: a studio conf is shared by every game, so it never sets them (hive.conf or the
# environment does); a repo conf may, as before.
_rp0=${REPO_PATH-}; _ic0=${INSTALL_CMD-}
[ -f "$shared_path" ] && . "$shared_path"
. "$acct_path"
if [ "$acct_src" = studio ]; then
  if [ -n "$_rp0" ]; then REPO_PATH=$_rp0; else unset REPO_PATH; fi
  if [ -n "$_ic0" ]; then INSTALL_CMD=$_ic0; else unset INSTALL_CMD; fi
fi
: "${RESET_GRACE_HOURS:=24}" "${MAX_WORKERS:=3}" "${FIVE_H_STOP_USED:=90}"   # the hub wins: settings.conf (hive_studio_settings), max_workers per account (hive_limits)
# Beacon resend gate and staleness (issue #77): hive-beacon.sh resends USAGE at least this often even when nothing moved, so a
# beacon is stale only when older than the resend interval plus a margin (default 60 + 15 = 75 min). Every "is this beacon
# stale" check uses BEACON_STALE_SECS; the hub mirrors it (BEACON_STALE_SEC in hub/src/shared/types.ts). Override in hive.conf.
: "${BEACON_RESEND_SECS:=3600}" "${BEACON_STALE_MARGIN_SECS:=900}"; : "${BEACON_STALE_SECS:=$(( BEACON_RESEND_SECS + BEACON_STALE_MARGIN_SECS ))}"
# The triagemaster role (issue #185): ONE rule, hive-tm-liveness.sh here and hub/src/shared/tmliveness.ts on the hub, both
# bound by tests/tm-liveness-vectors.json. An account holds a LEASE while its newest tick (hive-tm-tick.sh: its TM loop ran
# healthy) is under TM_LEASE_SECS (30 min) old; it is heard while its newest message or tick is under TM_HEARD_SECS (75 min,
# BEACON_STALE_SECS). Ticks reach the hub over the voice runner's socket (free) and come back in peer-ticks.txt; the hub's own
# verdict comes back in hub-tm.txt, which hive-succession.sh adopts while it is under TM_RELAY_FRESH_SECS (10 min) old.
# Without a fresh relay a healthy account sends a channel TICK at most every TM_TICK_CHANNEL_SECS (20 min). See hive.md
# "TM liveness". #214: the holder also sends a channel TICK every TM_TICK_HOLDER_SECS (25 min) with a fresh relay, so a machine that lost
# its hub relay still sees a live higher lease; and a machine whose relay went stale keeps the previous holder while it is eligible
# (the "incumbent" fact). #215: TM_SHORT_PASS_MAX passes in a row under TM_SHORT_PASS_SECS (hive-at-headless.sh) drop the tick.
# It replaces the runner-presence rule (#129: a connected runner is not a working TM loop) and the silent-holder
# ASK rule (#154: ticks stop long before anyone ASKs).
: "${TM_LEASE_SECS:=1800}" "${TM_HEARD_SECS:=$BEACON_STALE_SECS}" "${TM_RELAY_FRESH_SECS:=600}" "${TM_TICK_CHANNEL_SECS:=1200}" "${TM_TICK_HOLDER_SECS:=1500}" "${TM_SHORT_PASS_MAX:=3}" "${TM_SHORT_PASS_SECS:=60}" "${TM_CRASH_STALE_SECS:=3600}"
# HIVE_HELLO_GATE_SECS (60 min) is the one HELLO cadence: hive-msg.sh heartbeat and hello, the headless wrapper and the keepalive
# all send through it.
: "${HIVE_HELLO_GATE_SECS:=3600}"
: "${PEER_QUEUE_MIN:=5}" "${BEACON_FRESH_HOURS:=6}" "${DIGEST_HOUR:=9}" "${QUIET_START:=${NIGHT_START:-20}}" "${QUIET_END:=${NIGHT_END:-9}}"   # NIGHT_*: pre-pace confs
: "${MAIN_BRANCH:=main}" "${MERGE_METHOD:=merge}" "${DISCORD:=0}" "${MIN_WEEKLY_REMAINING_FOR_TICKETS:=0}" "${SUCCESSION_RANK:=9}"
: "${STUDIO_REPO:=}" "${HIVE_STUDIO_CACHE:=$HOME/.claude/hive/studio}"
: "${TRACKER:=github}" "${PRIVATE:=0}" "${SINGLE_ACCOUNT:=0}" "${SCOPE_FILTER:=}" "${WATCH_HOOKS:=}" "${CLOSEOUT_STATUS:=ready-for-human}"
: "${PROJECT_NAME:=}" "${OWNER:=}" "${DECISIONS_ISSUE:=}" "${REQUIRE_REVIEW_PASS:=1}" "${TRUSTED_TICKET_AUTHORS:=}" "${RESERVE:=0}"
: "${DISCORD_BUGS_NAME:=change-requests}" "${DISCORD_DEV_NAME:=hive}" "${DISCORD_DEV_ROLE:=Dev}" "${TICKETMAKER_CHANNEL:=}"
# private: nothing about AT ever lands on GitHub, Discord or the channel
[ "$PRIVATE" = 1 ] && SINGLE_ACCOUNT=1 && DECISIONS_ISSUE= && DISCORD=0
if [ "$TRACKER" = local ]; then
  TRACKER_DIR=${TRACKER_DIR:-$HIVE_ROOT/.scratch}
  case $TRACKER_DIR in /*|[A-Za-z]:/*|[A-Za-z]:\\*) ;; *) TRACKER_DIR=$HIVE_ROOT/$TRACKER_DIR;; esac
  [ -d "$TRACKER_DIR" ] || { echo "hive-env: TRACKER_DIR $TRACKER_DIR does not exist" >&2; return 1 2>/dev/null || exit 1; }
  export TRACKER_DIR
elif [ -z "${REPO:-}" ]; then echo "hive-env: REPO is not set in $HIVE_CONF" >&2; return 1 2>/dev/null || exit 1; fi
[ -n "${TZ:-}" ] && { [ "$HIVE_GNU" = 1 ] && TZ=$(hive_posix_tz "$TZ"); export TZ; }   # hive_posix_tz only rewrites on GNU date
export REPO
_tzl=""; [ -n "${TZ_LABEL:-}" ] || { TZ_LABEL=$(date +%Z); _tzl=$TZ_LABEL; }
# HIVE_TZ: the one zone every hive-wide time is shown in (status, asks, #hive posts), so accounts in different zones agree.
# Default: this account's TZ. HIVE_TZ_LABEL is printed after those times.
if [ -z "${HIVE_TZ:-}" ]; then HIVE_TZ=${TZ:-}   # already translated above
elif [ "$HIVE_GNU" = 1 ]; then HIVE_TZ=$(hive_posix_tz "$HIVE_TZ"); fi
if [ -z "${HIVE_TZ_LABEL:-}" ]; then   # same zone as TZ, whose label was just read: no second date call
  if [ -n "$_tzl" ] && [ -n "${TZ:-}" ] && [ "$HIVE_TZ" = "$TZ" ]; then HIVE_TZ_LABEL=$_tzl; else HIVE_TZ_LABEL=$(TZ=${HIVE_TZ:-$TZ} date +%Z); fi
fi; export HIVE_TZ HIVE_TZ_LABEL
hive_tzfmt() { TZ=${HIVE_TZ:-${TZ:-}} hive_fmt "$@"; }   # hive_tzfmt <epoch> <+format>: a time in HIVE_TZ
# PROJECT_NAME: the hive's voice (Discord posts, notifications); default the repo name
[ -n "$PROJECT_NAME" ] || { PROJECT_NAME=${REPO:-}; PROJECT_NAME=${PROJECT_NAME#*/}; PROJECT_NAME=${PROJECT_NAME:-${HIVE_ROOT##*/}}; }
ROOT=${REPO_PATH:-$HIVE_ROOT}
# HIVE_CHECKOUT_DIR: the folder holding self-serve repo clones (hive-stack.sh checkout), outside ~/.claude; default: beside the game checkout
HIVE_CHECKOUT_DIR=${HIVE_CHECKOUT_DIR:-$(dirname "$ROOT")}; export HIVE_CHECKOUT_DIR
# REPO_PATHS: every checkout AT ships to (private installs can drive several client repos); default the one ROOT
REPO_PATHS=${REPO_PATHS:-$ROOT}
_rp=""; for _p in $REPO_PATHS; do case $_p in /*|[A-Za-z]:/*|[A-Za-z]:\\*) _rp+="$_p ";; *) _rp+="$HIVE_ROOT/$_p ";; esac; done; REPO_PATHS=${_rp% }; export REPO_PATHS
# per repo and account local state, so several accounts or repos on one machine never collide
HIVE_SLUG=${PROJECT:-${REPO:-${HIVE_ROOT##*/}}}; HIVE_SLUG=${HIVE_SLUG//\//__}
HIVE_STATE=${HIVE_STATE_DIR:-$HOME/.claude/hive/$HIVE_SLUG/$HIVE_ACCOUNT}   # HIVE_STATE_DIR: scratch state for tests
# One-time move from the claude-autotriage layout (~/.claude/at/<repo>/<handle>): same file names, so the mode, outbox,
# inbox, msg.conf and usage snapshot carry over on every machine that pulls the rename, not only the installer's.
if [ -z "${HIVE_STATE_DIR:-}" ] && [ ! -e "$HIVE_STATE" ] && [ -d "$HOME/.claude/at/$HIVE_SLUG/$HIVE_ACCOUNT" ]; then
  mkdir -p "${HIVE_STATE%/*}" && mv "$HOME/.claude/at/$HIVE_SLUG/$HIVE_ACCOUNT" "$HIVE_STATE" 2>/dev/null &&
    echo "hive-env: moved state ~/.claude/at/$HIVE_SLUG/$HIVE_ACCOUNT -> $HIVE_STATE" >&2
fi
# One-time import from the old pf-* hive (Pickfight, Match3). hive.conf LEGACY_STATE, written by install.sh from the old
# pf-env.sh, names each account's old state dir relative to $HOME: space-separated "<handle>=<dir>" rules, then one bare
# "<dir>" for every other handle, where {handle} stands for the handle. That dir can be ~/.claude itself (shared with
# Claude Code and other projects), so only the known hive files are copied (never moved) under their hive names, private
# (600), and the PF_ key prefix in the confs becomes HIVE_. Nothing is read aloud: the confs hold the channel topic and the
# Discord token.
hive_legacy_import() {
  local r p="" src m f n c=0
  for r in $LEGACY_STATE; do
    case $r in *=*) [ "${r%%=*}" = "$HIVE_ACCOUNT" ] || continue; p=${r#*=};; *) p=$r;; esac; break
  done
  p=${p//\{handle\}/$HIVE_ACCOUNT}; src=$HOME/$p
  [ -n "$p" ] && [ -d "$src" ] || return 0
  mkdir -p "$HIVE_STATE" || return 0
  for m in pf-msg.conf:msg.conf pf-discord.conf:discord.conf pf-triagemaster:triagemaster pf-ticketmaker:ticketmaker \
           pf-takeover:takeover pf-at-mode:at-mode pf-stuck:stuck .pf-triage-seen:.triage-seen usage-snapshot.json \
           msg-inbox.log .msg-last-id ask-open.txt reserve-last-launch "$src"/.discord-*-last "$src"/.discord-*-handled; do
    f=${m%%:*}; f=${f##*/}; n=${m#*:}; n=${n##*/}
    [ -e "$src/$f" ] || continue
    case $f in
      *.conf) ( umask 077; sed 's/^PF_/HIVE_/' "$src/$f" > "$HIVE_STATE/$n" );;
      *) cp -Rp "$src/$f" "$HIVE_STATE/$n" || continue; [ -d "$HIVE_STATE/$n" ] || chmod 600 "$HIVE_STATE/$n";;
    esac
    c=$((c + 1))
  done
  [ $c -gt 0 ] && echo "hive-env: imported $c state files from ~/$p (the old pf-* hive; kept there) -> $HIVE_STATE" >&2
  return 0
}
if [ -z "${HIVE_STATE_DIR:-}" ] && [ ! -e "$HIVE_STATE" ] && [ -n "${LEGACY_STATE:-}" ]; then hive_legacy_import; fi
[ -d "$HIVE_STATE" ] || mkdir -p "$HIVE_STATE"; export HIVE_STATE ROOT HIVE_SLUG
# ---- account state, keyed studio-wide (issue #198) --------------------------------------------------------------------
# $HIVE_STATE is per repo AND account. Files that describe the ACCOUNT or the MACHINE (the usage snapshot, pace tuning and
# history, the AT/MT mode, the self-throttle flag and its timers, the weekly drill result) live once per account in
# $HIVE_ACCT_STATE = ~/.claude/hive/_account/<handle>/, whatever repo's script reads them. Everything else (msg.conf,
# discord.conf, outbox, ticketmaker, watcher cursors, hub inbox, id ledgers, pids) stays in $HIVE_STATE.
# Tests: HIVE_STATE_DIR alone makes HIVE_ACCT_STATE the same dir (no split); HIVE_ACCT_STATE_DIR forces a separate one.
# Copy-only migration (never a move, so a running old-version script, an in-flight claim or a cursor keeps working at the old
# path): the first run copies, per file, the NEWEST copy across every repo of this account (~/.claude/hive/*/<handle>/) into the
# new dir, then drops $HIVE_ACCT_STATE/.migrated. Every later run is the read-through: a file still missing in the new dir is
# copied from this repo's old path, and the usage snapshot (one writer overwriting it) is re-copied when the old path is newer
# (an old-version statusline). The throttle flag and timers are never read through after the migration: a stale old copy in
# another repo must not re-throttle a machine that cleared. Files are written to the new path only. bash 3.2 / Git Bash safe
# (builtins only on the hot path, no mv -n, no cp -n).
HIVE_STATE_ROOT=${HIVE_STATE_ROOT:-$HOME/.claude/hive}
HIVE_ACCT_STATE=${HIVE_ACCT_STATE_DIR:-${HIVE_STATE_DIR:-$HIVE_STATE_ROOT/_account/$HIVE_ACCOUNT}}
# The ntfy send counter is one per machine (issue #230; ntfy's free quota is per IP, not per repo or account): HIVE_MSG_COUNT_DIR, by
# default the state root (HIVE_STATE_DIR when a test sets one, so tests never touch the real root). hive-msg.sh appends to .msg-count-<UTC day>.
HIVE_MSG_COUNT_DIR=${HIVE_MSG_COUNT_DIR:-${HIVE_STATE_DIR:-$HIVE_STATE_ROOT}}
HIVE_ACCT_FILES="usage-snapshot.json pace-tuning.conf pace-windows.csv pace-log.csv .pace-window at-mode drill-last drill.log .drill-week"
HIVE_ACCT_FLAGS="throttled .throttle-since .throttle-pinged .throttle-healthy throttle.log"
hive_acct_copy() { local t=$2.tmp.$$; cp -p "$1" "$t" 2>/dev/null && chmod 600 "$t" 2>/dev/null; mv -f "$t" "$2" 2>/dev/null || { rm -f "$t"; return 1; }; }
hive_acct_sync() {
  [ "$HIVE_ACCT_STATE" != "$HIVE_STATE" ] || return 0
  [ -d "$HIVE_ACCT_STATE" ] || mkdir -p "$HIVE_ACCT_STATE" 2>/dev/null || return 0
  local f o n best c=0
  if [ ! -e "$HIVE_ACCT_STATE/.migrated" ]; then
    for f in $HIVE_ACCT_FILES $HIVE_ACCT_FLAGS; do
      n=$HIVE_ACCT_STATE/$f; [ -e "$n" ] && continue; best=""
      for o in "$HIVE_STATE/$f" "$HIVE_STATE_ROOT"/*/"$HIVE_ACCOUNT/$f"; do
        [ -f "$o" ] && [ "$o" != "$n" ] || continue
        if [ -z "$best" ] || [ "$o" -nt "$best" ]; then best=$o; fi
      done
      [ -n "$best" ] && hive_acct_copy "$best" "$n" && c=$((c + 1))
    done
    : > "$HIVE_ACCT_STATE/.migrated" 2>/dev/null && [ $c -gt 0 ] && echo "hive-env: copied $c account state files (newest across repos; kept in place) -> $HIVE_ACCT_STATE" >&2
    return 0
  fi
  for f in $HIVE_ACCT_FILES; do
    o=$HIVE_STATE/$f; n=$HIVE_ACCT_STATE/$f
    [ -f "$o" ] || continue
    if [ ! -e "$n" ] || { [ "$f" = usage-snapshot.json ] && [ "$o" -nt "$n" ]; }; then hive_acct_copy "$o" "$n"; fi
  done
  return 0
}
hive_acct_sync; export HIVE_ACCT_STATE
HIVE_OUTBOX=$HIVE_STATE/outbox.log

# ---- accounts and the triagemaster role -----------------------------------------------------------------
# hive_handles: the studio roster (cached accounts/*.conf) and this repo's confs, each handle once (a studio conf wins)
hive_handles() {
  local f b seen=" "
  for f in "$HIVE_STUDIO_CACHE"/accounts/*.conf "$HIVE_DIR"/accounts/*.conf; do
    [ -e "$f" ] || continue; b=${f##*/}; b=${b%.conf}
    case $b in _*|example-*) continue;; esac
    [ -n "$STUDIO_REPO" ] || case $f in "$HIVE_STUDIO_CACHE"/*) continue;; esac
    case $seen in *" $b "*) continue;; esac
    seen="$seen$b "; echo "$b"
  done
}
hive_rank_of() { hive_acct_path "$1"; sed -n 's/^SUCCESSION_RANK=\([0-9]*\).*/\1/p' "$acct_path" 2>/dev/null | head -n 1; }
hive_conf_of() { hive_acct_path "$1"; sed -n "s/^$2=//p" "$acct_path" 2>/dev/null | sed 's/[[:space:]]*#.*//; s/^"//; s/"$//' | head -n 1; }   # <handle> <KEY>
hive_is_reserve() { [ "$(hive_conf_of "$1" RESERVE)" = 1 ]; }
hive_display_name() { local n; n=$(hive_conf_of "$1" DISPLAY_NAME); hive_is_reserve "$1" && n="${n:-$1} (reserve)"; [ -n "$n" ] && echo "$n ($1)" || echo "$1"; }
hive_rank1() { for h in $(hive_handles); do [ "$(hive_rank_of "$h")" = 1 ] && echo "$h"; done | head -1; }
# hive_peers: the other accounts that get work (WATCH_PEERS when set, else every other account conf), minus the ones
# switched out in the hub (hive_is_out): an account that is out is never assigned tickets or woken about its queue.
hive_peers() {
  local h l; if [ -n "${WATCH_PEERS:-}" ]; then l=$WATCH_PEERS; else l=$(hive_handles); fi
  for h in $l; do
    [ -z "${WATCH_PEERS:-}" ] && [ "$h" = "$HIVE_ACCOUNT" ] && continue
    hive_is_out "$h" || echo "$h"
  done
}
# hive_triagemaster: the holder hive-succession.sh last wrote, else the top of the queue (hive_queue_top)
hive_triagemaster() { cat "$HIVE_STATE/triagemaster" 2>/dev/null || hive_queue_top; }
# an account that is out never acts as the triagemaster, even before succession has moved the role on
# One definition of "untriaged" (#205), shared by hive-triage-watch.sh (the UNTRIAGED wake) and hive-tm-check.sh (check 6), so the
# two can never disagree and wake-loop again. An open issue (not a PR, not in the skip list) is untriaged when it has no priority
# label (critical, high, medium, low, or the old p1/p2/p3 until #132 retires them) or no assignee (hive.md rules 4-5: every ticket
# gets a priority and an owner from the triagemaster). HIVE_PRIORITY_ERE is the one place the label set lives.
HIVE_PRIORITY_ERE='^(critical|high|medium|low|p[123])$'
# hive_untriaged <issues-json-array> [skip-numbers, space separated]: the untriaged issue numbers, one per line.
hive_untriaged() {
  printf '%s' "$1" | jq -r --arg skip "${2:-}" --arg pre "$HIVE_PRIORITY_ERE" '($skip|split(" ")|map(select(length>0)|tonumber)) as $s | .[] | select(.pull_request==null and (.number|IN($s[])|not)) | select(((.labels|map(.name)|map(test($pre))|any)|not) or ((.assignees|length)==0)) | .number' 2>/dev/null
}
hive_is_triagemaster() { [ "$SINGLE_ACCOUNT" = 1 ] || { [ "$(hive_triagemaster)" = "$HIVE_ACCOUNT" ] && ! hive_is_out; }; }
[ "$SINGLE_ACCOUNT" = 1 ] && { hive_peers() { :; }; hive_triagemaster() { echo "$HIVE_ACCOUNT"; }; }

# ---- tracker (TRACKER=github: GitHub Issues; TRACKER=local: TRACKER_DIR/<feature>/issues/NN-slug.md, one "Status:" line) ----
# Local ticket ids are "<feature>/<NN>", e.g. ipad/01. SCOPE_FILTER (ERE) limits AT to tickets whose file or body matches it.
hive_ticket_file() { ls "$TRACKER_DIR/${1%%/*}/issues/${1#*/}"-*.md 2>/dev/null | head -1; }
hive_ticket_status() { sed -n 's/^Status: *\([A-Za-z-]*\).*/\1/p' "$(hive_ticket_file "$1")" | head -1; }
hive_ticket_title() { sed -n '1s/^# *//p' "$(hive_ticket_file "$1")" | cut -c1-60; }
hive_in_scope() { [ -z "$SCOPE_FILTER" ] || grep -qE "$SCOPE_FILTER" "$1"; }   # file
# hive_tickets <status-ERE>: in-scope local ticket ids whose Status matches
hive_tickets() {
  local f id; for f in "$TRACKER_DIR"/*/issues/[0-9]*-*.md; do
    [ -e "$f" ] || continue
    grep -qE "^Status: *($1)([^A-Za-z-]|$)" "$f" || continue
    hive_in_scope "$f" || continue
    id=${f#$TRACKER_DIR/}; id=${id%%/issues/*}/$(basename "$f" | cut -d- -f1); echo "$id"
  done
}
# hive_set_status <id> <status> ["comment"]: rewrites the Status line and appends a dated comment under ## Comments
hive_set_status() {
  local f; f=$(hive_ticket_file "$1") || return 1; [ -n "$f" ] || return 1
  awk -v s="$2" '!d && /^Status:/ {print "Status: " s; d=1; next} {print}' "$f" > "$f.hive-tmp" && mv "$f.hive-tmp" "$f"   # first Status line only
  if [ -n "${3:-}" ]; then grep -q '^## Comments' "$f" || printf '\n## Comments\n' >> "$f"; printf '\n- %s (AT) %s\n' "$(date +%F)" "$3" >> "$f"; fi
}
# active work packages: Atlas state files (removed at closeout)
hive_active_packages() { ls "$ROOT"/.claude/atlas-state/*.json 2>/dev/null | wc -l | tr -d ' '; }
# PRs AT may act on: private mode only touches PRs this account opened
hive_pr_author_flag() { [ "$PRIVATE" = 1 ] && echo "--author @me"; }
# review-blocked marker: a GitHub label normally; a local file in private mode (no labels on client repos)
hive_review_blocked() { # <repo-slug> <pr>
  if [ "$PRIVATE" = 1 ]; then [ -f "$HIVE_STATE/review-blocked/${1//\//__}-$2" ]; else gh pr view "$2" -R "$1" --json labels -q '.labels[].name' 2>/dev/null | grep -qx review-blocked; fi; }
# review-passed marker (REQUIRE_REVIEW_PASS=1: hive-automerge.sh and hive-ship.sh merge only PRs that carry it): the
# review-passed label normally; a local file in private mode. hive_mark_review <slug> <pr> passed|blocked|clear [findings-file] sets it.
hive_review_passed() { # <repo-slug> <pr>
  [ "$REQUIRE_REVIEW_PASS" = 1 ] || return 0
  if [ "$PRIVATE" = 1 ]; then [ -f "$HIVE_STATE/review-passed/${1//\//__}-$2" ]; else gh pr view "$2" -R "$1" --json labels -q '.labels[].name' 2>/dev/null | grep -qx review-passed; fi; }
# hive_grill_pr <repo-slug> <pr>: 0 only when the PR's changed files are exactly hive.conf GRILL_DOC and its author is this
# account (the one review mark a control panel may set; docs/agents/hive.md "Grill results go to the repo at once").
hive_grill_pr() {
  [ "$PRIVATE" != 1 ] && [ -n "${GRILL_DOC:-}" ] && [ "$(gh pr view "$2" -R "$1" --json files,author -q '"\(.author.login) \([.files[].path] | join(","))"' 2>/dev/null)" = "$HIVE_ACCOUNT $GRILL_DOC" ]
}
# hive_mark_review <repo-slug> <pr> passed|blocked|clear [findings-file]: with `passed` and a findings file (non-private
# mode), the file is first posted as a PR comment whose first line is HIVE_REVIEW_MARKER (prepended if missing), the audit
# trail rule 12 needs for a triagemaster-authored conflict-risk PR. Without a file, `passed` is refused on a conflict-risk PR
# authored by this account unless that comment already exists.
hive_review_findings_missing() { # <slug> <pr>: 0 when the PR is this account's own conflict-risk PR with no findings comment
  [ "$(gh pr view "$2" -R "$1" --json author -q .author.login 2>/dev/null)" = "${HIVE_ACCOUNT:-}" ] || return 1
  hive_pr_conflict_risk "$1" "$2" || return 1
  ! hive_review_findings_posted "$1" "$2"
}
hive_mark_review() {
  hive_grill_pr "$1" "$2" || hive_guard mark-review || return 1
  local k=${1//\//__}-$2 d
  if [ "$PRIVATE" = 1 ]; then
    rm -f "$HIVE_STATE/review-passed/$k" "$HIVE_STATE/review-blocked/$k"
    case $3 in passed|blocked) d=$HIVE_STATE/review-$3; mkdir -p "$d"; date +%s > "$d/$k";; esac; return 0
  fi
  case $3 in
    passed)
      if [ -n "${4:-}" ]; then
        [ -r "$4" ] || { echo "hive_mark_review: findings file $4 not readable" >&2; return 1; }
        local f; f=$(mktemp "${TMPDIR:-/tmp}/hive-review.XXXXXX") || return 1
        { [ "$(head -n 1 "$4")" = "$HIVE_REVIEW_MARKER" ] || echo "$HIVE_REVIEW_MARKER"; cat "$4"; } > "$f"
        gh pr comment "$2" -R "$1" --body-file "$f" >/dev/null; local rc=$?; rm -f "$f"
        [ $rc = 0 ] || { echo "hive_mark_review: posting the findings comment failed" >&2; return 1; }
      elif hive_review_findings_missing "$1" "$2"; then
        echo "hive_mark_review: refused: conflict-risk PR authored by this account needs the reviewer's findings as a $HIVE_REVIEW_MARKER comment; pass a findings file: hive_mark_review $1 $2 passed <file>" >&2; return 1
      fi
      gh pr edit "$2" -R "$1" --add-label review-passed --remove-label review-blocked >/dev/null;;
    blocked) gh pr edit "$2" -R "$1" --add-label review-blocked --remove-label review-passed >/dev/null;;
    *) gh pr edit "$2" -R "$1" --remove-label review-passed --remove-label review-blocked >/dev/null;;
  esac
}
hive_slug_of() { git -C "$1" remote get-url origin 2>/dev/null | sed -E 's#^.*[:/]([^/:]+/[^/]+)$#\1#; s#\.git$##'; }

# ---- studio-wide settings (STUDIO_REPO, edited from the hive hub) ----------------------------------------
# The cache is $HIVE_STUDIO_CACHE (~/.claude/hive/studio), shared by every game on this machine. Reads never call GitHub.
HIVE_STUDIO_FILES="hive/account-limits.conf hive/accounts-active.conf hive/settings.conf hive/ticket-maker.conf hive/projects.conf"
# hive_studio_sync_accounts: cache the studio's accounts/*.conf (the roster, epic #44) in $HIVE_STUDIO_CACHE/accounts/. A conf is
# replaced only by a successful, non-empty fetch (a failed one keeps the last copy). A conf the studio no longer lists is
# removed, but only after a successful listing, so GitHub being down never empties the roster; a 404 on the folder empties
# it (the machine then falls back to the repo's confs).
hive_studio_sync_accounts() {
  local d=$HIVE_STUDIO_CACHE/accounts names n t f
  mkdir -p "$d" || return 0
  if names=$(gh api "repos/$STUDIO_REPO/contents/accounts" --jq '.[].name' 2>&1); then
    names=${names//$'\r'/}
    for n in $names; do
      case $n in *.conf) ;; *) continue;; esac
      case ${n%.conf} in ''|*[!A-Za-z0-9_.-]*) continue;; esac
      if t=$(gh api "repos/$STUDIO_REPO/contents/accounts/$n" -H "Accept: application/vnd.github.raw+json" 2>&1) && [ -n "$t" ]; then
        printf '%s\n' "$t" > "$d/$n.tmp.$$" && mv "$d/$n.tmp.$$" "$d/$n"
      fi
    done
    for f in "$d"/*.conf; do
      [ -e "$f" ] || continue; n=${f##*/}
      case $'\n'$names$'\n' in *$'\n'"$n"$'\n'*) ;; *) rm -f "$f";; esac
    done
  else
    case $names in *"Not Found"*|*"HTTP 404"*) rm -f "$d"/*.conf;; esac
  fi
  return 0
}
# hive_studio_sync: refresh the cached studio files from GitHub at most every 5 min (hive-beacon.sh calls it). A failed
# fetch keeps the last copy; a file the studio does not have is cached empty.
hive_studio_sync() {
  [ -n "$STUDIO_REPO" ] || return 0
  local p f t m stamp=$HIVE_STUDIO_CACHE/.synced-at
  mkdir -p "$HIVE_STUDIO_CACHE" || return 0
  m=$(hive_mtime "$stamp" || echo 0)
  [ $(( $(date +%s) - ${m:-0} )) -lt 300 ] && return 0
  touch "$stamp"
  hive_studio_sync_accounts
  for p in $HIVE_STUDIO_FILES; do
    f=$HIVE_STUDIO_CACHE/${p##*/}
    if t=$(gh api "repos/$STUDIO_REPO/contents/$p" -H "Accept: application/vnd.github.raw+json" 2>&1); then
      printf '%s\n' "$t" > "$f.tmp.$$" && mv "$f.tmp.$$" "$f"
    else
      case $t in *"Not Found"*|*"HTTP 404"*) : > "$f";; esac
    fi
  done
  return 0
}
# hive_studio_settings: the studio-wide settings from the hub (hive/settings.conf: "key=value" lines, "#" comments) replace
# the conf values: reset_spend_hours (0-72) -> RESET_GRACE_HOURS, offline_hours (1-48) ->
# BEACON_FRESH_HOURS, ready_ticket_min (0-50) -> PEER_QUEUE_MIN. Other keys, and values
# that are not whole numbers in range, are ignored. Runs at load, so no forks.
hive_studio_settings() {
  local l k v f=$HIVE_STUDIO_CACHE/settings.conf
  [ -n "$STUDIO_REPO" ] && [ -s "$f" ] || return 0
  while IFS= read -r l || [ -n "$l" ]; do
    l=${l%%#*}; l=${l//[[:space:]]/}
    case $l in *=*) ;; *) continue;; esac
    k=${l%%=*}; v=${l#*=}
    case $v in ''|*[!0-9]*) continue;; esac
    [ ${#v} -le 3 ] || continue
    v=$((10#$v))
    case $k in
      reset_spend_hours) [ "$v" -le 72 ] && RESET_GRACE_HOURS=$v;;
      offline_hours) [ "$v" -ge 1 ] && [ "$v" -le 48 ] && BEACON_FRESH_HOURS=$v;;
      ready_ticket_min) [ "$v" -le 50 ] && PEER_QUEUE_MIN=$v;;
    esac
  done < "$f"
  return 0
}
# hive_tm_mode: sets tm_mode to this game's ticket-maker mode, full|suggestions|off (docs/agents/hive.md rule 11). The hub's
# studio hive/ticket-maker.conf ("<owner/repo>=full|suggestions|off" lines, "#" comments) wins: the line for $REPO (any case;
# the last one if repeated; bad values ignored). Without one, the local $HIVE_STATE/ticketmaker (hive-ticketmaker.sh; the old
# on -> full, off -> suggestions), default full. No forks: the status line and the watcher call it.
hive_tm_mode() {
  local l k v nc f=$HIVE_STUDIO_CACHE/ticket-maker.conf; tm_mode=""
  if [ -n "$STUDIO_REPO" ] && [ -n "$REPO" ] && [ -s "$f" ]; then
    nc=0; shopt -q nocasematch && nc=1; shopt -s nocasematch
    while IFS= read -r l || [ -n "$l" ]; do
      l=${l%%#*}; l=${l//[[:space:]]/}
      case $l in *=*) ;; *) continue;; esac
      k=${l%%=*}; v=${l#*=}
      [[ $k == "$REPO" ]] || continue
      case $v in full) tm_mode=full;; suggestions) tm_mode=suggestions;; off) tm_mode=off;; esac
    done < "$f"
    [ "$nc" = 1 ] || shopt -u nocasematch
  fi
  [ -n "$tm_mode" ] && return 0
  l=""; read -r l 2>/dev/null < "$HIVE_STATE/ticketmaker"; l=${l//[[:space:]]/}
  case $l in off|suggestions) tm_mode=suggestions;; *) tm_mode=full;; esac
  return 0
}
# hive_limits <handle>: sets l_5h (FIVE_H_STOP_USED), l_wmin (MIN_WEEKLY_REMAINING_FOR_TICKETS), l_auto (AUTO_FILE, 0|1)
# and l_max (MAX_WORKERS, 1-6, empty when the studio file sets none) for that account. The hub's studio
# hive/account-limits.conf ("<handle> five_h=<used %> weekly=<used %> auto_file=0|1 max_workers=<1-6>", every key optional) wins: the handle's own line, then its "*" line (the studio default for everyone); then the account
# conf, then _shared.conf, then 90, 0 and 0. weekly=W is stored as l_wmin = 100 - W. No forks in the common case.
hive_limits() {
  local h k v kv rest d_5h="" d_wmin="" d_auto="" d_max="" f=$HIVE_STUDIO_CACHE/account-limits.conf; l_5h=""; l_wmin=""; l_auto=""; l_max=""
  if [ -n "$STUDIO_REPO" ] && [ -s "$f" ]; then
    while read -r h rest; do
      case $h in ''|'#'*) continue;; esac
      # the hub writes the roster spelling, which is the conf name; "*" is the studio default
      if [ "$h" = "$1" ]; then
        for kv in $rest; do
          k=${kv%%=*}; v=${kv#*=}
          case $v in ''|*[!0-9]*) continue;; esac
          [ "$k" = auto_file ] && { case $v in 0|1) l_auto=$v;; esac; continue; }
          [ "$k" = max_workers ] && { case $v in [1-6]) l_max=$v;; esac; continue; }
          [ "$v" -ge 1 ] && [ "$v" -le 100 ] || continue
          case $k in five_h) l_5h=$v;; weekly) l_wmin=$(( 100 - v ));; esac
        done
      elif [ "$h" = '*' ]; then
        for kv in $rest; do
          k=${kv%%=*}; v=${kv#*=}
          case $v in ''|*[!0-9]*) continue;; esac
          [ "$k" = auto_file ] && { case $v in 0|1) d_auto=$v;; esac; continue; }
          [ "$k" = max_workers ] && { case $v in [1-6]) d_max=$v;; esac; continue; }
          [ "$v" -ge 1 ] && [ "$v" -le 100 ] || continue
          case $k in five_h) d_5h=$v;; weekly) d_wmin=$(( 100 - v ));; esac
        done
      fi
    done < "$f"
    [ -n "$l_5h" ] || l_5h=$d_5h; [ -n "$l_wmin" ] || l_wmin=$d_wmin; [ -n "$l_auto" ] || l_auto=$d_auto
    [ -n "$l_max" ] || l_max=$d_max
  fi
  if [ "$1" = "$HIVE_ACCOUNT" ]; then
    [ -n "$l_5h" ] || l_5h=$FIVE_H_STOP_USED_CONF; [ -n "$l_wmin" ] || l_wmin=$MIN_WEEKLY_REMAINING_FOR_TICKETS_CONF
    [ -n "$l_auto" ] || l_auto=$AUTO_FILE_CONF
    return 0
  fi
  [ -n "$l_auto" ] || { l_auto=$(hive_conf_of "$1" AUTO_FILE); case $l_auto in 1) ;; *) l_auto=0;; esac; }
  for k in FIVE_H_STOP_USED MIN_WEEKLY_REMAINING_FOR_TICKETS; do
    case $k in FIVE_H_STOP_USED) [ -n "$l_5h" ] && continue;; *) [ -n "$l_wmin" ] && continue;; esac
    v=$(hive_conf_of "$1" "$k")
    hive_shared_path
    case $v in ''|*[!0-9]*) v=$(sed -n "s/^$k=//p" "$shared_path" 2>/dev/null | sed 's/[[:space:]]*#.*//; s/^"//; s/"$//' | head -n 1);; esac
    case $v in ''|*[!0-9]*) case $k in FIVE_H_STOP_USED) v=90;; *) v=0;; esac;; esac
    case $k in FIVE_H_STOP_USED) l_5h=$v;; *) l_wmin=$v;; esac
  done
  return 0
}
# hive_weekly_capped <used7> <weekly reset epoch> <min remaining>: 0 when the account is at its weekly ticket limit, i.e. its
# remaining weekly (100 - used7) is at or below <min remaining>, outside the last RESET_GRACE_HOURS before its weekly reset
# (that window spends what is left). Unknown used7: not capped. Unknown reset: capped.
hive_weekly_capped() {
  case $1 in ''|*[!0-9]*) return 1;; esac
  [ $(( 100 - $1 )) -le "${3:-0}" ] || return 1
  case $2 in ''|*[!0-9]*|0) return 0;; esac
  [ $(( $2 - $(date +%s) )) -gt $(( RESET_GRACE_HOURS * 3600 )) ]
}
# hive_weekly_stopped <used7> <weekly reset epoch> <min remaining>: 0 when the account starts no work at all: at its weekly stop
# (hive_weekly_capped, so not in the last RESET_GRACE_HOURS), or at 100% with the reset ahead (or unknown), grace or not.
hive_weekly_stopped() {
  case $1 in ''|*[!0-9]*) return 1;; esac
  if [ "$1" -ge 100 ]; then
    case $2 in ''|*[!0-9]*|0) return 0;; esac
    [ "$2" -gt "$(date +%s)" ] && return 0
  fi
  hive_weekly_capped "$@"
}
# hive_dev_throttled <handle>: the beacon in hive_beacon's b_* vars shows an account that must sit idle (rules 2, 3, 5): 5h at
# its own stop (hive_limits) with the window still open, or weekly at its own weekly stop with the reset more than
# RESET_GRACE_HOURS away, or at 100% with the reset ahead. Unknown numbers do not exempt. Also sets v_free: the epoch the last
# of those stops lifts (0 when none applies).
hive_dev_throttled() {
  local r now t=1; now=$(date +%s); v_free=0; hive_limits "$1"
  if [ -n "$b_used" ] && [ -n "$b_reset" ] && r=$(hive_iso_to_epoch "$b_reset"); then
    if [ "$b_used" -ge 100 ] && [ "$r" -gt "$now" ]; then t=0; v_free=$r
    elif hive_weekly_capped "$b_used" "$r" "$l_wmin"; then t=0; v_free=$(( r - RESET_GRACE_HOURS * 3600 )); fi
  fi
  if [ -n "$b_p5" ] && [ "$b_p5" -ge "$l_5h" ] && [ -n "$b_r5" ] && r=$(hive_iso_to_epoch "$b_r5") && [ "$r" -gt "$now" ]; then
    t=0; [ "$r" -gt "$v_free" ] && v_free=$r
  fi
  return $t
}
# hive_tm_heard <handle>: epoch of the newest message of any type from the account: a peer from the inbox, this account from its own
# last-sent marker (the inbox never holds our own lines, and a lagging listener must not demote a live holder). 0 when none.
# Handles compare case-insensitively with any CR stripped.
hive_tm_heard() {
  local s=""
  if [ "$1" = "$HIVE_ACCOUNT" ]; then
    { read -r s; } 2>/dev/null < "$HIVE_STATE/.msg-last-sent"; s=${s//$'\r'/}; s=${s// /}
    case $s in ''|*[!0-9]*) s=0;; esac; echo "$s"
  else awk -F'|' -v p="$1" '{ h = $2; gsub(/\r/, "", h) } tolower(h) == tolower(p) && $1 + 0 > m { m = $1 + 0 } END { print int(m) }' "$HIVE_INBOX" 2>/dev/null || echo 0; fi
}
# ---- who holds the triagemaster role (issue #185) -------------------------------------------------------------------
# hive_tm_tick_of <handle>: epoch of the account's newest tick: the hub's record (peer-ticks.txt, written by hive-voice.mjs in
# this machine's clock) or a channel TICK (the inbox; this account's own from .msg-last-tick), whichever is newer. 0 when none.
# This account's local tm-tick file is NOT read: it counts only once it reached the hub or the channel, as peers see it.
hive_tm_tick_of() {
  local a=0 b=0
  a=$(awk -v h="$1" '$1 !~ /^#/ && tolower($1) == tolower(h) && $2 + 0 > m { m = $2 + 0 } END { print int(m) }' "$HIVE_STATE/peer-ticks.txt" 2>/dev/null)
  if [ "$1" = "$HIVE_ACCOUNT" ]; then { read -r b; } 2>/dev/null < "$HIVE_STATE/.msg-last-tick"; b=${b//[!0-9]/}
  else b=$(awk -F'|' -v h="$1" '$3 == "TICK" && tolower($2) == tolower(h) && $1 + 0 > m { m = $1 + 0 } END { print int(m) }' "$HIVE_INBOX" 2>/dev/null); fi
  a=${a:-0}; b=${b:-0}; [ "$a" -ge "$b" ] && echo "$a" || echo "$b"
}
# hive_tm_relay_fresh: 0 while hive-voice.mjs keeps peer-ticks.txt under TM_RELAY_FRESH_SECS old (the hub relays every ~30 s)
hive_tm_relay_fresh() { [ -f "$HIVE_STATE/peer-ticks.txt" ] && [ "$(hive_file_age "$HIVE_STATE/peer-ticks.txt")" -lt "$TM_RELAY_FRESH_SECS" ]; }
# hive_tm_hub_verdict: prints the hub's triagemaster for this repo (hub-tm.txt) while it is under TM_RELAY_FRESH_SECS old; else exit 1
hive_tm_hub_verdict() {
  local h=""; [ -f "$HIVE_STATE/hub-tm.txt" ] || return 1
  [ "$(hive_file_age "$HIVE_STATE/hub-tm.txt")" -lt "$TM_RELAY_FRESH_SECS" ] || return 1
  { read -r h; } < "$HIVE_STATE/hub-tm.txt"; h=${h//[[:space:]]/}
  case $h in ''|-|*[!A-Za-z0-9_.-]*) return 1;; esac
  echo "$h"
}
# hive_tm_takeover: "<handle> <expiry> <taken at>" of the newest unexpired #hive failover (hive-failover.sh takeover): TM "<h> until
# failover <expiry>" in the inbox, or this account's own takeover file ("<h> <expiry> <taken at>"), ordered by when it was taken.
# An expired or superseded local file is removed, so a stale file never outvotes a later takeover. Exit 1 when none is live.
hive_tm_takeover() {
  local fo fo_at fo_who fo_exp fo_src now; now=$(date +%s)
  fo=$( { awk -F'|' '$3=="TM" && $4 ~ /^[^ ]+ until failover [0-9]+/ {split($4, w, " "); print int($1), w[1], w[4], "inbox"}' "$HIVE_INBOX" 2>/dev/null
          [ -f "$HIVE_STATE/takeover" ] && awk '{print ($3 ? $3 : 0), $1, $2, "local"}' "$HIVE_STATE/takeover"; } | sort -n | tail -n 1)
  [ -n "$fo" ] || return 1
  read -r fo_at fo_who fo_exp fo_src <<EOT
$fo
EOT
  if [ "$fo_src" = inbox ] || [ "$fo_exp" -le "$now" ]; then rm -f "$HIVE_STATE/takeover"; fi
  [ "$fo_exp" -gt "$now" ] || return 1
  echo "$fo_who $fo_exp $fo_at"
}
# hive_tm_stop <handle>: 0 when the account is at its 5h or weekly stop (hive_beacon, then hive_dev_throttled: the same stops as
# taking tickets); v_free = when it lifts (-1 unknown). 1 when it is at none (v_free=0).
hive_tm_stop() {
  hive_beacon "$1"
  if hive_dev_throttled "$1"; then [ "${v_free:-0}" -gt 0 ] || v_free=-1; return 0; fi
  v_free=0; return 1
}
# hive_tm_facts [except]: (TM_INCUMBENT, when set, adds the incumbent fact, #214) the facts hive-tm-liveness.sh decides on, one per line: now, the live takeover, then one "acct" line per
# account that is in, queue order (hive_queue): heard (hive_tm_heard), tick (hive_tm_tick_of), stop (hive_tm_stop). An account
# named in [except] is left out (hive-succession.sh's partition rule asks "who would hold it without me?"). An account's last
# field is its beacon's repo_access (#242; 1 when it carries none). Throttling is not a
# fact here: a throttled machine (#179) stops ticking (hive-tm-tick.sh), and the hub cannot see a peer's throttle either.
hive_tm_facts() {
  local h hd tk to; echo "now $(date +%s)"
  [ -n "${TM_INCUMBENT:-}" ] && echo "incumbent $TM_INCUMBENT"
  to=$(hive_tm_takeover) && { set -- "${1:-}" $to; echo "takeover $2 $4 $3"; }
  for h in $(hive_queue); do
    [ "$h" = "${1:-}" ] && continue
    hd=$(hive_tm_heard "$h"); tk=$(hive_tm_tick_of "$h")
    hive_tm_stop "$h"
    echo "acct $h ${hd/#0/-} ${tk/#0/-} $v_free 0 ${b_access:-1}"   # b_access (#242): 0 = its beacon says no repo access; no fact = 1
  done
}
# hive_tm_eval [except]: runs the one rule; sets tm_holder (empty for none) and tm_reason (takeover|leased|eligible|soonest-free|queue-head|none)
hive_tm_eval() {
  local v; v=$(hive_tm_facts "${1:-}" | bash "$HIVE_DIR/hive-tm-liveness.sh")
  tm_holder=${v%% *}; tm_reason=${v#* }; [ "$tm_holder" = - ] && tm_holder=""
  return 0
}
# hive_viable <handle>: the account is ELIGIBLE for the role (hive.md "TM liveness"): heard (message or tick) within TM_HEARD_SECS
# and not at its own 5h or weekly stop and its beacon does not say repo_access=0 (#242; no field = viable). Sets v_free like hive_tm_stop (0 = no stop). The role itself also needs a lease (hive_tm_eval).
hive_viable() {
  local hd tk now; now=$(date +%s)
  hive_tm_stop "$1" && return 1
  [ "$b_access" = 0 ] && return 1   # (#242) its beacon says it cannot read the studio repo or push to a stacked repo
  hd=$(hive_tm_heard "$1"); tk=$(hive_tm_tick_of "$1"); [ "$tk" -gt "$hd" ] && hd=$tk
  [ "$hd" -gt 0 ] && [ $(( now - hd )) -le "$TM_HEARD_SECS" ]
}

# ---- in/out and the triagemaster queue (the hub's studio hive/accounts-active.conf, issue #58) ------------
# The file: "#" comment lines, then one "<handle>=on|off" line per account. In (on, or not listed): the account works on its
# own. Out (off): it finishes or hands back what it holds, starts nothing new and gets no work. The line order is the
# triagemaster queue. It governs once STUDIO_REPO is set and the cache holds a non-empty copy (hive_studio_on; the studio
# answering 404 caches it empty). Without it nothing changes: SUCCESSION_RANK orders the role, and the local at-mode file
# (hive-at-mode.sh AT|MT) is still the MT switch.
hive_studio_on() { [ -n "$STUDIO_REPO" ] && [ -s "$HIVE_STUDIO_CACHE/accounts-active.conf" ]; }
# hive_studio_read: sets s_listed (the listed handles in file order, each once) and s_out (" <h> <h> ", the ones that are
# off; a handle listed twice takes its last value, as the hub's parseActive does). No forks: hive-env.sh is sourced constantly.
hive_studio_read() {
  local l k; s_listed=""; s_out=" "
  while IFS= read -r l || [ -n "$l" ]; do
    l=${l%%#*}; l=${l//[[:space:]]/}
    case $l in *=on|*=off) ;; *) continue;; esac
    k=${l%=*}
    case $k in ''|*[!A-Za-z0-9_.-]*) continue;; esac
    case " $s_listed " in *" $k "*) ;; *) s_listed="${s_listed:+$s_listed }$k";; esac
    s_out=${s_out// $k / }
    case $l in *=off) s_out="$s_out$k ";; esac
  done < "$HIVE_STUDIO_CACHE/accounts-active.conf"
  return 0
}
# hive_is_out [handle]: 0 when the studio switched the account (default this one) out. Always 1 without a studio file.
hive_is_out() {
  hive_studio_on || return 1
  hive_studio_read
  case $s_out in *" ${1:-$HIVE_ACCOUNT} "*) return 0;; esac
  return 1
}
# hive_mt: 0 when this account does no autonomous work (MT): switched out in the studio; without a studio file, when the
# local at-mode file says MT (the pre-studio switch, kept for games without a studio).
hive_mt() {
  if hive_studio_on; then hive_is_out; return; fi
  local m=""; [ -f "$HIVE_ACCT_STATE/at-mode" ] && read -r m < "$HIVE_ACCT_STATE/at-mode"
  [ "${m%$'\r'}" = MT ]
}
# hive_queue: the triagemaster queue, one handle per line, best first. With a studio file: its listed accounts that are in
# and have an account conf here, in file order, then the accounts it does not list, by SUCCESSION_RANK. Else every
# account by SUCCESSION_RANK (no rank counts as 9).
hive_queue() {
  local h r ranked
  ranked=$(for h in $(hive_handles); do r=$(hive_rank_of "$h"); echo "${r:-9} $h"; done | sort -n | awk '{print $2}')
  hive_studio_on || { [ -n "$ranked" ] && echo "$ranked"; return 0; }
  hive_studio_read
  for h in $s_listed; do
    case $h in _*|example-*) continue;; esac
    hive_acct_path "$h"; [ -f "$acct_path" ] || continue
    case $s_out in *" $h "*) continue;; esac
    echo "$h"
  done
  for h in $ranked; do case " $s_listed " in *" $h "*) ;; *) echo "$h";; esac; done
  return 0
}
# hive_queue_top: who holds the role before succession has run: the top of the studio queue, else SUCCESSION_RANK=1
hive_queue_top() { if hive_studio_on; then hive_queue | head -n 1; else hive_rank1; fi; }

# this account's own limits and the studio settings: the hub's values replace the conf's
case ${AUTO_FILE:-0} in 1) ;; *) AUTO_FILE=0;; esac
FIVE_H_STOP_USED_CONF=$FIVE_H_STOP_USED MIN_WEEKLY_REMAINING_FOR_TICKETS_CONF=$MIN_WEEKLY_REMAINING_FOR_TICKETS AUTO_FILE_CONF=$AUTO_FILE
hive_limits "$HIVE_ACCOUNT"; FIVE_H_STOP_USED=$l_5h MIN_WEEKLY_REMAINING_FOR_TICKETS=$l_wmin AUTO_FILE=$l_auto
[ -n "$l_max" ] && MAX_WORKERS=$l_max
hive_studio_settings

# ---- budget, pace ----------------------------------------------------------------------------------------
hive_weekly_used()  { jq -r '.rate_limits.seven_day.used_percentage // 0 | floor' "$HIVE_ACCT_STATE/usage-snapshot.json" 2>/dev/null || echo 0; }
hive_weekly_reset() { jq -r '.rate_limits.seven_day.resets_at // 0 | floor' "$HIVE_ACCT_STATE/usage-snapshot.json" 2>/dev/null || echo 0; }
# hive_budget_ok: 0 when this account may start work: under its own weekly stop (the hub's, MIN_WEEKLY_REMAINING_FOR_TICKETS)
# or inside the last RESET_GRACE_HOURS before the weekly reset, and never at 100% before the reset (hive_weekly_stopped)
hive_budget_ok() { ! hive_weekly_stopped "$(hive_weekly_used)" "$(hive_weekly_reset)" "$MIN_WEEKLY_REMAINING_FOR_TICKETS"; }
# hive_live_agents: issue numbers (one per line, deduped) of this checkout's worktrees on an issue branch (issue-N or
# <type>/N-) whose issue is still open and that something wrote to in the last 30 min. Idle leftovers don't count.
hive_live_agents() {   # optional $1: the open issue numbers (space separated) when the caller already has them
  # No awk/sed/head/tr/sort in the common case (issue #338): gh and git are the only spawns when no issue worktree exists.
  local open res="" k w _ b wt i gd re1='.*issue-([0-9]+)' re2='^[a-z]+/([0-9]+)-'
  if [ -n "${1:-}" ]; then open=$1; else open=$(gh issue list -R "$REPO" --state open -L 300 --json number -q '.[].number' 2>/dev/null); open=${open//$'\n'/ }; fi
  open=" $open "
  while read -r k w _; do
    case $k in
      worktree) wt=$w; continue;;
      branch) b=${w#refs/heads/};;
      *) continue;;
    esac
    i=""; if [[ $b =~ $re1 ]]; then i=${BASH_REMATCH[1]}; elif [[ $b =~ $re2 ]]; then i=${BASH_REMATCH[1]}; fi
    [ -n "$i" ] || continue
    case "$open" in *" $i "*) ;; *) continue;; esac
    gd=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null)
    { [ -n "$(find "$gd/index" "$gd/HEAD" -mmin -30 2>/dev/null)" ] ||
      [ -n "$(find "$wt" -path "$wt/.git" -prune -o -path "$wt/node_modules" -prune -o -type f -mmin -30 -print 2>/dev/null | head -1)" ]; } && res="$res$i"$'\n'
  done < <(git -C "$ROOT" worktree list --porcelain 2>/dev/null)
  case $res in
    '') ;;
    *$'\n'*$'\n'*) printf '%s' "$res" | sort -un;;   # more than one: dedupe and order numerically
    *) printf '%s' "$res";;
  esac
  return 0
}
hive_five_h_used() { jq -r '.rate_limits.five_hour.used_percentage // 0 | floor' "$HIVE_ACCT_STATE/usage-snapshot.json" 2>/dev/null || echo 0; }
hive_five_h_reset() { jq -r '.rate_limits.five_hour.resets_at // 0 | floor' "$HIVE_ACCT_STATE/usage-snapshot.json" 2>/dev/null || echo 0; }
# hive_pace_now: sets p_state (AHEAD | ON_PACE | BEHIND | BURN | UNKNOWN, hive-pace.sh state), p_max (the effective max workers,
# hive-pace.sh max) and p_floor (the capacity of the floor of one: 1 when no hard stop or throttle applies, whether or not work is
# ready, so the triagemaster still sees idle slots and files tickets; hive-pace.sh floor adds the ready-work test) from the pace governor, loaded as a library in a subshell (no second bash). Anything unreadable:
# UNKNOWN (never ON_PACE: issue #184).
hive_pace_now() {
  local o; o=$( HIVE_PACE_LIB=1; . "$HIVE_DIR/hive-pace.sh" >/dev/null 2>&1 && compute >/dev/null 2>&1 && floor_calc 1 >/dev/null 2>&1 && echo "$state $eff_max $floor" )
  p_state=${o%% *}; o=${o#* }; p_max=${o%% *}; p_floor=${o#* }
  case $p_state in AHEAD|ON_PACE|BEHIND|BURN|UNKNOWN) ;; *) p_state=UNKNOWN;; esac
  case $p_max in ''|*[!0-9]*) p_max=$MAX_WORKERS;; esac
  case $p_floor in 0|1) ;; *) p_floor=0;; esac
}
# hive_usage_stale: 0 when this account's usage-snapshot.json exists but is older than USAGE_STALE_HOURS (hive.conf, default 6),
# so budget gates would decide on stale numbers. A missing snapshot is not stale (fresh installs, no usage source yet).
# hive-keepalive.sh refreshes it every USAGE_REFRESH_MINUTES (default 15) via hive-usage.sh.
: "${USAGE_STALE_HOURS:=6}" "${USAGE_REFRESH_MINUTES:=15}"
: "${PASS_MAX_SECONDS:=7200}" "${PASS_CHECK_SECONDS:=60}"
# Headless claude -p passes (hive-at-headless.sh) end at PASS_MAX_SECONDS (hive.conf, default 7200 = 2h), or when the
# fingerprint of hive.md plus the session prompt as installed in this repo changes after a pull, so a pass never runs for
# hours on stale rules (issue #124: an 11h TM pass missed rule changes). hive_pass_fingerprint is a zero-token cksum.
hive_pass_fingerprint() { cat "$ROOT/docs/agents/hive.md" "$HIVE_DIR/hive-session-prompt.md" 2>/dev/null | cksum | tr -d '\r'; }
# hive_kill_tree <pid> [signal]: the pid and everything below it (children are collected before any is killed)
hive_tree_pids() {   # sets _kt_list to the pid and all its descendants; fork-free on Cygwin/MSYS: one /proc ppid snapshot (forks are slow on Git Bash, #384); pgrep -P elsewhere
  local snap=" " c p; _kt_list=""; _kt_n=0
  [ -n "${1:-}" ] || return 0
  if [ -e /proc/self/ppid ]; then for c in /proc/[0-9]*; do p=; read -r p 2>/dev/null < "$c/ppid"; snap="$snap${c#/proc/}:${p//[$'\r ']/} "; done; fi
  _kt_collect "$1" "$snap"; return 0
}
# hive_hub_healthy <hub url>: 0 when the hub's /healthz answers 200 within 5 s (hive-succession.sh: hub down vs this runner down). Kept
# here so the Discord-touching scripts stay free of bare curl (tests/discord-post-guard.sh).
hive_hub_healthy() {
  local u=${1:-}; [ -n "$u" ] || return 1
  while [ "${u%/}" != "$u" ]; do u=${u%/}; done
  [ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "$u/healthz" 2>/dev/null)" = 200 ]
}
# hive_screen_stop <name>: stop a screen session AND what runs in it. On macOS screen starts a window's command under `login`, and
# `screen -X quit` leaves that command running (2026-12-01: six automergers the watchdog had "stopped" when the TM role moved kept
# merging on a machine that was no longer triagemaster, and a restart onto new code left the old daemon holding its lock). So the
# window's process tree is collected, TERMed first (their traps release locks), the screen is quit, and whatever is still alive after
# HIVE_SCREEN_STOP_SECS (5) is KILLed. Returns 1 when no such screen runs.
# _hive_own_groups "<pids>" "<pgids>": only the groups whose leader is one of the pids. A process can sit in a group led by something
# outside the tree being stopped (started from a shell, it keeps that shell's group); signalling that group would hit the shell
# and everything else in it (2026-12-01: the live check of hive_orphans_stop killed the shell that planted its probe).
_hive_own_groups() { local g o=""; for g in $2; do case " $1 " in *" $g "*) o="$o $g";; esac; done; echo $o; }
hive_screen_stop() {
  local sps sp pg pgs="" kl="" p i n alive mine
  sps=$(screen -ls 2>/dev/null | sed -n "s/^[[:space:]]*\([0-9][0-9]*\)\.$1[[:space:]].*/\1/p")
  [ -n "$sps" ] || return 1
  n=${HIVE_SCREEN_STOP_SECS:-5}; case $n in ''|*[!0-9]*) n=5;; esac; [ "$n" -ge 1 ] || n=1
  mine=$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')
  # every screen of that name (an orphaned duplicate too): its window's whole tree, and the process groups in it (a supervisor that
  # respawns its child while it handles TERM puts the new child in the same group, which the group signal still reaches)
  for sp in $sps; do
    # only a real screen process: a test stub may list a made-up pid, whose real children must never be signalled
    case $(ps -o comm= -p "$sp" 2>/dev/null) in *[Ss][Cc][Rr][Ee][Ee][Nn]*) ;; *) continue;; esac
    hive_tree_pids "$sp"
    for p in $_kt_list; do
      [ "$p" = "$sp" ] && continue
      kl="$kl $p"
      pg=$(ps -o pgid= -p "$p" 2>/dev/null | tr -d ' ')
      case " $pgs " in *" $pg "*) ;; *) [ -n "$pg" ] && [ "$pg" != "$mine" ] && [ "$pg" != "$sp" ] && pgs="$pgs $pg";; esac
    done
  done
  pgs=$(_hive_own_groups "$kl" "$pgs")
  [ -n "$kl" ] && kill -TERM $kl 2>/dev/null
  for pg in $pgs; do kill -TERM -- "-$pg" 2>/dev/null; done
  for sp in $sps; do screen -S "$sp.$1" -X quit >/dev/null 2>&1; done
  i=0
  while [ "$i" -lt $(( n * 4 )) ]; do
    alive=""; for p in $kl; do kill -0 "$p" 2>/dev/null && alive="$alive $p"; done
    for pg in $pgs; do kill -0 -- "-$pg" 2>/dev/null && alive="$alive -$pg"; done
    [ -n "$alive" ] || break
    sleep 0.25; i=$((i + 1))
  done
  if [ -n "$alive" ]; then for p in $alive; do kill -KILL -- "$p" 2>/dev/null; done; fi
  # still listed (a screen that would not quit): not stopped. Linux screen takes a moment after `quit` to drop the session from
  # the listing (the CI runner read it back still listed), so poll briefly before calling it stuck.
  i=0
  while screen -ls 2>/dev/null | grep -Eq "^[[:space:]]*[0-9]+\.$1[[:space:]]"; do
    [ "$i" -lt 20 ] || return 1
    sleep 0.25; i=$((i + 1))
  done
  return 0
}
# hive_orphans_stop: stops the hive daemons left running outside any screen (2026-12-01). A screen that died, or one quit with the old
# bare `screen -X quit` (before hive_screen_stop), left its window's command reparented to pid 1 (macOS: the `login -pflq` screen ran
# it under): two automergers per repo, a supervisor holding its pid lock so every restart the watchdog made (also onto new hive code)
# exited at once, every minute, and the beacon stopped. A leftover is a process of this user whose parent is pid 1 (or one of
# HIVE_ORPHAN_PPIDS, tests), whose command names a hive daemon (HIVE_ORPHAN_PAT), and which is not itself a screen: the watchdog starts
# every daemon in a screen, so nothing owns that one. Its tree and process groups are TERMed, KILLed after HIVE_SCREEN_STOP_SECS.
# Prints one line per leftover (pid and command). A no-op without screen: there hive-join.sh nohups the supervisors on purpose.
HIVE_ORPHAN_PAT_DEFAULT='hive-supervise\.sh|hive-automerge-stack\.sh|hive-automerge\.sh|hive-msg\.sh|hive-voice\.mjs|hive-beacon\.sh|hive-at-headless\.sh'
hive_orphans_stop() {
  command -v screen >/dev/null 2>&1 || return 0
  local pat=${HIVE_ORPHAN_PAT:-$HIVE_ORPHAN_PAT_DEFAULT} parents=" ${HIVE_ORPHAN_PPIDS:-1} " me roots="" kl="" pgs="" mine u pid ppid cmd p pg r n i alive
  me=$(id -u); mine=$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')
  while read -r u pid ppid cmd; do
    [ "$u" = "$me" ] || continue
    case $parents in *" $ppid "*) ;; *) continue;; esac
    case $cmd in SCREEN*|screen*|*/screen\ *) continue;; esac
    printf '%s\n' "$cmd" | grep -Eq "$pat" || continue
    roots="$roots $pid"; echo "$pid ${cmd:0:160}"
  done <<EOF
$(ps -axo uid=,pid=,ppid=,command= 2>/dev/null)
EOF
  [ -n "$roots" ] || return 0
  n=${HIVE_SCREEN_STOP_SECS:-5}; case $n in ''|*[!0-9]*) n=5;; esac; [ "$n" -ge 1 ] || n=1
  for r in $roots; do
    hive_tree_pids "$r"
    for p in $_kt_list; do
      kl="$kl $p"; pg=$(ps -o pgid= -p "$p" 2>/dev/null | tr -d ' ')
      case " $pgs " in *" $pg "*) ;; *) [ -n "$pg" ] && [ "$pg" != "$mine" ] && [ "$pg" != 0 ] && [ "$pg" != 1 ] && pgs="$pgs $pg";; esac
    done
  done
  pgs=$(_hive_own_groups "$kl" "$pgs")
  kill -TERM $kl 2>/dev/null
  for pg in $pgs; do kill -TERM -- "-$pg" 2>/dev/null; done
  i=0
  while [ "$i" -lt $(( n * 4 )) ]; do
    alive=""; for p in $kl; do kill -0 "$p" 2>/dev/null && alive="$alive $p"; done
    for pg in $pgs; do kill -0 -- "-$pg" 2>/dev/null && alive="$alive -$pg"; done
    [ -n "$alive" ] || break
    sleep 0.25; i=$((i + 1))
  done
  if [ -n "$alive" ]; then for p in $alive; do kill -KILL -- "$p" 2>/dev/null; done; fi
  return 0
}
hive_kill_tree() { hive_tree_pids "${1:-}"; [ -n "$_kt_list" ] && kill -"${2:-TERM}" $_kt_list 2>/dev/null; return 0; }
# _kt_collect is depth-capped (#176): bash 3.2 has no FUNCNEST, and a process chain 100+ deep overflowed the 8 MB stack. _kt_n
# counts the pids collected; past _KT_MAX the walk stops (a runaway chain is cut, the first _KT_MAX pids are still killed).
_KT_MAX=${_KT_MAX:-200}
_kt_collect() { local e k; [ "${_kt_n:-0}" -lt "$_KT_MAX" ] || return 0; _kt_n=$(( ${_kt_n:-0} + 1 )); _kt_list="$_kt_list $1"
  if [ -e /proc/self/ppid ]; then for e in $2; do [ "${e#*:}" = "$1" ] && _kt_collect "${e%:*}" "$2"; done
  else for k in $(pgrep -P "$1" 2>/dev/null); do _kt_collect "$k" "$2"; done; fi; return 0; }
hive_usage_stale() {
  local m; m=$(hive_mtime "$HIVE_ACCT_STATE/usage-snapshot.json") || return 1
  [ $(( $(date +%s) - m )) -gt $(( USAGE_STALE_HOURS * 3600 )) ]
}
# hive_worker_target: how many workers this account may run now. 0 while it is switched out in the hub (hive_is_out), at its
# weekly stop (hive_budget_ok), or at its 5h stop (FIVE_H_STOP_USED) with the window open (an unknown reset counts as open).
# While the pace governor says AHEAD or UNKNOWN, or the usage snapshot is over USAGE_STALE_HOURS old, the target is the floor of
# one (1 while no hard stop or throttle applies; whether work is ready is the session's test, hive-pace.sh need; issue #184); otherwise the effective max workers (hive-pace.sh max). Start workers only while running < target; never above it.
hive_worker_target() {
  hive_is_out && { echo 0; return; }   # out: start nothing; running work finishes or is handed back
  local stale=0
  if hive_usage_stale; then
    echo "hive: usage snapshot is over ${USAGE_STALE_HOURS}h old; pace unknown, running at most one worker until it refreshes (hive-usage.sh)" >&2; stale=1
  fi
  hive_budget_ok || { echo 0; return; }
  local f r; f=$(hive_five_h_used); r=$(hive_five_h_reset)
  if [ "$f" -ge "$FIVE_H_STOP_USED" ] && { [ "$r" -le 0 ] || [ "$r" -gt "$(date +%s)" ]; }; then echo 0; return; fi
  hive_pace_now
  if [ "$stale" = 1 ]; then echo "$p_floor"
  elif [ "$p_state" = AHEAD ] || [ "$p_state" = UNKNOWN ]; then echo "$p_floor"
  else echo "$p_max"; fi
}
# 0 inside an account's quiet hours (QUIET_START..QUIET_END in its TZ), when the hive pings that person only about critical and high work. Work is
# unaffected. Optional $1: another account's handle (its conf's TZ and hours; NIGHT_* in a pre-pace conf); default this account.
hive_quiet() {
  local tz=${TZ:-} qs=$QUIET_START qe=$QUIET_END h
  if [ -n "${1:-}" ] && [ "$1" != "$HIVE_ACCOUNT" ]; then
    tz=$(hive_conf_of "$1" TZ); tz=${tz:-${TZ:-}}
    qs=$(hive_conf_of "$1" QUIET_START); qs=${qs:-$(hive_conf_of "$1" NIGHT_START)}; qs=${qs:-20}
    qe=$(hive_conf_of "$1" QUIET_END); qe=${qe:-$(hive_conf_of "$1" NIGHT_END)}; qe=${qe:-9}
  fi
  h=$(TZ=$tz date +%H); h=$((10#$h))
  if [ "$qs" -gt "$qe" ]; then [ "$h" -ge "$qs" ] || [ "$h" -lt "$qe" ]
  else [ "$h" -ge "$qs" ] && [ "$h" -lt "$qe" ]; fi
}

# ---- repo helpers ---------------------------------------------------------------------------------------
hive_merge_flag() { case $MERGE_METHOD in squash) echo --squash;; rebase) echo --rebase;; *) echo --merge;; esac; }
# Run BOOT_CHECK_CMD in a throwaway clone of the current checkout's committed HEAD. Returns its exit status; 0 if unset.
hive_fresh_clone_check() {
  [ -n "${BOOT_CHECK_CMD:-}" ] || return 0
  local d rc; d=$(mktemp -d "${TMPDIR:-/tmp}/hive-fresh.XXXXXX") || return 1
  git clone -q "$PWD" "$d/clone" || { rm -rf "$d"; return 1; }
  ( cd "$d/clone" && FRESH_CLONE="$d/clone" bash -c "$BOOT_CHECK_CMD" ); rc=$?
  rm -rf "$d"; return $rc
}
hive_run_tests() { [ -n "${TEST_CMD:-}" ] || return 0; bash -c "$TEST_CMD"; }
# hive_branch_issue <branch>: the ticket a branch names at its start, `issue-<n>-` or `<type>/issue-<n>-` or `<type>/<n>-`
# ("" when none). `fix/issue-12-from-issue-9` gives 12; `chore/tissue-5-x` gives nothing.
hive_branch_issue() { printf '%s' "$1" | sed -nE 's#^([a-z]+/)?issue-([0-9]+)-.*#\2#p; s#^[a-z]+/([0-9]+)-.*#\1#p' | head -1; }
# hive_pr_conflict_risk <slug> <pr> [ticket]: is the PR conflict-risk (rule 6)? 0 yes, 1 no, 2 unknown (a GitHub read
# failed; callers treat it as "not for a non-triagemaster to merge"). Rule 6 labels the ticket, not the PR, so this reads
# the PR's own labels and those of the issues it closes (one GraphQL call), then the ticket its head branch names and the
# optional [ticket]. Pickfight #1287: a PR merged unchecked because only its ticket had the label.
hive_pr_conflict_risk() {
  local out branch n labels
  out=$(gh api graphql -F owner="${1%%/*}" -F name="${1#*/}" -F n="$2" -f query='query($owner:String!,$name:String!,$n:Int!){repository(owner:$owner,name:$name){pullRequest(number:$n){headRefName labels(first:50){nodes{name}} closingIssuesReferences(first:20){nodes{labels(first:50){nodes{name}}}}}}}' \
    --jq '.data.repository.pullRequest | (([.labels.nodes[].name] + [.closingIssuesReferences.nodes[].labels.nodes[].name]) | index("conflict-risk") != null | tostring) + " " + .headRefName' 2>/dev/null) || return 2
  case $out in true\ *) return 0;; false\ *) ;; *) return 2;; esac
  branch=${out#* }
  for n in $(printf '%s\n%s\n' "${3:-}" "$(hive_branch_issue "$branch")" | grep -E '^[0-9]+$' | sort -u); do
    labels=$(gh issue view "$n" -R "$1" --json labels -q '.labels[].name' 2>/dev/null) || return 2
    printf '%s\n' "$labels" | grep -qx conflict-risk && return 0
  done
  return 1
}
# hive_merge_gated <slug> <pr> [ticket]: 0 when this account must not merge the PR (conflict-risk, or unknown, and not
# the triagemaster). Private mode has no labels, so never gated.
hive_merge_gated() { [ "$PRIVATE" != 1 ] || return 1; hive_is_triagemaster && return 1; hive_pr_conflict_risk "$@"; [ $? != 1 ]; }
# hive_review_pass_ok <slug> <pr> [ticket]: rule 12 provenance. On a conflict-risk PR a review-passed label added by the
# PR's own author does not count; only the label's latest adder differing from the author does. 0 = counts, 1 = does not.
# Only the triagemaster gets past hive_merge_gated on a conflict-risk PR, so any other account (and private mode, which
# has no labels) returns 0 at once; the one events call is made only for a triagemaster PR that is conflict-risk.
# Exception (grill R2 Q6, #118): a PR authored by the current triagemaster's own account (author == HIVE_ACCOUNT) may be
# passed by the TM's own reviewer subagent, provided a PR comment whose first line is HIVE_REVIEW_MARKER carries the findings.
HIVE_REVIEW_MARKER='[HIVE-REVIEW]'
hive_review_pass_ok() {
  [ "$PRIVATE" != 1 ] && [ "${REQUIRE_REVIEW_PASS:-1}" = 1 ] || return 0
  hive_is_triagemaster || return 0
  hive_pr_conflict_risk "$@"; case $? in 1) return 0;; esac
  local author by
  author=$(gh pr view "$2" -R "$1" --json author -q .author.login 2>/dev/null)
  by=$(gh api "repos/$1/issues/$2/events" --paginate --jq '.[] | select(.event == "labeled" and .label.name == "review-passed") | .actor.login' 2>/dev/null | tail -1)
  [ -n "$author" ] && [ -n "$by" ] || return 1
  [ "$by" != "$author" ] || { [ "$author" = "${HIVE_ACCOUNT:-}" ] && hive_review_findings_posted "$1" "$2"; }
}
# hive_review_fresh <slug> <pr> <head-sha>: rule 12, the review covers the head being merged. 0 only when the latest
# review-passed label event is not older than the head commit's committer date (the TM order path's rule, hive-tm-state.sh
# `order merge`). Fails closed: either read failing or coming back empty is 1. Private mode (local marker) and
# REQUIRE_REVIEW_PASS=0 have nothing to compare. A push after the review makes the head newer, so it needs a fresh review.
hive_review_fresh() {
  [ "$PRIVATE" != 1 ] && [ "${REQUIRE_REVIEW_PASS:-1}" = 1 ] || return 0
  local cd_ lab
  cd_=$(gh api "repos/$1/commits/$3" --jq .commit.committer.date 2>/dev/null)
  lab=$(gh api "repos/$1/issues/$2/events" --paginate --jq '.[] | select(.event == "labeled" and .label.name == "review-passed") | .created_at' 2>/dev/null | tail -n 1)
  [ -n "$cd_" ] && [ -n "$lab" ] || return 1
  [[ $lab > $cd_ || $lab == "$cd_" ]]
}
# hive_pr_gate <slug> <pr> [ticket]: the one merge gate of hive-automerge.sh and hive-automerge-stack.sh. 0 = merge it.
# Otherwise 1 with HIVE_GATE_KIND (skip | held) and HIVE_GATE_WHY set. On success HIVE_GATE_SHA is the head the gates
# judged: pass it to hive_merge_pr. Every read fails closed (an error, an empty answer or an unreadable list is a skip,
# never a pass). Gates, in order: open and mergeable; review-blocked; review-passed and fresh for the head (rule 12);
# conflict-risk of the PR or its ticket (rule 6) and review-pass provenance; hive files edited without hive-install
# (held; not in private mode); CI (an empty check list passes only with REQUIRE_CI=0). Labels come from the one PR read
# (private mode keeps its local markers).
hive_pr_gate() {
  local pj files states
  HIVE_GATE_SHA=; HIVE_GATE_KIND=skip; HIVE_GATE_WHY=
  pj=$(gh pr view "$2" -R "$1" --json state,isDraft,headRefOid,mergeable,labels,statusCheckRollup 2>/dev/null) \
    && printf '%s' "$pj" | jq -e 'type == "object" and (.headRefOid | type == "string" and length > 0) and has("labels")' >/dev/null 2>&1 \
    || { HIVE_GATE_WHY="cannot read the PR"; return 1; }
  printf '%s' "$pj" | jq -e '.state == "OPEN" and (.isDraft | not) and .mergeable == "MERGEABLE"' >/dev/null || { HIVE_GATE_WHY="not open, ready and mergeable"; return 1; }
  HIVE_GATE_SHA=$(printf '%s' "$pj" | jq -r .headRefOid)
  if [ "$PRIVATE" = 1 ]; then
    if hive_review_blocked "$1" "$2"; then HIVE_GATE_WHY="review-blocked"; return 1; fi
  else
    printf '%s' "$pj" | jq -e '[.labels[].name] | index("review-blocked") == null' >/dev/null || { HIVE_GATE_WHY="review-blocked"; return 1; }
    [ "${REQUIRE_REVIEW_PASS:-1}" != 1 ] || printf '%s' "$pj" | jq -e '[.labels[].name] | index("review-passed") != null' >/dev/null || { HIVE_GATE_WHY="no review-passed"; return 1; }
  fi
  if [ "$PRIVATE" = 1 ] && ! hive_review_passed "$1" "$2"; then HIVE_GATE_WHY="no review-passed"; return 1; fi
  if ! hive_review_fresh "$1" "$2" "$HIVE_GATE_SHA"; then HIVE_GATE_WHY="review-passed does not cover head ${HIVE_GATE_SHA:0:8} (pushed after review, or unreadable)"; return 1; fi
  if hive_merge_gated "$1" "$2" ${3:+"$3"}; then HIVE_GATE_WHY="conflict-risk: the triagemaster merges it"; return 1; fi
  if ! hive_review_pass_ok "$1" "$2" ${3:+"$3"}; then HIVE_GATE_WHY="review-passed has no valid provenance"; return 1; fi
  if [ "$PRIVATE" != 1 ] && ! printf '%s' "$pj" | jq -e '[.labels[].name] | index("hive-install") != null' >/dev/null; then
    files=$(gh api "repos/$1/pulls/$2/files" --paginate --jq '.[].filename' 2>/dev/null) && [ -n "$files" ] || { HIVE_GATE_WHY="cannot read the PR's files"; return 1; }
    if printf '%s\n' "$files" | grep -Ev '^tools/agents/accounts/' | grep -Eq '^(tools/agents/|docs/agents/(hive|hive-debrief|discord)\.md$)'; then
      HIVE_GATE_KIND=held; HIVE_GATE_WHY="edits hive files (make the change in claude-hive and re-install)"; return 1
    fi
  fi
  states=$(printf '%s' "$pj" | jq -r '.statusCheckRollup[]? | (.conclusion // .state // "") | if . == "" then "none" else . end')
  if [ -z "$states" ]; then [ "${REQUIRE_CI:-1}" = 0 ] || { HIVE_GATE_WHY="no CI checks"; return 1; }
  elif printf '%s\n' "$states" | grep -qv '^\(SUCCESS\|SKIPPED\|NEUTRAL\)$'; then HIVE_GATE_WHY="CI not green"; return 1; fi
  return 0
}
# hive_merge_pr <slug> <pr>: merge the head hive_pr_gate judged; GitHub refuses it when a push landed since.
hive_merge_pr() {
  [ -n "${HIVE_GATE_SHA:-}" ] || return 1
  gh pr merge "$2" -R "$1" "$(hive_merge_flag)" --match-head-commit "$HIVE_GATE_SHA" --delete-branch >/dev/null 2>&1
}
# hive_review_findings_posted <slug> <pr>: 0 when the PR has a comment whose first line is HIVE_REVIEW_MARKER (the audit trail).
hive_review_findings_posted() {
  local n
  n=$(gh api "repos/$1/issues/$2/comments" --paginate --arg m "$HIVE_REVIEW_MARKER" --jq '.[] | select((.body | split("\n")[0] | rtrimstr("\r")) == $m) | .id' 2>/dev/null | grep -c .)
  [ "${n:-0}" -gt 0 ]
}
# hive_screen <kind>: this repo's screen session name for a watcher, hive-<kind>-<repo>-<account>. The repo is in the
# name so one machine can run several games' hives side by side (a bare hive-<kind>-<account> was one game's only).
hive_screen() { printf 'hive-%s-%s-%s' "$1" "${HIVE_SLUG#*__}" "$HIVE_ACCOUNT"; }
hive_run_install() { [ -n "${INSTALL_CMD:-}" ] && ( cd "$ROOT" && bash -c "$INSTALL_CMD" ); return 0; }
# Append one tagged line to the outbox the main terminal watches: hive_outbox FIRE "text"
hive_outbox() { printf '[%s] %s\n' "$1" "$2" >> "$HIVE_OUTBOX"; }

# ---- the private channel: usage beacons, heartbeats, claude_at (hive-msg.sh fills $HIVE_STATE/msg-inbox.log) ----------------
# Inbox lines are "epoch|from|TYPE|rest". A USAGE line's rest is "<5h>% <7d>% <7d reset ISO> r5=<5h reset ISO> agents=<n>
# at=<snapshot ISO> [claude_at=<ISO>]" (hive-beacon.sh sends it). Nothing here touches GitHub.
HIVE_INBOX=$HIVE_STATE/msg-inbox.log
# A peer is live while any channel message from it (any type: HELLO goes out only after an hour with no other send, USAGE
# only on change or hourly) is under HIVE_PEER_LIVE_SECS old. hive-msg.sh heartbeat wakes peer-silent only after 2 h.
: "${HIVE_PEER_LIVE_SECS:=5400}"
# hive_peer_heard <handle>: epoch of the newest inbox line of any type from <handle>; 0 when none.
hive_peer_heard() { awk -F'|' -v p="$1" '$2 == p && $1 + 0 > m { m = $1 + 0 } END { print int(m) }' "$HIVE_INBOX" 2>/dev/null || echo 0; }
# hive_timeout <secs> <cmd...>: runs a command (an executable path or name, not a shell function) with a time limit; exit 124 when it
# was killed. timeout, then gtimeout, else a bash fallback (macOS ships neither): the command runs in the background, a watcher kills
# it and its children after <secs>. The watcher's output goes to /dev/null so a $(...) around the call never waits on it. Daemon-path
# gh calls use it (issue #230): a half-open connection after sleep otherwise hangs the beacon tick forever.
# HIVE_TIMEOUT_FALLBACK=1 forces the bash path (tests).
hive_timeout() {
  local s=$1 t p w rc k; shift
  if [ "${HIVE_TIMEOUT_FALLBACK:-0}" != 1 ]; then
    t=$(type -P timeout 2>/dev/null || type -P gtimeout 2>/dev/null)
    if [ -n "$t" ]; then "$t" "$s" "$@"; return $?; fi
  fi
  "$@" & p=$!
  ( sleep "$s"; command -v pkill >/dev/null 2>&1 && pkill -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; : > "${TMPDIR:-/tmp}/.hive-timeout.$p" ) >/dev/null 2>&1 </dev/null & w=$!
  wait "$p" 2>/dev/null; rc=$?
  command -v pkill >/dev/null 2>&1 && pkill -P "$w" 2>/dev/null; kill "$w" 2>/dev/null; wait "$w" 2>/dev/null
  k="${TMPDIR:-/tmp}/.hive-timeout.$p"; if [ -e "$k" ]; then rm -f "$k"; return 124; fi
  return $rc
}
# hive_msg_quota_until: prints the epoch an ntfy 429 backoff ends ($HIVE_STATE/.msg-backoff-until, written by hive-msg.sh
# send) while it is still ahead of now (HIVE_NOW overrides now); else exit 1.
hive_msg_quota_until() {
  local u; u=$(tr -d '\r ' 2>/dev/null < "$HIVE_STATE/.msg-backoff-until")
  case $u in ''|*[!0-9]*) return 1;; esac
  [ "$u" -gt "${HIVE_NOW:-$(date -u +%s)}" ] && echo "$u"
}
# ---- control-panel mode (issue #300) -----------------------------------------------------------------------
# hive_pid_alive <pid>: Git Bash-safe (ps -W lists Windows pids); unknown when neither tool works counts as dead
hive_pid_alive() { [ -n "$1" ] || return 1; kill -0 "$1" 2>/dev/null && return 0
  if ps -W >/dev/null 2>&1; then ps -W 2>/dev/null | awk -v p="$1" '$1==p||$4==p{f=1} END{exit !f}'; else return 1; fi; }
# hive_keepalive_running: this account's keepalive (hive-keepalive.sh, or the PowerShell one on Windows) is alive. Reads the first
# field of $HIVE_STATE/keepalive.pid ("<pid>" or "<pid> <ticks>") and guards against a recycled pid by checking the command line.
hive_keepalive_running() {
  local p cmd w
  [ -f "$HIVE_STATE/keepalive.pid" ] || return 1
  p=$(head -n 1 "$HIVE_STATE/keepalive.pid" 2>/dev/null | tr -d '\r'); p=${p%%[[:space:]]*}
  case $p in ''|*[!0-9]*) return 1;; esac
  hive_pid_alive "$p" || return 1
  cmd=$(ps -p "$p" -o command= 2>/dev/null | head -n 1)
  [ -n "$cmd" ] || cmd=$({ tr '\0' ' ' < "/proc/$p/cmdline"; } 2>/dev/null)   # Git Bash: ps has no -o, but /proc has the script's argv
  if [ -n "$cmd" ]; then case $cmd in *hive-keepalive.sh*) return 0;; *) return 1;; esac; fi
  w=$(ps -W 2>/dev/null | awk -v p="$p" '$1==p||$4==p{print; exit}')
  if [ -n "$w" ]; then case $(printf '%s' "$w" | tr 'A-Z' 'a-z') in *powershell*|*pwsh*) return 0;; *) return 1;; esac; fi
  return 0   # alive but neither ps could name it: trust the pid file
}
# hive_control_panel: an interactive session on a machine whose always-on keepalive session runs. Advisory, not a security boundary.
# hive_in_session_screen: an always-on session started before HIVE_SESSION existed has no env var; it is still the keepalive's
# `screen -dmS hive-<repo>-<account>` child, so a SCREEN ancestor with that session name marks it (no-op where ps -o is missing).
hive_in_session_screen() {
  local p=$$ i c
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d '[:space:]'); case $p in ''|0|1|*[!0-9]*) return 1;; esac
    c=$(ps -o command= -p "$p" 2>/dev/null)
    case $c in *"-dmS hive-"*"-$HIVE_ACCOUNT "*|*"-dmS hive-"*"-$HIVE_ACCOUNT") return 0;; esac
  done; return 1; }
# hive_in_keepalive_claude: the Windows keepalive's headless `claude -p` (pid in $HIVE_STATE/keepalive-claude.pid) is an ancestor of this
# shell. The Bash tool's shell is initialised from the user profile and may not see the keepalive's HIVE_SESSION (issue #307), and Git
# Bash `ps` cannot walk Windows-native parents, so ask Windows for the ancestry. No-op without powershell.exe (Linux/macOS).
hive_in_keepalive_claude() {
  local c start anc
  c=$(head -n 1 "$HIVE_STATE/keepalive-claude.pid" 2>/dev/null | tr -d '\r' | awk '{print $1}')   # "<pid> <ticks>" since #228
  case $c in ''|*[!0-9]*) return 1;; esac
  command -v powershell.exe >/dev/null 2>&1 || return 1
  hive_pid_alive "$c" || return 1
  # guard against a recycled pid: the row must still name claude (unknown when ps -W cannot list it)
  local w; w=$(ps -W 2>/dev/null | awk -v p="$c" '$1==p||$4==p{print; exit}')
  if [ -n "$w" ]; then case $(printf "%s" "$w" | tr "A-Z" "a-z") in *claude*) ;; *) return 1;; esac; fi
  # Cygwin exec replaces the Windows process, so a child script's Windows parent is a dead fork stub: climb the Cygwin
  # ppid chain to the topmost Cygwin ancestor (started by a native process, e.g. claude.exe) and walk Windows parents from it.
  local cp=$$ pp i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    pp=$({ tr -d '\r[:space:]' < "/proc/$cp/ppid"; } 2>/dev/null); case $pp in ''|0|1|*[!0-9]*) break;; esac
    [ -r "/proc/$pp/winpid" ] || break; cp=$pp
  done
  start=$({ tr -d '\r[:space:]' < "/proc/$cp/winpid"; } 2>/dev/null); case $start in ''|*[!0-9]*) start=$$;; esac
  anc=$(powershell.exe -NoProfile -NonInteractive -Command '$p='"$start"'; for ($i = 0; $i -lt 25 -and $p; $i++) { $o = Get-CimInstance Win32_Process -Filter "ProcessId=$p" -ErrorAction SilentlyContinue; if (-not $o) { break }; $p = $o.ParentProcessId; $p }' 2>/dev/null | tr -d '\r')
  printf '%s\n' "$anc" | grep -qx "$c"
}
hive_control_panel() { [ "${HIVE_SESSION:-}" != always-on ] && hive_keepalive_running && ! hive_in_session_screen && ! hive_in_keepalive_claude; }
# hive_guard <action>: refuses AT-only actions from a control-panel session
hive_guard() {
  hive_control_panel || return 0
  echo "hive: $1 refused: this is a control-panel session (the always-on session owns AT work). Pass it on with a ticket or PR comment, or by typing into the always-on screen session." >&2
  return 1
}
# hive_pid_stamp <pid>: a start-time string for the process (empty when unknown), so a recycled pid (a reboot restarts msys
# pids low) is told apart from the process that wrote a lock. ps -o lstart (macOS, Linux), else /proc/<pid>/stat field 22
# (Linux), else the STIME column of ps -W (Git Bash). Spaces become underscores.
hive_pid_stamp() {
  local s st pid=$1
  s=$(ps -o lstart= -p "$pid" 2>/dev/null | head -n 1 | tr -s ' \t\r' '___')
  if [ -z "${s//_/}" ]; then
    s=; st=$(cat "/proc/$pid/stat" 2>/dev/null)
    if [ -n "$st" ]; then st=${st##*) }; set -- $st; [ $# -ge 20 ] && s=${20}; fi
  fi
  if [ -z "${s//_/}" ]; then s=$(ps -W 2>/dev/null | awk -v p="$pid" '$1==p||$4==p{print $7; exit}' | tr -d '\r'); fi
  [ -z "${s//_/}" ] && s=
  printf %s "$s"
}
# hive_pidlock <pidfile>: takes a pidfile lock for this shell ($$; noclobber makes the create atomic). The file holds
# "<pid> <start stamp>". Exit 1 when a live process with that pid AND that start stamp holds it; a stale file (dead pid, or a
# live pid with another start stamp: a recycled pid, #229) is replaced. A file with no stamp (older format, or no way to read
# one) is judged by the pid alone. hive_pidunlock <pidfile> removes it only while it holds our pid.
hive_pidlock() {
  local p i want
  want=$(hive_pid_stamp "$$")
  for i in 1 2; do
    ( set -C; echo "$$ $want" > "$1" ) 2>/dev/null && return 0
    p=; read -r p _ < "$1" 2>/dev/null; p=${p%$'\r'}
    [ "$p" = "$$" ] && return 0
    hive_pidlock_held "$1" && return 1
    rm -f "$1"
  done
  return 1
}
# hive_pidlock_held <pidfile>: exit 0 only when the lock is held by its verified owner: the pid is alive and, when the file
# records a start stamp and one can be read now, the stamp matches. A bare-pid file (older format) counts as held while that
# pid is alive. Missing, garbled, dead-pid or recycled-pid locks are not held.
hive_pidlock_held() {
  local p have cur; p=; have=; { read -r p have < "$1"; } 2>/dev/null; p=${p%$'\r'}; have=${have%$'\r'}
  case $p in ''|*[!0-9]*) return 1;; esac
  kill -0 "$p" 2>/dev/null || return 1
  [ -n "$have" ] || return 0
  cur=$(hive_pid_stamp "$p"); [ -z "$cur" ] || [ "$cur" = "$have" ]
}
# hive_pidlocks_held <dir> <glob>: prints the basename of every lock file in <dir> matching <glob> (e.g. 'supervise-*.pid')
# that hive_pidlock_held says is held, one per line, in one call (one bash fork for a caller that is not bash).
hive_pidlocks_held() {
  local f; for f in "$1"/$2; do [ -f "$f" ] && hive_pidlock_held "$f" && echo "${f##*/}"; done; return 0
}
hive_pidunlock() { local p=; read -r p _ < "$1" 2>/dev/null; p=${p%$'\r'}; [ "$p" = "$$" ] && rm -f "$1"; return 0; }
# hive_beacon <handle>: sets b_pace (AHEAD/ON_PACE/BEHIND/BURN/UNKNOWN from pace=, empty if absent) b_age (s, 999999 if none) b_p5 b_r5 b_used b_reset (7d) b_at (ISO stamp) from the handle's newest
# USAGE line, or from this account's own usage-snapshot.json. Percent values are floored and empty when unknown ("?", or a
# 1970 reset). The age is from at= (when the snapshot was taken) when present. Run hive_usage_backfill first so a machine
# that was off does not decide on an empty or stale inbox.
hive_beacon() {
  local line rest ts e w p7 r7; b_pace=""; b_age=999999; b_p5=""; b_r5=""; b_used=""; b_reset=""; b_at=""; b_access=""
  if [ "$1" = "$HIVE_ACCOUNT" ]; then
    hive_repo_access_read; b_access=$ra_v   # (#242) this account's own repo-access fact, from its cache
    local snap=$HIVE_ACCT_STATE/usage-snapshot.json; [ -s "$snap" ] || return 0
    e=$(hive_mtime "$snap") || return 0
    rest=$(jq -r '"\(.rate_limits.five_hour.used_percentage // "?"|if type=="number" then floor else . end)% \(.rate_limits.seven_day.used_percentage // "?"|if type=="number" then floor else . end)% \(.rate_limits.seven_day.resets_at // 0|floor|todate) r5=\(.rate_limits.five_hour.resets_at // 0|floor|todate)"' "$snap" 2>/dev/null) || return 0
  else
    line=$(awk -F'|' -v h="$1" '$2==h && $3=="USAGE" && $1+0>=m {m=$1+0; l=$0} END {print l}' "$HIVE_INBOX" 2>/dev/null)
    [ -n "$line" ] || return 0
    e=${line%%|*}; e=${e%.*}; rest=${line#*|*|*|}
    ts=$(echo "$rest" | sed -n 's/.* at=\([0-9TZ:-]*\).*/\1/p'); [ -n "$ts" ] && { w=$(hive_iso_to_epoch "$ts") && e=$w; }
  fi
  b_age=$(( $(date +%s) - e )); b_at=$(TZ=UTC hive_fmt "$e" +%Y-%m-%dT%H:%M:%SZ)
  read -r b_p5 p7 r7 _ <<EOT
$rest
EOT
  b_p5=${b_p5%\%}; b_p5=${b_p5%.*}; p7=${p7%\%}; p7=${p7%.*}
  case $rest in *" pace="*) b_pace=${rest#* pace=}; b_pace=${b_pace%% *};; esac
  if [ "$1" != "$HIVE_ACCOUNT" ]; then   # (#242) a peer's repo_access=0|1 (absent from an old install: no fact, still viable)
    case $rest in *" repo_access="*) b_access=${rest#* repo_access=}; b_access=${b_access%% *}; case $b_access in 0|1) ;; *) b_access="";; esac;; esac
  fi
  b_r5=$(echo "$rest" | sed -n 's/.*r5=\([0-9TZ:-]*\).*/\1/p')
  case $b_p5 in ''|*[!0-9]*) b_p5="";; esac
  case $b_r5 in 1970-01-01*) b_p5=""; b_r5="";; esac
  case $p7 in ''|*[!0-9]*) p7="";; esac
  case $r7 in 1970-01-01*|'') p7=""; r7="";; esac
  b_used=$p7; b_reset=$r7
}
# hive_send_count <handle>: "<n> <max>", the newest daily send count of the account (issue #34). This account: the machine's .msg-count-<UTC
# day> and HIVE_MSG_DAILY_MAX; a peer: the suffix its last message carried (hive-msg.sh strip_sends, .msg-sends-<handle>).
# Empty when unknown or recorded on an earlier UTC day (the count restarts every day).
hive_send_count() {
  local t n mx day today; today=$(TZ=UTC hive_fmt "$(date -u +%s)" +%Y-%m-%d)
  if [ "$1" = "$HIVE_ACCOUNT" ]; then
    n=0; mx=${HIVE_MSG_DAILY_MAX:-100}
    while read -r day; do n=$((n + 1)); done 2>/dev/null < "$HIVE_MSG_COUNT_DIR/.msg-count-$today"
    [ "$n" -gt 0 ] || return 0   # the machine-wide count (issue #230), every account and repo
  else
    { read -r t n mx; } 2>/dev/null < "$HIVE_STATE/.msg-sends-$1"; t=${t//$'\r'/}
    case $t in ''|*[!0-9]*) return 0;; esac
    [ "$(TZ=UTC hive_fmt "$t" +%Y-%m-%d)" = "$today" ] || return 0
  fi
  case $n$mx in ''|*[!0-9]*) return 0;; esac
  echo "$n $mx"
}
# hive_peer_agents <handle>: agents= of the handle's newest USAGE line; "?" when none
hive_peer_agents() {
  local a; a=$(awk -F'|' -v p="$1" '$2 == p && $3 == "USAGE" && $1 + 0 >= m { m = $1 + 0; l = $4 } END { print l }' "$HIVE_INBOX" 2>/dev/null |
    sed -n 's/.*agents=\([0-9]*\).*/\1/p'); echo "${a:-?}"
}
# hive_idle_reason <handle> <agents> <ready: a count or ?>: why the account runs no workers or has a stale beacon, in plain words
# from data the triagemaster already has (issue #34); empty when it needs no reason (it has agents and a fresh beacon) or when
# nothing explains it (an unexplained stall: ASK it, rule 27). Leaves hive_beacon's b_* set (and b_pace, this account's from the
# pace governor). Reasons: "beacon held: send cap n/max ...", "session down? ...", "held: switched out in the hub",
# "held: weekly floor (u% of s%)", "held: 5h stop (p% of s%)", "held: AHEAD (5h p%, target t%)", "held: weekly guard",
# "no ready tickets".
hive_idle_reason() {
  local h=$1 ag=$2 rd=${3:-?} now stale=0 n mx heard r r5 el tgt stop; now=$(date +%s)
  hive_beacon "$h"
  if [ "$h" = "$HIVE_ACCOUNT" ] && [ "$b_age" -lt 999999 ] && [ -z "$b_pace" ]; then hive_pace_now; b_pace=$p_state; fi
  [ "$b_age" -ge "$BEACON_STALE_SECS" ] && stale=1
  [ "$ag" = 0 ] || [ "$stale" = 1 ] || return 0
  if [ "$stale" = 1 ]; then
    read -r n mx <<EOT
$(hive_send_count "$h")
EOT
    if [ -n "$n" ] && [ $(( n * 100 )) -ge $(( mx * 70 )) ]; then
      echo "beacon held: send cap $n/$mx (alive; check its CLAIMs/messages)"; return 0; fi
    if [ "$h" = "$HIVE_ACCOUNT" ]; then heard=$(hive_mtime "$HIVE_STATE/msg-status.json" 2>/dev/null || echo 0); else heard=$(hive_peer_heard "$h"); fi
    if [ "${heard:-0}" -le 0 ] || [ $(( now - heard )) -gt "${HIVE_PEER_LIVE_SECS:-5400}" ]; then
      if [ "${heard:-0}" -le 0 ]; then echo "session down? (never heard)"; else echo "session down? (no message in $(( (now - heard) / 60 )) min)"; fi
      return 0; fi
    return 0   # alive, not capped, yet no fresh beacon: nothing explains it
  fi
  hive_is_out "$h" && { echo "held: switched out in the hub"; return 0; }
  hive_limits "$h"; stop=$(( 100 - ${l_wmin:-0} ))
  if [ -n "$b_used" ] && [ -n "$b_reset" ] && r=$(hive_iso_to_epoch "$b_reset") && [ -n "$r" ]; then
    if { [ "$b_used" -ge 100 ] && [ "$r" -gt "$now" ]; } || hive_weekly_capped "$b_used" "$r" "${l_wmin:-0}"; then
      echo "held: weekly floor ($b_used% of $stop%)"; return 0; fi
  fi
  r5=""; [ -n "$b_r5" ] && r5=$(hive_iso_to_epoch "$b_r5")
  if [ -n "$b_p5" ] && [ -n "$r5" ] && [ "$r5" -gt "$now" ] && [ "$b_p5" -ge "${l_5h:-90}" ]; then
    echo "held: 5h stop ($b_p5% of ${l_5h:-90}%)"; return 0; fi
  if [ "$b_pace" = AHEAD ] && [ "$rd" = "?" ]; then   # AHEAD still runs the floor of one worker while ready work exists (#184): with a known ready count, zero workers is a stall (or "no ready tickets"), not a hold
    if [ -n "$b_p5" ] && [ -n "$r5" ] && [ "$r5" -gt "$now" ]; then
      el=$(( 18000 - (r5 - now) )); [ "$el" -lt 0 ] && el=0; tgt=$(( (el * 100 + 9000) / 18000 ))
      [ "$b_p5" -gt $(( tgt + ${PACE_MARGIN:-10} )) ] && { echo "held: AHEAD (5h $b_p5%, target $tgt%)"; return 0; }
    fi
    echo "held: weekly guard"; return 0
  fi
  [ "$rd" = 0 ] && echo "no ready tickets"
  return 0
}
# hive_usage_backfill: when the inbox's newest USAGE line is missing or 30+ min old (listener down, machine was off; a live
# listener gets one every 15 min per account), fills it from the channel's cache (hive-msg.sh backfill: ntfy poll of the
# last 12h) before anyone reads beacons. At most one poll per 15 min (stamp file).
hive_usage_backfill() {
  [ "$SINGLE_ACCOUNT" = 1 ] && return 0
  local n m s; n=$(date +%s)
  m=$(awk -F'|' '$3=="USAGE" && $1+0>m {m=$1+0} END {print m+0}' "$HIVE_INBOX" 2>/dev/null); m=${m:-0}
  [ $(( n - ${m%.*} )) -lt 1800 ] && return 0
  s=$(hive_mtime "$HIVE_STATE/.msg-backfill-last" || true); s=${s:-0}
  [ $(( n - s )) -lt 900 ] && return 0
  touch "$HIVE_STATE/.msg-backfill-last"
  bash "$HIVE_DIR/hive-msg.sh" backfill >/dev/null 2>&1 || true
}
# hive_channel_fresh: 0 when the inbox holds at least one other account's USAGE line younger than BEACON_FRESH_HOURS. With
# none (no channel configured, listener down and backfill failed) there is no beacon evidence: callers make no decision.
# hive_newest_usage: "<epoch> <handle>" of the newest USAGE line from an account other than this one; empty when none. One
# normalisation (CR stripped from the handle, case-insensitive compare, time forced numeric) for hive_channel_fresh and hive-tm-check.
hive_newest_usage() {
  awk -F'|' -v me="${HIVE_ACCOUNT//$'\r'/}" 'BEGIN { me = tolower(me) } { h = $2; gsub(/\r/, "", h) }
    $3 == "USAGE" && tolower(h) != me && $1 + 0 > m { m = $1 + 0; f = h } END { if (m) print int(m), f }' "$HIVE_INBOX" 2>/dev/null
}
hive_channel_fresh() {
  local n; n=$(hive_newest_usage); [ -n "$n" ] && [ $(( $(date +%s) - ${n%% *} )) -lt $(( BEACON_FRESH_HOURS * 3600 )) ]
}
# hive_claude_at: epoch of the newest write to any Claude Code transcript (*.jsonl, sessions and subagents) under this
# account's projects/ dir, i.e. the last message or tool call of any session. The status line and supervisors rewrite
# usage-snapshot.json without a session, so its mtime is not evidence. The projects dir comes from the snapshot's
# transcript_path (Windows backslashes normalised). Empty when unknown.
hive_claude_at() {
  local tp pd f m best=0
  tp=$(jq -r '.transcript_path // empty' "$HIVE_ACCT_STATE/usage-snapshot.json" 2>/dev/null | tr '\\' / | tr -d '\r'); [ -n "$tp" ] || return 0
  pd=$(dirname "$(dirname "$tp")"); [ -d "$pd" ] || return 0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    m=$(hive_mtime "$f"); [ "${m:-0}" -gt "$best" ] && best=$m
  done <<EOT
$(find "$pd" -maxdepth 4 -name '*.jsonl' -mmin -1440 2>/dev/null)
EOT
  if [ "$best" = 0 ]; then best=$(hive_mtime "$tp") || return 0; fi
  [ -n "$best" ] && echo "$best"
  return 0
}
# hive_peer_claude_at <handle>: epoch from the handle's newest USAGE line's claude_at=, empty when that line is over 1 h old
# or carries none (an older line's value is never reused).
hive_peer_claude_at() {
  local line e ts
  line=$(awk -F'|' -v h="$1" '$2==h && $3=="USAGE" && $1+0>=m {m=$1+0; l=$0} END {print l}' "$HIVE_INBOX" 2>/dev/null)
  [ -n "$line" ] || return 0
  e=${line%%|*}; e=${e%.*}; [ $(( $(date +%s) - e )) -lt 3600 ] || return 0
  ts=$(echo "$line" | sed -n 's/.* claude_at=\([0-9TZ:-]*\).*/\1/p'); [ -n "$ts" ] || return 0
  hive_iso_to_epoch "$ts"
}

# ---- usage-limit stall ------------------------------------------------------------------------------------
# A Claude session stopped on a usage/session limit stays open but does nothing, so "is it running" is not enough.
# hive_limit_stalled: true when AT mode is on, no transcript for ROOT changed in STALL_MINUTES, and the newest one ends
# on a limit error. Only the main session's transcript is checked (see below).
: "${STALL_MINUTES:=15}"
hive_project_dir() { echo "$HOME/.claude/projects/$(printf '%s' "$ROOT" | sed 's#[^A-Za-z0-9]#-#g')"; }
hive_limit_stalled() {
  hive_mt && return 1
  local d; d=$(hive_project_dir); [ -d "$d" ] || return 1
  [ -n "$(find "$d" -name '*.jsonl' -mmin -"$STALL_MINUTES" 2>/dev/null | head -1)" ] && return 1
  # Only a stuck MAIN session counts. A subagent that died on a limit under a live main session is that
  # session's job to resume; restarting it from here too runs the same work twice. Main transcripts sit
  # directly in the project dir; subagent ones live under <session>/subagents/.
  local newest; newest=$(find "$d" -maxdepth 1 -name '*.jsonl' -mtime -2 -print0 2>/dev/null | xargs -0 ls -t 2>/dev/null | head -1)
  [ -n "$newest" ] && tail -c 20000 "$newest" | grep -qE 'hit your (session|usage|weekly) limit|usage limit reached|"rate_limit"'
}

# hive_login_expired: true when the newest main transcript's last assistant entry is Claude Code's "Login reached
# its time limit / Please run /login" notice. A long-running session's OAuth login can expire while the keychain
# holds a fresh one (any other session refreshed it); the session then answers every nudge with that notice and
# does nothing (2026-11-19, tommykneeland: logged out from 09:10 until a human looked). A restart picks the
# fresh login up.
hive_login_expired() {
  local d; d=$(hive_project_dir); [ -d "$d" ] || return 1
  local newest; newest=$(find "$d" -maxdepth 1 -name '*.jsonl' -mtime -2 -print0 2>/dev/null | xargs -0 ls -t 2>/dev/null | head -1)
  [ -n "$newest" ] || return 1
  tail -c 200000 "$newest" | grep '"type":"assistant"' | tail -n 1 | grep -qE 'Please run /login|Login reached its time limit'
}

# hive_session_idle: true when AT mode is on, the worker target is above 0, and no transcript for ROOT (main or
# subagent, so a running worker counts as activity) changed in IDLE_NUDGE_MINUTES. A session that ended its turn
# with tickets or blocked PRs waiting otherwise sits idle until a human types (2026-11-13: two accounts idle all
# night). Limit stalls are hive_limit_stalled's job, so a session parked on a limit is not "idle".
: "${IDLE_NUDGE_MINUTES:=30}"
hive_session_idle() {
  hive_mt && return 1
  local d; d=$(hive_project_dir); [ -d "$d" ] || return 1
  [ -n "$(find "$d" -name '*.jsonl' -mmin -"$IDLE_NUDGE_MINUTES" 2>/dev/null | head -1)" ] && return 1
  [ -n "$(find "$d" -name '*.jsonl' 2>/dev/null | head -1)" ] || return 1
  hive_limit_stalled && return 1
  [ "$(hive_worker_target 2>/dev/null || echo 0)" -gt 0 ]
}

# ---- shared by hive-tm-check.sh and hive-selftest.sh (issue #134): one definition of each duty check ----------------------------
# hive_file_age <path>: seconds since the file was last written; 999999 when it is missing
hive_file_age() { local m; m=$(hive_mtime "$1" 2>/dev/null); [ -n "$m" ] && echo $(( $(date +%s) - m )) || echo 999999; }
# hive_stack_repos: the studio's stacked repos (hive-stack.sh list), one per line
hive_stack_repos() { bash "$HIVE_DIR/hive-stack.sh" list 2>/dev/null | tr -d '\r'; }
# hive_repo_access_read: sets ra_v from the cached repo-access fact ($HIVE_STATE/.repo-access, "<epoch> <0|1>"), whatever its age: 1 reads
# STUDIO_REPO and pushes to every stacked repo, 0 does not, empty = never computed (builtins only, no fork). Issue #242.
hive_repo_access_read() {
  local t=""; ra_v=""; ra_t=0
  { read -r t ra_v; } 2>/dev/null < "$HIVE_STATE/.repo-access" || true
  case $t in ''|*[!0-9]*) ra_v=""; return 0;; esac
  ra_t=$t; case $ra_v in 0|1) ;; *) ra_v="";; esac
}
# hive_repo_access [now]: sets ra_v like hive_repo_access_read, recomputing when the cache is older than HIVE_ACCESS_TTL_SECS (default
# 3600; the same checks as hive-tm-check.sh 5b, zero tokens): 0 when gh answers 404/403 for STUDIO_REPO or a stacked repo, or says
# permissions.push=false for a stacked repo (the studio repo only needs read); 1 when every repo answers; any other gh error (a network
# blip) is not judged and keeps the last value. Empty without STUDIO_REPO or gh. Issue #242: the beacon publishes it (repo_access=) and
# the one TM rule treats 0 as not eligible, so the role never rests on an account that fails tm-check.
hive_repo_access() {
  local now=${1:-} r out rc lo stack v=1 unk=0
  ra_v=""; [ -n "$STUDIO_REPO" ] || return 0
  [ -n "$now" ] || now=$(date +%s)
  hive_repo_access_read
  [ -n "$ra_v" ] && [ $(( now - ra_t )) -lt "${HIVE_ACCESS_TTL_SECS:-3600}" ] && return 0
  command -v gh >/dev/null 2>&1 || return 0
  # both calls run under hive_timeout (a half-open connection must not hang the beacon tick); a timeout (124) is a blip, not no-access
  stack=$(hive_timeout "${HIVE_GH_TIMEOUT:-30}" bash "$HIVE_DIR/hive-stack.sh" list 2>/dev/null </dev/null | tr -d '\r'; exit "${PIPESTATUS[0]}"); rc=$?
  [ "$rc" = 124 ] && { unk=1; stack=""; }
  while read -r r; do
    [ -z "$r" ] && continue
    out=$(hive_timeout "${HIVE_GH_TIMEOUT:-30}" gh api "repos/$r" -q .permissions.push 2>&1 </dev/null); rc=$?
    if [ "$rc" != 0 ]; then
      # a rate-limit 403 (primary or secondary) says nothing about access: a blip
      lo=$(printf '%s' "$out" | tr 'A-Z' 'a-z')
      case $lo in
        *"rate limit"*) unk=1;;
        *"not found"*|*"http 404"*|*"http 403"*) v=0;;
        *) unk=1;;
      esac
    elif [ "$r" != "$STUDIO_REPO" ] && [ "$out" = false ]; then v=0; fi
  done <<EOT
$STUDIO_REPO
$stack
EOT
  # a blip with no no-access answer keeps the last value (and its age, so the next beacon tries again)
  if [ "$v" = 1 ] && [ "$unk" = 1 ]; then return 0; fi
  ra_v=$v; ra_t=$now; echo "$now $v" > "$HIVE_STATE/.repo-access" 2>/dev/null || true
}
# hive_automerger_screen <owner/repo>: the screen name hive-watchdog.sh gives that repo's automerger on this account
hive_automerger_screen() { printf 'hive-automerge-%s-%s' "${1#*/}" "$HIVE_ACCOUNT"; }
# hive_automerger_up <owner/repo>: 0 its automerger screen is running, 1 it is not, 2 cannot tell (Windows, or no `screen`).
# HIVE_SCREEN_CMD overrides `screen -ls` (tests).
hive_automerger_up() {
  local cmd=${HIVE_SCREEN_CMD:-screen -ls} n l; n=$(hive_automerger_screen "$1")
  case ${HIVE_OS:-$(uname -s)} in MINGW*|MSYS*|CYGWIN*) return 2;; esac
  command -v "${cmd%% *}" >/dev/null 2>&1 || return 2
  while IFS= read -r l; do case $l in *".$n"[[:space:]]*|*".$n") return 0;; esac; done <<EOT
$($cmd 2>/dev/null </dev/null | tr -d '\r')
EOT
  return 1
}
# The review gate's wait (rule 12): an open PR this old with no review label is a stall.
HIVE_REVIEW_LIMIT_SECS=7200
# hive_late_prs <owner/repo>: the numbers of open PRs there that waited HIVE_REVIEW_LIMIT_SECS or more for a review. Exempt: drafts,
# review-passed / review-blocked, hold-labelled (hold, on-hold, do-not-merge) and bot-authored PRs (dependabot, [bot] logins).
# Exit 1 when the PR list could not be read. HIVE_GH overrides gh (tests).
# HIVE_REVIEW_WAITING_JQ: the jq select for an open PR that is waiting for a review: not a draft, no review-passed/-blocked or hold
# label, not a bot's. hive_late_prs (the self-test) and hive-stalls.sh share it (needs number, isDraft, labels, author).
HIVE_REVIEW_WAITING_JQ='select((.isDraft | not)
    and ([.labels[].name] | any(. == "review-passed" or . == "review-blocked" or . == "hold" or . == "on-hold" or . == "do-not-merge") | not)
    and ((.author.is_bot // false) | not) and ((.author.login // "") | test("\\[bot\\]$|^dependabot") | not))'
hive_late_prs() {
  local prs c n created now; now=$(date +%s)
  prs=$(${HIVE_GH:-gh} pr list --repo "$1" --state open -L 100 --json number,createdAt,isDraft,labels,author </dev/null 2>/dev/null) || return 1
  printf '%s\n' "$prs" | jq -e 'type == "array"' >/dev/null 2>&1 || return 1
  while IFS='|' read -r n created; do
    [ -n "$n" ] || continue; c=$(hive_iso_to_epoch "$created")
    [ -n "$c" ] && [ $((now - c)) -ge "$HIVE_REVIEW_LIMIT_SECS" ] && echo "$n"
  done <<EOT
$(printf '%s\n' "$prs" | jq -r ".[] | $HIVE_REVIEW_WAITING_JQ"' | "\(.number)|\(.createdAt)"' 2>/dev/null)
EOT
  return 0
}
# hive_peer_beacon_state <peer>: sets pb_ag (its agents=), pb_reason (why it idles or its beacon is stale, hive_idle_reason; "no
# ready tickets" needs GitHub), and hive_beacon's b_* (b_age 999999: no beacon on record).
hive_peer_beacon_state() {
  local rn; pb_ag=$(hive_peer_agents "$1"); pb_reason=$(hive_idle_reason "$1" "$pb_ag" "?")
  if [ -z "$pb_reason" ] && [ "$pb_ag" = 0 ] && [ "$TRACKER" = github ] && [ "$PRIVATE" != 1 ]; then
    rn=$(${HIVE_GH:-gh} issue list --repo "$REPO" --label ready-for-agent --assignee "$1" --state open -L 100 --json number -q length 2>/dev/null)
    [ "$rn" = 0 ] && pb_reason="no ready tickets"
  fi
  hive_beacon "$1"   # (hive_idle_reason ran in a subshell)
}
# Tickets the open PRs are working on, space-separated: Closes|Fixes|Resolves|Refs #N in a title or body (one PR may close
# several tickets), or a head branch named for the ticket. $1 = gh pr list --json number,body,title,headRefName
hive_pr_tickets() {
  echo "$1" | jq -r '[.[] | ((((.title // "") + "\n" + (.body // "")) | scan("(?i)(?<![a-z])(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?|refs?)[:\\s]+#([0-9]+)") | .[0]),
    ((.headRefName // "") | scan("issue-([0-9]+)-|(?:^|/)([0-9]+)-") | map(select(. != null))[0]))] | unique | join(" ")' 2>/dev/null
}
# hive_ticket_in_progress <n> <hive_pr_tickets output>: an open PR is on it, or a local or remote branch for it exists
# (feat/issue-N-slug from workers, <type>/N-slug from the owner's main terminal). The MYTICKET filter and IDLE_SLOTS count use it.
hive_ticket_in_progress() {
  case " $2 " in *" $1 "*) return 0;; esac
  git -C "$ROOT" branch -a --list "*issue-$1-*" "*/$1-*" | grep -q .
}
# hive_checkout_idle <dir> [branch]: 0 only when <dir> is on <branch> (default MAIN_BRANCH) with no tracked changes (untracked files
# are ignored: a fast-forward never touches them, and git refuses one that would overwrite them). A daemon that
# does not own a checkout (a human or a session may be working in it) must pass it before any pull/merge there, and must
# NEVER checkout/switch/reset it (#175: hive-stack.sh checkout moved a working session from its branch to main).
hive_checkout_idle() {
  [ "$(git -C "$1" branch --show-current 2>/dev/null)" = "${2:-$MAIN_BRANCH}" ] || return 1
  [ -z "$(git -C "$1" status --porcelain --untracked-files=no 2>/dev/null)" ]
}
# hive_tm_crashloop (#215): 0 while the headless wrapper reports TM_SHORT_PASS_MAX or more passes in a row that ended in under
# TM_SHORT_PASS_SECS (.tm-pass-short, written by hive-at-headless.sh) and the record is under TM_CRASH_STALE_SECS old; sets tm_crash_n
# (0 otherwise). A wrapper that is gone leaves a stale record, which stops counting after an hour.
hive_tm_crashloop() {
  local n=0; tm_crash_n=0
  [ -f "$HIVE_STATE/.tm-pass-short" ] || return 1
  { read -r n; } 2>/dev/null < "$HIVE_STATE/.tm-pass-short"; n=${n//[!0-9]/}
  [ "${n:-0}" -ge "$TM_SHORT_PASS_MAX" ] || return 1
  [ "$(hive_file_age "$HIVE_STATE/.tm-pass-short")" -lt "$TM_CRASH_STALE_SECS" ] || return 1
  tm_crash_n=$n; return 0
}
# hive_tm_paused: the headless TM session is deliberately held (hive-at-headless.sh's at-headless.pause)
hive_tm_paused() { [ -f "${HIVE_PAUSE_FILE:-$HOME/.claude/hive/at-headless.pause}" ]; }
# hive_can_assign <owner/repo> <handle> (#225): can GitHub assign this handle on that repo? `gh issue edit --add-assignee` exits 0 and
# silently drops an assignee without repo access, so ask the collaborators API first (204 yes, 404 no). Returns 0 yes, 1 no (a
# definite 404), 2 unknown (network or API error, no permission to ask: never read as "no access"; hive_assign's post-check
# still catches a dropped assignee). Definite answers are cached HIVE_ASSIGN_CACHE_SECS (default 300) in $HIVE_STATE.
hive_can_assign() {
  local r=$1 h=$2 f v out
  f="$HIVE_STATE/.can-assign.$(printf '%s.%s' "${r/\//__}" "$h" | tr '[:upper:]' '[:lower:]')"
  if [ -f "$f" ] && [ "$(hive_file_age "$f")" -lt "${HIVE_ASSIGN_CACHE_SECS:-300}" ] && read -r v < "$f" 2>/dev/null; then
    case $v in yes) return 0;; no) return 1;; esac
  fi
  if out=$(gh api "repos/$r/collaborators/$h" 2>&1 </dev/null); then v=yes
  else case $out in *"HTTP 404"*|*"Not Found"*) v=no;; *) return 2;; esac; fi
  echo "$v" > "$f" 2>/dev/null
  [ "$v" = yes ]
}
# hive_assign <owner/repo> <n> <handle> [remove-handle] (#225): assign, then verify the handle is among the issue's assignees.
# Returns 0 assigned; 1 gh refused; 2 gh said OK but the assignee was dropped (no repo access); 3 known to have no repo access
# (nothing was changed). Prints the reason on stderr.
hive_assign() {
  local r=$1 n=$2 h=$3 rm=${4:-} rc
  rc=0; hive_can_assign "$r" "$h" || rc=$?
  [ $rc = 1 ] && { echo "$h has no repo access to $r, so #$n cannot be assigned to it" >&2; return 3; }
  if [ -n "$rm" ]; then gh issue edit "$n" -R "$r" --remove-assignee "$rm" --add-assignee "$h" >/dev/null 2>&1
  else gh issue edit "$n" -R "$r" --add-assignee "$h" >/dev/null 2>&1; fi || { echo "GitHub would not assign #$n to $h" >&2; return 1; }
  gh api "repos/$r/issues/$n" 2>/dev/null </dev/null | jq -e --arg h "$h" 'any(.assignees[]?; .login | ascii_downcase == ($h | ascii_downcase))' >/dev/null 2>&1 ||
    { echo "assigning #$n to $h did not take effect (GitHub dropped the assignee silently: no repo access?)" >&2; return 2; }
  return 0
}

# hive_manifest_version: prints the claude-hive version this checkout's tools/agents/MANIFEST names (empty without one). The watchdog
# and the headless session compare it before and after a pull, and restart onto new hive code when it changes.
hive_manifest_version() { sed -n 's/^# claude-hive //p' "$HIVE_DIR/MANIFEST" 2>/dev/null | head -n 1 | tr -d '\r '; }
# hive_code_version: sets hv_v to the claude-hive version this checkout runs, from tools/agents/MANIFEST ("# claude-hive <sha>"), with
# "-modified" when a tracked hive file differs from the commit (a hand edit, which also blocks the fast-forward pull), or "none" without
# a MANIFEST; hv_repo to the checkout's REPO. One `git diff` (tracked files only: an untracked editor or backup file is not an edit),
# cheap enough for every beacon run. The beacon sends them as hive= and checkout=, so the hub sees which machines run old or
# hand-patched hive code (2026-12-01: tommykneeland ran a 12-day-old, hand-edited checkout that could not fast-forward).
hive_code_version() {
  hv_v=none; hv_repo=${REPO:-}
  local s
  s=$(hive_manifest_version)
  [ -n "$s" ] || return 0
  hv_v=$s
  git -C "$ROOT" diff --quiet HEAD -- tools/agents 2>/dev/null || { [ $? = 1 ] && hv_v=$s-modified; }
  return 0
}
