#!/bin/bash
# Offline tests for hive-dupe-check.sh (issue #260: every title flagged DUPLICATE? because CODE matched generic files on common
# words). A fixture git repo holds tooling/config/asset/licence files full of the title's words plus real code; gh is a stub.
#   bash tools/agents/tests/dupe-check.sh
. "$(dirname "$0")/lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/hive-dupe-test.XXXXXX") && [ -d "$T" ] || { echo "dupe-check: no scratch dir" >&2; exit 1; }
T=$(cd "$T" && pwd) && case $T in */hive-dupe-test.*) ;; *) echo "dupe-check: odd scratch dir" >&2; exit 1;; esac
hive_test_guard
hive_fixture "$T" "FEATURE_DOC=docs/features.md" || exit 1
mkdir -p "$T/bin" "$T/state"
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
[ "$1 $2" = "issue list" ] && [ -n "${HIVE_TEST_ISS:-}" ] && echo "  #9 OPEN $HIVE_TEST_ISS"
exit 0
STUB
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH" HIVE_STATE_DIR=$T/state HIVE_ACCOUNT=carol
hive_require_stub "$T/bin" gh
R=$T/repo
put() { mkdir -p "$(dirname "$R/$1")"; printf '%s\n' "$2" > "$R/$1"; }
# generic files that matched on common words in the field (#260): never CODE hits, whatever they say
put .atlas/manifest.json '{"purchase": "pure", "standing": "credits", "gate": 1}'
put .claude/settings.json '{"purchase credits": "standing gate"}'
put .github/workflows/hive-drift.yml 'name: purchase credits standing gate check'
put CLAUDE.md 'Pure purchase checks, standing gate and credits.'
put AGENTS.md 'purchase credits standing gate'
put assets/fonts/silkscreen-OFL.txt 'purchase credits standing gate'
put LICENSE.md 'purchase credits standing gate'
put game/assets/shop.txt 'purchase credits standing gate'
put sub/CLAUDE.md 'purchase credits standing gate'
# one shared word only: below the 2-keyword bar (GitHub is a brand, not a distinctive identifier)
put README.md 'A pure game where you check your credits. Hosted on GitHub.'
put scripts/misc.gd 'var credits := 0'
# real hits: two distinct keywords, or one distinctive identifier
put scripts/shop.gd 'func purchase(item) -> bool: return credits >= item.price'
put scripts/ship_prices.gd 'class_name ShipPrices'
put scripts/fx.gd 'func hit_stop(): pass'
put docs/features.md $'- Shop: purchase a ship with credits\n- HUD shows credits\n- Hit-stop on heavy hits'
git -C "$R" init -q -b main && git -C "$R" -c core.autocrlf=false add -A && git -C "$R" -c user.email=t@t -c user.name=t commit -qm fixture || { echo "dupe-check: git fixture failed" >&2; exit 1; }
pass=0; fail=0
has() { case $2 in *"$3"*) pass=$((pass+1));; *) fail=$((fail+1)); echo "FAIL $1: no '$3' in: $2";; esac; }
hasnt() { case $2 in *"$3"*) fail=$((fail+1)); echo "FAIL $1: '$3' should not be in: $2";; *) pass=$((pass+1));; esac; }
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2', want '$3'"; fi; }
run() { bash "$AG/hive-dupe-check.sh" "$@" 2>&1; }

# the field title from #260
out=$(run "ShipPrices: pure purchase check (standing gate and credits)"); rc=$?
check "field title exit" $rc 1
code=$(printf '%s\n' "$out" | grep '^CODE:')
has "real code hit (2 keywords)" "$code" "repo/scripts/shop.gd"
has "distinctive identifier hit" "$code" "repo/scripts/ship_prices.gd"
for p in .atlas .claude .github CLAUDE.md AGENTS.md assets LICENSE README.md misc.gd game/ sub/; do hasnt "generic $p" "$code" "$p"; done
has "feature line with 2 keywords" "$out" "Shop: purchase a ship with credits"
hasnt "feature line with 1 keyword" "$out" "HUD shows credits"

# common words only: nothing to search for
out=$(run "pure check and the"); rc=$?
check "stopwords-only exit" $rc 2
has "stopwords-only message" "$out" "no usable keywords"

# a title that shares only one common word with the repo is clean (it flagged DUPLICATE? before #260)
out=$(run "credits overhaul for lighting"); rc=$?
check "one shared word exit" $rc 0
has "one shared word clean" "$out" "clean: no matches"

# a brand name is not a distinctive identifier: README's one "GitHub" does not make it a hit
out=$(run "Fix GitHub rate limit"); rc=$?
check "brand name exit" $rc 0
hasnt "brand name not a CODE hit" "$out" "README.md"

# spelling variants still match, and a single keyword is enough when it is the only one
out=$(run "hitstop"); rc=$?
check "single keyword exit" $rc 1
has "spelling variant in code" "$out" "repo/scripts/fx.gd"
has "spelling variant in features" "$out" "Hit-stop on heavy hits"

# issues still decide on their own
out=$(HIVE_TEST_ISS="Lighting overhaul" run "lighting overhaul"); rc=$?
check "issue hit exit" $rc 1
has "issue hit listed" "$out" "#9 OPEN Lighting overhaul"
hasnt "issue-only hit has no CODE" "$out" "CODE:"

echo "dupe-check: $pass passed, $fail failed"; [ $fail -eq 0 ]
