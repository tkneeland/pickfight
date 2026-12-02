#!/bin/bash
# Usage: hive-install-macos.sh [account] [--uninstall]      (macOS only; safe to re-run; run it by hand once per machine+install)
# TCC-safe, reboot-proof hive install on a Mac (claude-hive #32). A launchd job cannot read ~/Desktop, ~/Documents or ~/Downloads
# (TCC), but a Terminal window can, so the chain is:
#   LaunchAgent local.hive-<repo>-<account>-boot   at login and every 5 min: if the supervisor screen is gone, runs
#     -> open -a Terminal ~/.claude/hive/hive-boot-<repo>-<account>.command    starts the supervisor screen, closes its window
#     -> screen hive-boot-<repo>-<account>  (hive-boot-<repo>-<account>.sh)    every 300 s starts the watchdog screen if it is missing
#     -> screen hive-watchdog-<repo>-<account>   the existing per-minute ensure-daemons loop (hive-watchdog.sh: always-on headless
#        session, msg, voice, automerger...). So a reboot, a crashed screen or a killed daemon heals itself within 5 minutes.
# Everything is generated under ~/.claude/hive/ plus the one plist; the repo is never written. CLAUDE* env is unset before any
# daemon starts (a session started from inside Claude otherwise inherits CLAUDECODE and sits blank, #32). Nothing runs git.
# Also removes old or hand-made hive LaunchAgents for this repo and account (e.g. com.<you>.hive-<repo>-login, the keepalive
# template's com.example.hive-<repo>-<account>); hive-resume / hive-reserve jobs are left alone.
# --uninstall: unloads and deletes the boot agent and its generated files and quits the supervisor screen (the watchdog and the
# daemons keep running; stop them with hive-at-mode.sh or `screen -S hive-watchdog-<repo>-<account> -X quit`).
# Test hooks: HIVE_LAUNCHAGENTS_DIR (default ~/Library/LaunchAgents), HIVE_WATCHDOG_DIR (default ~/.claude/hive), HIVE_INSTALL_OS
# (default uname -s), HIVE_UID; launchctl, open and screen are found on PATH, so a test puts stubs first.
HIVE_DIR=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HIVE_DIR/../.." && pwd)
un=0; acct=""
for a in "$@"; do case $a in --uninstall) un=1;; -*) echo "usage: hive-install-macos.sh [account] [--uninstall]" >&2; exit 2;; *) acct=$a;; esac; done
[ "${HIVE_INSTALL_OS:-$(uname -s)}" = Darwin ] || { echo "hive-install-macos: macOS only (Linux: systemd/, Windows: windows/hive-install-task.ps1)" >&2; exit 1; }
acct=${acct:-${HIVE_ACCOUNT:-}}; [ -n "$acct" ] || acct=$(gh api user -q .login 2>/dev/null)
[ -n "$acct" ] || { echo "hive-install-macos: no account (pass one, or set HIVE_ACCOUNT, or log in with gh)" >&2; exit 1; }
# Studio home (#290): run in a game whose studio is set, the machine's hive moves to the studio checkout (hive-home-studio.sh);
# until the studio has a hive install (exit 3), or with HIVE_HOME_GAME=1, this game's launchers are generated as before.
_conf() { sed -n "s/^$1=//p" "$ROOT/hive.conf" 2>/dev/null | head -n 1 | sed 's/[[:space:]]*#.*$//' | tr -d '"'"'"'\r'; }
_lc() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
if [ "$un" != 1 ] && [ "${HIVE_HOME_GAME:-0}" != 1 ] && [ -n "$(_conf STUDIO_REPO)" ] && [ "$(_lc "$(_conf REPO)")" != "$(_lc "$(_conf STUDIO_REPO)")" ] && [ -f "$HIVE_DIR/hive-home-studio.sh" ]; then
  bash "$HIVE_DIR/hive-home-studio.sh" "$acct"; rc=$?
  [ "$rc" = 3 ] || exit "$rc"
  export HIVE_HOME_GAME=1
fi
name=$(sed -n 's/^REPO=//p' "$ROOT/hive.conf" 2>/dev/null | head -n 1 | sed 's/[[:space:]]*#.*$//' | tr -d '"'"'"'\r'); name=${name#*/}; name=${name:-${ROOT##*/}}
D=${HIVE_WATCHDOG_DIR:-$HOME/.claude/hive}; LA=${HIVE_LAUNCHAGENTS_DIR:-$HOME/Library/LaunchAgents}
LABEL=local.hive-$name-$acct-boot; PLIST=$LA/$LABEL.plist
CMD=$D/hive-boot-$name-$acct.command; SUP=$D/hive-boot-$name-$acct.sh; WRAP=$D/hive-watchdog-$name-$acct.sh
BOOT=hive-boot-$name-$acct; WDOG=hive-watchdog-$name-$acct
uid=${HIVE_UID:-$(id -u)}
q() { printf %q "$1"; }
xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
unload() {  # unload <label> <plist>: bootout, falling back to the old unload; never fails
  launchctl bootout "gui/$uid/$1" >/dev/null 2>&1 || launchctl unload "$2" >/dev/null 2>&1; return 0; }
# quit_screen: the screen and every process in its window (on macOS a quit screen leaves its command running under `login`): TERM the
# window's process groups, quit, KILL what is left after 5 s. A pid that is not a real screen process (a test stub listing a made-up
# pid) is never signalled.
quit_screen() {
  local sp pg pgs="" i
  for sp in $(screen -ls 2>/dev/null | sed -n "s/^[[:space:]]*\([0-9][0-9]*\)\.$1[[:space:]].*/\1/p"); do
    case $(ps -o comm= -p "$sp" 2>/dev/null) in *[Ss][Cc][Rr][Ee][Ee][Nn]*) ;; *) continue;; esac
    for pg in $(pgrep -P "$sp" 2>/dev/null | while read -r c; do ps -o pgid= -p "$c" 2>/dev/null; done | tr -d ' ' | sort -u); do
      [ "$pg" = "$sp" ] || { pgs="$pgs $pg"; kill -TERM -- "-$pg" 2>/dev/null; }
    done
  done
  screen -S "$1" -X quit >/dev/null 2>&1
  for i in 1 2 3 4 5 6 7 8 9 10; do
    local left=""; for pg in $pgs; do kill -0 -- "-$pg" 2>/dev/null && left="$left $pg"; done
    [ -n "$left" ] || return 0; sleep 0.5
  done
  for pg in $pgs; do kill -KILL -- "-$pg" 2>/dev/null; done
  return 0
}

