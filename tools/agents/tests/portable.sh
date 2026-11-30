#!/bin/bash
# Regression test for #208 (11-29): hive-install-watchdog.sh called osascript guarded only by uname, which fails a game's
# agent_scripts_stay_portable scenario (pickfight #1135) and blocked every hive install into pickfight. This runs the same
# rules here, so a hive change can't ship an idiom a game rejects: every tools/agents/**/*.sh has a shebang (or
# `# Source me`), LF endings, and, outside hive-env.sh (which holds the portable helpers), none of the BSD- or macOS-only
# idioms below unless guarded by `command -v <tool>` on the line or in an enclosing `if`. Mirrors pickfight's
# tools/scenario_runner.gd AGENT_SCRIPT_IDIOMS_1135. No network.
#   bash tools/agents/tests/portable.sh
D=$(cd "$(dirname "$0")/.." && pwd)
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
# problems FILE LABEL IDIOMS(1|0): one "label:line: what" per problem
problems() {
  perl -e '
    my ($f, $label, $idioms) = @ARGV;
    open(my $h, "<:raw", $f) or die; local $/; my $b = <$h>; close $h;
    if ((my $i = index($b, "\r")) >= 0) { my $n = (substr($b, 0, $i) =~ tr/\n//) + 1; print "$label:$n: CRLF\n"; }
    $b =~ s/\r//g; my @l = split /\n/, $b, -1;
    print "$label:1: no shebang\n" unless $l[0] =~ /^(#!|# Source me)/;
    exit 0 unless $idioms;
    my @rules = (
      [qr/(?<![\w-])stat\s+-f/, "stat-f", ""],
      [qr/(?<![\w-])date\s+(?:-\S+\s+)*-[A-Za-z]*[jr]/, "date-jr", ""],
      [qr/(?:^|[|;&(`{]|\b(?:then|do|else)\s)\s*bc(?=\s|$|[);|<&`])/, "bc-cmd", "bc"],
      [qr/(?<![\w-])sed\s+(?:-\S+\s+)*-i\s*(?:\x27\x27|"")/, "sed-i-empty", ""],
      [qr/(?<![\w-])readlink\s+(?:-\S+\s+)*-[A-Za-z]*f/, "readlink-f", ""],
      [qr/(?<![\w-])osa[s]cript(?![\w-])/, "osa-script", "osa"."script"],
    );
    my @ifs;
    for my $i (0..$#l) {
      my $c = $l[$i];
      next if $c =~ /^\s*#/;
      $c =~ s/(?:^|\s)#(?:\s.*)?$//;
      my $ctx = join("\n", @ifs) . "\n" . $c;
      for my $r (@rules) {
        next unless $c =~ $r->[0];
        next if $r->[2] ne "" && index($ctx, "command -v $r->[2]") >= 0;
        printf "%s:%d: %s\n", $label, $i + 1, $r->[1];
      }
      my $opens = () = $c =~ /(?:^|[;&|(\s])if\s/g;
      if (!$opens && @ifs) {
        if ($c =~ /(?:^|[;\s])elif\s/) { $ifs[-1] = $c } elsif ($c =~ /(?:^|[;\s])else(?=\s|;|$)/) { $ifs[-1] = "" }
      }
      push @ifs, $c for 1..$opens;
      my $fis = () = $c =~ /(?:^|[;&\s])fi(?=\s|;|\)|$)/g;
      for (1..$fis) { pop @ifs if @ifs }
    }
  ' "$1" "$2" "$3"
}
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-portable-test.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
# 1 the checker still catches each idiom and skips comments and guards (the same fixture pickfight uses). Tool names are
# written in capitals and lowered at run time, so this file's own source trips none of the rules it tests.
low() { tr '[:upper:]' '[:lower:]'; }
printf '%s\n' '#!/bin/bash' '# DATE -r in a comment is fine' 'm=$(STAT -f %m x)' 'echo abc | BC -l' "SED -i '' s/a/b/ f" \
  "command -v OSASCRIPT >/dev/null && OSASCRIPT -e 'x'" 'if command -v BC >/dev/null; then' '  echo 1 | BC' 'fi' \
  'x=1 # READLINK -f y' 'SED -i.bak s/a/b/ f' | low > "$T/fixture.sh"
printf 'echo "$(DATE -u +%%s)"\r\n' | low >> "$T/fixture.sh"
printf '%s\n' 'READLINK -f y' 't=$(DATE -j -f %s 1 +%F)' | low >> "$T/fixture.sh"
check "fixture problems" "$(problems "$T/fixture.sh" fixture.sh 1 | tr '\n' ' ')" \
  "fixture.sh:12: CRLF fixture.sh:3: stat-f fixture.sh:4: bc-cmd fixture.sh:5: sed-i-empty fixture.sh:13: readlink-f fixture.sh:14: date-jr "
printf 'echo hi\n' > "$T/bare.sh"
check "no shebang" "$(problems "$T/bare.sh" bare.sh 1)" "bare.sh:1: no shebang"
# the #208 line itself: a uname guard alone is not enough, command -v is
printf '%s\n' '#!/bin/bash' "[ \"\$(uname -s)\" = Darwin ] && OSASCRIPT -e 'x' &" | low > "$T/w.sh"
check "#208: uname-only guard is flagged" "$(problems "$T/w.sh" w.sh 1)" "w.sh:2: osa-script"
printf '%s\n' '#!/bin/bash' "[ \"\$(uname -s)\" = Darwin ] && command -v OSASCRIPT >/dev/null 2>&1 && OSASCRIPT -e 'x' &" | low > "$T/w2.sh"
check "#208: the command -v guard passes" "$(problems "$T/w2.sh" w2.sh 1)" ""
# 2 every shipped agent script passes
n=0; out=""
while IFS= read -r f; do
  n=$((n+1)); rel=${f#"$D"/}
  idioms=1; [ "$(basename "$f")" = hive-env.sh ] && idioms=0
  p=$(problems "$f" "$rel" $idioms); [ -n "$p" ] && out="$out${out:+ | }$p"
done < <(find "$D" -name '*.sh' -type f | sort)
check "agent scripts found (an empty listing must not pass)" "$([ "$n" -ge 15 ] && echo ok || echo "only $n")" ok
check "every agent script is portable" "$out" ""
echo "portable: $pass checks passed${fail:+, $fail failed}" | sed 's/, 0 failed//'
[ "$fail" = 0 ]
