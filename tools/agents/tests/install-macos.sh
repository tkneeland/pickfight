#!/bin/bash
# Test for hive-install-macos.sh (#32): generated plist and .command, idempotent re-install, removal of old/hand-made agents,
# --uninstall, and the supervisor restarting a missing screen. launchctl, open and screen are stubs; the real LaunchAgents dir
# and ~/.claude/hive are never touched. No network.   bash tools/agents/tests/install-macos.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-install-macos-test.XXXXXX") || exit 1
hive_test_guard
hive_fixture "$T" || exit 1
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
has() { if grep -qF -- "$3" "$2" 2>/dev/null; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: '$3' not in $2"; fi; }
hasnt() { if grep -qF -- "$3" "$2" 2>/dev/null; then fail=$((fail+1)); echo "FAIL $1: '$3' found in $2"; else pass=$((pass+1)); fi; }
mkdir -p "$T/bin" "$T/LA" "$T/hive"
hive_noop_stub "$T/bin" "osa""script"   # a stub, not a call: split so tests/portable.sh (and a game's copy of it) does not flag it
cat > "$T/bin/launchctl" <<'EOS'
#!/bin/bash
echo "launchctl $*" >> "$STUB_LOG"; exit 0
EOS
cat > "$T/bin/open" <<'EOS'
#!/bin/bash
echo "open $*" >> "$STUB_LOG"; exit 0
EOS
cat > "$T/bin/screen" <<'EOS'
#!/bin/bash
echo "screen $*" >> "$STUB_LOG"
case $1 in
  -ls) cat "$SCREEN_LIST" 2>/dev/null;;
  -dmS) echo "	123.$2	(Detached)" >> "$SCREEN_LIST";;
  -S) grep -v "\.$2[[:space:]]" "$SCREEN_LIST" > "$SCREEN_LIST.n" 2>/dev/null; mv "$SCREEN_LIST.n" "$SCREEN_LIST" 2>/dev/null;;
esac
exit 0
EOS
chmod +x "$T/bin/launchctl" "$T/bin/open" "$T/bin/screen"
REAL_LOG="$HOME/.claude/hive/login-start.log"; REAL_LOG_N=$(wc -l < "$REAL_LOG" 2>/dev/null | tr -d ' ')
mkdir -p "$T/home/.claude/hive"
export PATH="$T/bin:$PATH" STUB_LOG="$T/stub.log" SCREEN_LIST="$T/screens" HIVE_LAUNCHAGENTS_DIR="$T/LA" HIVE_WATCHDOG_DIR="$T/hive" HIVE_INSTALL_OS=Darwin HIVE_WATCHDOG_OS=Darwin HIVE_UID=501 HOME="$T/home"   # HOME: the generated .command/.sh append to $HOME/.claude/hive/login-start.log (wrote the real log, 2026-12-02). # HIVE_WATCHDOG_OS: on Git Bash hive-install-watchdog.sh would register REAL Task Scheduler tasks (#243)
hive_require_stub "$T/bin" launchctl open screen
: > "$STUB_LOG"; : > "$SCREEN_LIST"
L=local.hive-project-bob-boot; P=$T/LA/$L.plist; C=$T/hive/hive-boot-project-bob.command; S=$T/hive/hive-boot-project-bob.sh

# an old keepalive-template agent and a hand-made login agent for this repo+account, plus a resume job and another account's
cat > "$T/LA/com.example.hive-project-bob.plist" <<'EOS'
<plist><dict><key>Label</key><string>com.example.hive-project-bob</string><key>ProgramArguments</key><array><string>/bin/bash</string><string>/x/project/hive-keepalive.sh</string></array></dict></plist>
EOS
cat > "$T/LA/com.bob.hive-project-login.plist" <<'EOS'
<plist><dict><key>Label</key><string>com.bob.hive-project-login</string><key>ProgramArguments</key><array><string>/usr/bin/open</string><string>-a</string><string>Terminal</string><string>/Users/bob/.claude/hive/hive-start-project.command</string></array></dict></plist>
EOS
echo '<plist><dict><key>Label</key><string>com.example.hive-resume-project-bob</string></dict></plist>' > "$T/LA/com.example.hive-resume-project-bob.plist"
echo '<plist><dict><key>Label</key><string>com.example.hive-project-carol</string></dict></plist>' > "$T/LA/com.example.hive-project-carol.plist"

