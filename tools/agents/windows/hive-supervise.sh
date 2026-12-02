#!/bin/bash
# Windows runner helper (also fine on macOS/Linux): keeps one AT watcher alive, replacing `screen`.
#   hive-supervise.sh triage     runs hive-triage-watch.sh; when it exits with its one wake line, records the line in
#                              $HIVE_STATE/triage-wake.txt (latest, with a UTC time), appends it to triage-wake.log,
#                              updates triage-status.json, waits 5 min (so an unhandled MYTICKET does not spin), restarts it.
#   hive-supervise.sh automerge  runs hive-automerge.sh and restarts it if it dies.
#   hive-supervise.sh beacon     every 5 min: refreshes usage-snapshot.json from the usage endpoint (hive-usage.sh) when the
#                              status line hasn't written it in that time, then runs hive-beacon.sh, which sends the USAGE
#                              message on the private channel only on a change or hourly. On Windows the status line's own
#                              refresh can stop, which froze the beacon at 0%.
#   hive-supervise.sh msg        keeps `hive-msg.sh listen` alive (private ntfy channel) and runs `hive-msg.sh heartbeat` every 60 s.
#                              HIVE_MSG_LISTEN_ONLY=1 skips the heartbeat (the watchdog's listener for a stack repo's channel).
#                              Holds msg-run.pid (shared with `hive-msg.sh run`): a second channel supervisor exits at once.
#                              The other kinds hold supervise-<kind>.pid the same way.
#                              macOS: screen -dmS hive-msg-<repo>-<account> bash tools/agents/windows/hive-supervise.sh msg
#   hive-supervise.sh voice      keeps the hub voice runner (hive-voice.mjs) alive and rewrites voice-status.json every 60 s.
#                              Runs where hive.conf (or hub.conf) has HUB_URL; signs in with the member's gh login.
#                              Only on a machine whose $HIVE_STATE/hub.conf (or env) has HUB_URL and HUB_VOICE_TOKEN; it
#                              exits at once otherwise. Node 20.10-21 gets --experimental-websocket. Runner log: voice.log.
#                              One runner per account per machine (issue #239): the first voice supervisor of the handle, from
#                              any checkout, holds $HIVE_ACCT_STATE/voice-runner.pid; the others stand by (status standby)
#                              and start a runner only when that holder is gone. The one runner serves every game's state dir.
# Needs HIVE_ACCOUNT in the environment (windows/hive-start.ps1 sets it). Output goes to $HIVE_STATE/*.log.
. "$(dirname "$0")/../hive-env.sh" || exit 1
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
status() {  # status <state> [line]
  jq -n --arg s "$1" --arg l "${2:-}" --arg t "$(now)" --arg a "$HIVE_ACCOUNT" '{account:$a,state:$s,line:$l,at:$t}' > "$HIVE_STATE/$KIND-status.json"
}
# backoff: a daemon is about to be restarted (issue #179). hive-throttle.sh crash records it and prints the wait: 0 normally, exponential
# once it restarted more than K times in M minutes. The wait is logged (throttle.log) and shown as status "backoff" (the hub's amber).
backoff() {
  local d; d=$(bash "$HIVE_DIR/hive-throttle.sh" crash "$KIND" 2>/dev/null); case $d in ''|*[!0-9]*) d=0;; esac
  [ "$d" -gt 0 ] || return 0
  # issue #219: $HIVE_STATE/backoff-<kind> = "<since> <until>" (epoch s) for hive-beacon.sh (bo=), which the hub turns into amber/red.
  # `since` carries over from the previous wait while this one starts within 2 min of its end, so a crash loop reads as ONE episode;
  # the marker lapses by itself 2 min after `until` (no cleanup, nothing to leave behind when a supervisor is killed).
  local n since os="" ou=""; n=$(date +%s); since=$n
  [ -r "$HIVE_STATE/backoff-$KIND" ] && read -r os ou < "$HIVE_STATE/backoff-$KIND"
  case $os$ou in *[!0-9]*) os=""; ou="";; esac
  [ -n "$os" ] && [ -n "$ou" ] && [ $(( n - ou )) -le 120 ] && since=$os
  echo "$since $(( n + d ))" > "$HIVE_STATE/backoff-$KIND"
  status backoff "$KIND restarting too fast; waiting ${d}s"; sleep "$d" & wait $!
}
KIND=${1:-}
# one supervisor per kind per state dir (msg uses hive-msg.sh's own lock below). A second copy, e.g. one started under
# an older screen name, exits at once instead of looping beside the first.
SLOCK=""
case $KIND in triage|automerge|beacon|voice)
  SLOCK=$HIVE_STATE/supervise-$KIND.pid
  hive_pidlock "$SLOCK" || { echo "$KIND supervisor already running (pid $(cat "$SLOCK" 2>/dev/null)); not starting a second" >&2; exit 0; }
  trap 'hive_pidunlock "$SLOCK"' EXIT;;