if [ "$un" = 1 ]; then
  [ -f "$PLIST" ] && unload "$LABEL" "$PLIST"
  rm -f "$PLIST" "$CMD" "$SUP"; quit_screen "$BOOT"
  echo "  removed $LABEL, its generated files and the $BOOT screen (the watchdog and daemons are untouched)"; exit 0
fi

mkdir -p "$D" "$LA" || exit 1
# old or hand-made hive agents for this repo and account: a plist whose name has "hive" and whose text names both the repo and
# the account (resume/reserve jobs excluded), other than ours
for f in "$LA"/*hive*.plist; do
  [ -f "$f" ] && [ "$f" != "$PLIST" ] || continue
  case ${f##*/} in *resume*|*reserve*) continue;; esac
  grep -q -- "$name" "$f" 2>/dev/null && grep -q -- "$acct" "$f" 2>/dev/null || continue
  old=$(sed -n 's|.*<key>Label</key><string>\(.*\)</string>.*|\1|p' "$f" | head -n 1); old=${old:-${f##*/}}
  unload "$old" "$f"; rm -f "$f"; echo "  removed old LaunchAgent ${f##*/}"
done
# the watchdog wrapper (thin: runs this checkout's hive-watchdog.sh), generated by the existing installer
HIVE_WATCHDOG_DIR=$D bash "$HIVE_DIR/hive-install-watchdog.sh" "$acct" >/dev/null || { echo "hive-install-macos: watchdog wrapper not generated" >&2; exit 1; }
[ -f "$WRAP" ] || { echo "hive-install-macos: $WRAP missing" >&2; exit 1; }

cat > "$SUP" <<SUPER
#!/bin/bash
# Generated by $(q "$HIVE_DIR/hive-install-macos.sh") for $acct. Supervisor: every \${HIVE_BOOT_INTERVAL:-300} s starts the
# watchdog screen ($WDOG, the per-minute ensure-daemons loop) when it is missing. HIVE_BOOT_ONCE=1: one check (tests).
for v in \$(env | grep -o '^CLAUDE[A-Z_]*'); do unset "\$v"; done
export HIVE_ACCOUNT=$(q "$acct") PATH="\$PATH:\$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
while true; do
  if ! screen -ls 2>/dev/null | grep -Eq "[0-9]\.$WDOG[[:space:]]"; then
    screen -dmS $WDOG bash $(q "$WRAP") && echo "\$(date '+%m-%d %I:%M %p') started $WDOG" >> "\$HOME/.claude/hive/login-start.log"
  fi
  [ "\${HIVE_BOOT_ONCE:-}" = 1 ] && exit 0
  sleep "\${HIVE_BOOT_INTERVAL:-300}"
done
SUPER
cat > "$CMD" <<START
#!/bin/bash
# Generated by $(q "$HIVE_DIR/hive-install-macos.sh"). Opened in Terminal by launchd (Terminal may read ~/Desktop, launchd may not):
# starts the supervisor screen $BOOT unless it runs, then closes this window.
for v in \$(env | grep -o '^CLAUDE[A-Z_]*'); do unset "\$v"; done
export HIVE_ACCOUNT=$(q "$acct") PATH="\$PATH:\$HOME/.local/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
screen -ls 2>/dev/null | grep -Eq "[0-9]\.$BOOT[[:space:]]" || screen -dmS $BOOT bash $(q "$SUP")
echo "\$(date '+%m-%d %I:%M %p') boot start" >> "\$HOME/.claude/hive/login-start.log"
command -v osascript >/dev/null 2>&1 && osascript -e 'tell application "Terminal" to close (every window whose name contains "hive-boot-$name-$acct")' >/dev/null 2>&1 &
exit 0
START
chmod +x "$SUP" "$CMD"

# launchd runs only a screen check (no file access); Terminal is opened only when the supervisor screen is gone
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- Generated by hive-install-macos.sh; do not edit, re-run the installer. -->
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>-c</string>
    <string>screen -ls 2&gt;/dev/null | grep -Eq '[0-9]\.$BOOT[[:space:]]' || open -a Terminal "\$0"</string>
    <string>$(xml "$CMD")</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>StartInterval</key><integer>300</integer>
  <key>AbandonProcessGroup</key><true/>
</dict>
</plist>
PL
unload "$LABEL" "$PLIST"
launchctl bootstrap "gui/$uid" "$PLIST" >/dev/null 2>&1 || launchctl load "$PLIST" || { echo "hive-install-macos: launchctl could not load $PLIST" >&2; exit 1; }
echo "  installed $LABEL ($PLIST); at login and every 5 min it opens Terminal on $CMD only if $BOOT is not running"
echo "  start now:  open -a Terminal $CMD"