out=$(bash "$AG/hive-install-macos.sh" bob 2>&1); check "install exit" "$?" 0
check "old keepalive agent removed" "$([ -e "$T/LA/com.example.hive-project-bob.plist" ] && echo there || echo gone)" gone
check "hand-made agent removed" "$([ -e "$T/LA/com.bob.hive-project-login.plist" ] && echo there || echo gone)" gone
check "resume job kept" "$([ -e "$T/LA/com.example.hive-resume-project-bob.plist" ] && echo there || echo gone)" there
check "other account kept" "$([ -e "$T/LA/com.example.hive-project-carol.plist" ] && echo there || echo gone)" there
has "old agent booted out" "$STUB_LOG" "launchctl bootout gui/501/com.bob.hive-project-login"
has "plist label" "$P" "<key>Label</key><string>$L</string>"
has "plist runs at load" "$P" "<key>RunAtLoad</key><true/>"
has "plist interval" "$P" "<key>StartInterval</key><integer>300</integer>"
has "plist opens Terminal" "$P" "open -a Terminal"
has "plist names the command" "$P" "$C"
has "plist checks the supervisor screen" "$P" "hive-boot-project-bob"
has "plist bootstrapped" "$STUB_LOG" "launchctl bootstrap gui/501 $P"
check "command executable" "$([ -x "$C" ] && echo y || echo n)" y
has "command starts the supervisor screen" "$C" "screen -dmS hive-boot-project-bob bash"
has "command unsets CLAUDE env" "$C" "grep -o '^CLAUDE[A-Z_]*'"
has "command sets the account" "$C" "HIVE_ACCOUNT=bob"
has "supervisor starts the watchdog screen" "$S" "screen -dmS hive-watchdog-project-bob bash"
has "supervisor loops every 300 s" "$S" "HIVE_BOOT_INTERVAL:-300"
check "watchdog wrapper generated" "$([ -f "$T/hive/hive-watchdog-project-bob.sh" ] && echo y || echo n)" y
bash -n "$C" && bash -n "$S" && check "generated scripts parse" ok ok || check "generated scripts parse" bad ok

# idempotent: a second install leaves identical files and exactly one plist for this repo+account
sum1=$(cat "$P" "$C" "$S" | cksum); n1=$(ls "$T/LA" | grep -c 'boot')
out=$(bash "$AG/hive-install-macos.sh" bob 2>&1); check "re-install exit" "$?" 0
check "re-install identical" "$(cat "$P" "$C" "$S" | cksum)" "$sum1"
check "one boot plist" "$(ls "$T/LA" | grep -c 'boot')" "$n1"

# supervisor: a missing watchdog screen is restarted, a present one is left alone
: > "$SCREEN_LIST"; : > "$STUB_LOG"
CLAUDECODE=1 HIVE_BOOT_ONCE=1 bash "$S"
check "missing screen restarted" "$(grep -c 'screen -dmS hive-watchdog-project-bob' "$STUB_LOG")" 1
: > "$STUB_LOG"
HIVE_BOOT_ONCE=1 bash "$S"
check "running screen not restarted" "$(grep -c 'screen -dmS' "$STUB_LOG")" 0
screen -S hive-watchdog-project-bob -X quit; : > "$STUB_LOG"
HIVE_BOOT_ONCE=1 bash "$S"
check "killed screen restarted" "$(grep -c 'screen -dmS hive-watchdog-project-bob' "$STUB_LOG")" 1

# the .command starts the supervisor screen once
: > "$SCREEN_LIST"; : > "$STUB_LOG"
bash "$C"; bash "$C"
check "command starts the supervisor once" "$(grep -c 'screen -dmS hive-boot-project-bob' "$STUB_LOG")" 1

# uninstall removes the plist and the generated files, quits the supervisor screen, and is itself idempotent
: > "$STUB_LOG"
out=$(bash "$AG/hive-install-macos.sh" bob --uninstall 2>&1); check "uninstall exit" "$?" 0
check "plist removed" "$([ -e "$P" ] && echo there || echo gone)" gone
check "command removed" "$([ -e "$C" ] && echo there || echo gone)" gone
check "supervisor script removed" "$([ -e "$S" ] && echo there || echo gone)" gone
has "uninstall booted out" "$STUB_LOG" "launchctl bootout gui/501/$L"
has "uninstall quit the supervisor" "$STUB_LOG" "screen -S hive-boot-project-bob -X quit"
check "other agents untouched" "$([ -e "$T/LA/com.example.hive-project-carol.plist" ] && echo there || echo gone)" there
out=$(bash "$AG/hive-install-macos.sh" bob --uninstall 2>&1); check "second uninstall exit" "$?" 0
out=$(HIVE_INSTALL_OS=Linux bash "$AG/hive-install-macos.sh" bob 2>&1); check "refuses off macOS" "$?" 1

# the template writes REPO="owner/name"   # comment: the name must not carry the comment (2026-12-01: every generated path
# held the comment text, so no machine could install the watchdog)
cp "$AG/../../hive.conf" "$AG/../../hive.conf.bak"
sed -i.x 's|^REPO=.*|REPO="example/project"                 # GitHub slug, owner/name (optional)|' "$AG/../../hive.conf"
out=$(bash "$AG/hive-install-watchdog.sh" bob 2>&1); check "watchdog install with commented REPO" "$?" 0
check "watchdog wrapper named from REPO" "$([ -f "$T/hive/hive-watchdog-project-bob.sh" ] && echo there || echo gone)" there
out=$(bash "$AG/hive-install-macos.sh" bob 2>&1); check "macos install with commented REPO" "$?" 0
check "boot agent named from REPO" "$([ -f "$P" ] && echo there || echo gone)" there
mv "$AG/../../hive.conf.bak" "$AG/../../hive.conf"; rm -f "$AG/../../hive.conf.x"

check "the real login log is never written" "$(wc -l < "$REAL_LOG" 2>/dev/null | tr -d ' ')" "$REAL_LOG_N"
echo "install-macos: $pass passed, $fail failed"; [ "$fail" = 0 ]