esac
case $KIND in
  # cygpath -m (Git Bash) gives C:/Users/x/...; the bash form /c/Users/x/... is a different folder to Windows tools (#289). No cygpath: as is.
  state) { cygpath -m "$HIVE_STATE" 2>/dev/null || echo "$HIVE_STATE"; }; exit 0;;
  triage)
    while true; do
      status watching
      line=$(bash "$HIVE_DIR/hive-triage-watch.sh" 2>>"$HIVE_STATE/triage-watch.err" | tail -n 1)
      if [ -n "$line" ]; then
        echo "$(now) $line" > "$HIVE_STATE/triage-wake.txt"; echo "$(now) $line" >> "$HIVE_STATE/triage-wake.log"
        status woke "$line"; sleep 300
      else
        status exited-no-output; backoff; sleep 60
      fi
    done;;
  automerge)
    while true; do
      status running
      bash "$HIVE_DIR/hive-automerge.sh" >> "$HIVE_STATE/automerge.log" 2>&1
      status exited; backoff; sleep 60
    done;;
  beacon)
    [ "$SINGLE_ACCOUNT" = 1 ] && { echo "single-account mode: no beacon" >&2; exit 0; }
    while true; do
      snap=$HIVE_ACCT_STATE/usage-snapshot.json
      [ $(( $(date +%s) - $(hive_mtime "$snap" 2>/dev/null || echo 0) )) -ge 300 ] && bash "$HIVE_DIR/hive-usage.sh" --no-beacon
      if bash "$HIVE_DIR/hive-beacon.sh"; then status ok; else status failed "see beacon.log"; fi
      sleep 300
    done;;
  msg)
    [ "$SINGLE_ACCOUNT" = 1 ] && { echo "single-account mode: no channel" >&2; exit 0; }
    LOCK=$HIVE_STATE/msg-run.pid   # the same lock as hive-msg.sh run: one channel supervisor per state dir
    hive_pidlock "$LOCK" || { echo "channel supervisor already running (pid $(cat "$LOCK" 2>/dev/null)); not starting a second" >&2; exit 0; }
    lp=""
    # the listener runs in its own process group (set -m) so stopping it also stops its curl | reader pipeline
    stop_listener() { [ -n "$lp" ] && kill -- -"$lp" 2>/dev/null; kill "$lp" 2>/dev/null; }
    trap 'stop_listener; exit 0' INT TERM
    trap 'stop_listener; hive_pidunlock "$LOCK"' EXIT
    while true; do
      if [ -z "$lp" ] || ! kill -0 "$lp" 2>/dev/null; then
        [ -n "$lp" ] && { kill -- -"$lp" 2>/dev/null; backoff; }   # sweep a half-dead pipeline before restarting; back off a crash loop (#179)
        set -m; bash "$HIVE_DIR/hive-msg.sh" listen >> "$HIVE_STATE/msg-listen.log" 2>&1 & lp=$!; set +m
      fi
      # HIVE_MSG_LISTEN_ONLY=1 (a stack repo's channel, started by hive-watchdog.sh): the listener alone, no HELLO/peer-silent heartbeat
      [ -n "${HIVE_MSG_LISTEN_ONLY:-}" ] || bash "$HIVE_DIR/hive-msg.sh" heartbeat >> "$HIVE_STATE/msg-heartbeat.log" 2>&1 || true
      bash "$HIVE_DIR/hive-msg.sh" status "listener pid $lp"   # msg-status.json, with quota (the 429 backoff) when blocked
      sleep 60 & wait $!   # interruptible, so a stop signal is handled at once
    done;;
  voice)
    # HUB_URL: env or hive.conf (hive-env.sh loaded it), else hub.conf. Sign-in: HUB_VOICE_TOKEN (env or hub.conf), else
    # the member's own gh login. Presence only: no token is read into this script or printed.
    [ -n "${HUB_URL:-}" ] || grep -Eq '^[[:space:]]*(export[[:space:]]+)?HUB_URL=[^[:space:]]' "$HIVE_STATE/hub.conf" 2>/dev/null \
      || { echo "no HUB_URL in hive.conf or hub.conf: no voice runner" >&2; status off "no HUB_URL"; exit 0; }
    [ -n "${HUB_URL:-}" ] && export HUB_URL
    if [ -z "${HUB_VOICE_TOKEN:-}" ] && ! grep -Eq '^[[:space:]]*(export[[:space:]]+)?HUB_VOICE_TOKEN=[^[:space:]]' "$HIVE_STATE/hub.conf" 2>/dev/null; then
      gh auth token >/dev/null 2>&1 || { echo "not logged in to gh: no voice runner" >&2; status off "no gh login"; exit 0; }
    fi
    command -v node >/dev/null 2>&1 || { echo "node not found: no voice runner" >&2; status failed "node not found"; exit 1; }
    major=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null)
    flags=(); [ "${major:-0}" -lt 22 ] && flags=(--experimental-websocket)
    # Issue #239: the hub keeps ONE socket per account and a new one knocks the old off (close 4000, then the loser stands by
    # 10 min), so a voice supervisor in each game checkout made two runners swap the slot forever, and while a stale
    # checkout's runner (no tick relay) held it the TM tick never reached the hub. The runner already serves every project
    # state dir of the handle (projectDirs in hive-voice.mjs), so one per machine is enough: this lock lives in the account
    # dir (~/.claude/hive/_account/<handle>), whatever checkout started us. Without it we stand by (no crash backoff) and
    # take over when its holder (a stamped pid, so a recycled one does not count, #229) is gone.
    VLOCK=$HIVE_ACCT_STATE/voice-runner.pid; vheld=""; mkdir -p "$HIVE_ACCT_STATE" 2>/dev/null
    vp=""
    stop_runner() { [ -n "$vp" ] && kill "$vp" 2>/dev/null; }
    trap 'stop_runner; exit 0' INT TERM
    trap 'stop_runner; hive_pidunlock "$VLOCK"; hive_pidunlock "$SLOCK"' EXIT
    while true; do
      if [ -z "$vheld" ]; then
        if hive_pidlock "$VLOCK"; then vheld=1; echo "$HIVE_STATE" > "$HIVE_ACCT_STATE/voice-runner.where"
        else
          hp=; read -r hp _ < "$VLOCK" 2>/dev/null; hp=${hp%$'\r'}
          status standby "this account's hub runner is supervised from $(cat "$HIVE_ACCT_STATE/voice-runner.where" 2>/dev/null || echo 'another checkout') (pid ${hp:-?}); taking over when it stops"
          sleep "${HIVE_VOICE_STANDBY_SECS:-60}" & wait $!; continue
        fi
      fi
      if [ -z "$vp" ] || ! kill -0 "$vp" 2>/dev/null; then
        [ -n "$vp" ] && { echo "$(now) runner exited; restarting" >> "$HIVE_STATE/voice-runner.log"; backoff; }
        node "${flags[@]}" "$HIVE_DIR/hive-voice.mjs" >> "$HIVE_STATE/voice-runner.log" 2>&1 & vp=$!
      fi
      status running "runner pid $vp"
      sleep 60 & wait $!   # interruptible, so a stop signal is handled at once
    done;;
  *) echo "usage: hive-supervise.sh triage|automerge|beacon|msg|voice" >&2; exit 2;;
esac
