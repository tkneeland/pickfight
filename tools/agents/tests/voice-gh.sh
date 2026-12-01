#!/bin/bash
# Offline tests for hive-voice-gh.sh (issue #256): the voice's only write path to GitHub. Every file or stdin flag spelling
# is refused before gh runs, and a plain inline --body create/comment still works. gh is a stub first on PATH that records calls.
#   bash tools/agents/tests/voice-gh.sh
AG=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-voice-gh-test.XXXXXX") && [ -d "$T" ] || { echo "voice-gh: no scratch dir" >&2; exit 1; }
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
{ printf 'gh'; for a in "$@"; do printf ' [%s]' "$a"; done; echo; } >> "$HIVE_TEST_LOG"
exit 0
STUB
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH" HIVE_TEST_LOG=$T/calls.log
W=$AG/hive-voice-gh.sh
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
calls() { cat "$HIVE_TEST_LOG" 2>/dev/null | wc -l | tr -d ' '; }
refuse() { # name args...: exit 2 and gh never called
  local n=$1; shift; : > "$HIVE_TEST_LOG"
  bash "$W" "$@" >/dev/null 2>&1 </dev/null; check "refuse $n: exit" $? 2; check "refuse $n: no gh call" "$(calls)" 0
}
R=owner/repo
# the safe forms work and gh gets exactly the validated arguments, stdin closed
: > "$HIVE_TEST_LOG"; echo SECRET | bash "$W" comment --repo $R 12 --body "plain text with \$(x) and 'quotes'" >/dev/null 2>&1; check "comment ok exit" $? 0
check "comment args" "$(cat "$HIVE_TEST_LOG")" "gh [issue] [comment] [12] [-R] [$R] [--body] [plain text with \$(x) and 'quotes']"
: > "$HIVE_TEST_LOG"; bash "$W" create -R $R --title "T t" --body "B" --label needs-triage --label ready-for-agent >/dev/null 2>&1; check "create ok exit" $? 0
check "create args" "$(cat "$HIVE_TEST_LOG")" "gh [issue] [create] [-R] [$R] [--title] [T t] [--body] [B] [--label] [needs-triage] [--label] [ready-for-agent]"
# a body that merely looks like a flag is data, not a flag
: > "$HIVE_TEST_LOG"; bash "$W" comment --repo $R 3 --body "--body-file" >/dev/null 2>&1; check "flag-looking body ok" "$(cat "$HIVE_TEST_LOG")" "gh [issue] [comment] [3] [-R] [$R] [--body] [--body-file]"
# every file / stdin flag spelling, in both modes
for f in "--body-file x" "--body-file=x" "--body-file /root/.config/gh/hosts.yml" "-F x" "-Fx" "-F=x" "--field x" "-f x" "--template x" "--template=x" "-T x" "-e" "--editor" "--web" "-w" "--input x" "--recover x" "--body-file -" "-F -"; do
  # shellcheck disable=SC2086
  refuse "comment $f" comment --repo $R 5 --body ok $f
  # shellcheck disable=SC2086
  refuse "create $f" create --repo $R --title t --body ok $f
  # shellcheck disable=SC2086
  refuse "comment first $f" comment $f --repo $R 5 --body ok
done
refuse "--repo=x form" comment --repo=$R 5 --body ok
refuse "--body=x form" comment --repo $R 5 --body=ok
refuse "-b form" comment --repo $R 5 -b ok
refuse "-t form" create --repo $R -t t --body ok
refuse "-l form" create --repo $R --title t --body ok -l x
refuse "no body" comment --repo $R 5
refuse "empty body" comment --repo $R 5 --body ""
refuse "no title" create --repo $R --body ok
refuse "bad repo" comment --repo "x;y" 5 --body ok
refuse "bad number" comment --repo $R "5 --body-file x" --body ok
refuse "number on create" create --repo $R 5 --title t --body ok
refuse "title on comment" comment --repo $R 5 --title t --body ok
refuse "other subcommand" edit --repo $R 5 --body ok
refuse "no args"
refuse "bad label" create --repo $R --title t --body ok --label 'a$(b)'
echo "voice-gh: $pass passed, $fail failed"; [ $fail -eq 0 ]
