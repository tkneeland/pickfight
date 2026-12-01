#!/bin/bash
# Usage: hive-dupe-check.sh "<keywords...>"
# Run before filing (or requesting) a ticket. Case-insensitive search of DUPE_PATHS (default: the whole repo, minus
# tools/agents and docs/agents), FEATURE_DOC, plus open AND closed issues. Spelling variants match ("hitstop" finds
# "hit-stop", "hit_stop", "HitStop"). Prints at most ~20 compact lines. Exit 1 when anything plausible matches, 0 when clean.
# Precision (issue #260: every title flagged on common words in generic files): stopwords and words under 3 letters are
# dropped; tooling, config, asset and licence paths (.atlas .claude .github assets, CLAUDE.md, AGENTS.md, LICENSE*, at any
# depth) are never CODE hits; and a file, FEATURE_DOC line or local issue counts only when it matches 2 distinct keywords (1
# when only one is left), or one distinctive identifier (CamelCase or snake_case, e.g. ShipPrices, ship_prices; brand names
# such as GitHub or JavaScript are not identifiers).
[ $# -gt 0 ] || { echo "usage: hive-dupe-check.sh \"<keywords...>\"" >&2; exit 2; }
. "$(dirname "$0")/hive-env.sh" || exit 2
STOP=" the and for with from into onto that this these those then than when what where which while are was were has have
 had not but all any can could should would will its our out off per via use uses using add adds added new old fix fixes
 fixed make makes made get gets set sets run runs too also more less only just very each every some none over under after
 before about again same other does doesn don done there their them they you your how why who now yet still must need
 needs into via like way ways thing things check checks checked pure work works working wrong broken issue ticket bug bugs
 support supports allow allows show shows update updates change changes handle handles instead without within"
STOP=" $(echo $STOP) "
# mixed-case brand and platform names: searched like any word, but never a distinctive identifier on their own
BRANDS=" github gitlab bitbucket javascript typescript powershell youtube macos ios iphone ipad linkedin playstation
 xbox nodejs devops websocket websockets openai chatgpt graphql mysql postgresql sqlite oauth api apis json yaml html css "
BRANDS=" $(echo $BRANDS) "
raw=$(printf '%s' "$*" | tr -cs '[:alnum:]_' ' ')
low=$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')
read -r -a RAW <<< "$raw"; read -r -a LOW <<< "$low"
kws=(); dist=""; seen=" "
for i in "${!LOW[@]}"; do
  w=${LOW[$i]//_/}
  [ ${#w} -ge 3 ] || continue
  case $STOP in *" $w "*) continue;; esac
  case $seen in *" $w "*) continue;; esac; seen="$seen$w "
  case $BRANDS in *" $w "*) ;; *)
    [[ ${RAW[$i]} =~ [a-z][A-Z] || ${RAW[$i]} == *[[:alnum:]]_[[:alnum:]]* ]] && dist="$dist ${#kws[@]}";; esac
  kws+=("$(echo "$w" | sed 's/./&[-_ ]?/g; s/\[-_ \]?$//')")
done
[ ${#kws[@]} -gt 0 ] || { echo "no usable keywords" >&2; exit 2; }
need=2; [ ${#kws[@]} -eq 1 ] && need=1
# score: reads "<keyword index> <path>" lines, prints each path that meets the bar (most keywords first, then first seen)
score() { awk -v need=$need -v dist=" $dist " '
  { i=$1; p=substr($0, length($1)+2); if (!(p in n)) { order[++k]=p; n[p]=0 }
    if (!((p SUBSEP i) in got)) { got[p SUBSEP i]=1; n[p]++; if (index(dist, " " i " ")) d[p]=1 } }
  END { for (j=1; j<=k; j++) { p=order[j]; if (n[p]>=need || d[p]) printf "%d %d %s\n", n[p], j, p } }' | sort -k1,1nr -k2,2n | cut -d' ' -f3-; }
hit=0; out=""
if [ -n "${DUPE_PATHS:-}" ]; then specs=($DUPE_PATHS); else specs=(.); fi
files=$(for rp in $REPO_PATHS; do
  (cd "$rp" 2>/dev/null || exit 0
   for i in "${!kws[@]}"; do
     git grep -ilE "${kws[$i]}" -- "${specs[@]}" ':!tools/agents' ':!docs/agents' ':!hive.conf' ':(exclude,glob)**/.atlas/**' \
       ':(exclude,glob)**/.claude/**' ':(exclude,glob)**/.github/**' ':(exclude,glob)**/assets/**' ':(exclude,glob)**/CLAUDE.md' \
       ':(exclude,glob)**/AGENTS.md' ':(exclude,glob,icase)**/licen[cs]e*' 2>/dev/null | sed "s#^#$i $(basename "$rp")/#"
   done | score)
done | head -6)
cd "$ROOT" 2>/dev/null || exit 2
if [ -n "$files" ]; then hit=1; out+="CODE: $(echo $files | tr ' ' ',')"$'\n'; fi
if [ -n "${FEATURE_DOC:-}" ] && [ -f "$FEATURE_DOC" ]; then
  feat=$(IFS=,; awk -v need=$need -v dist=" $dist " -v rx="${kws[*]}" 'BEGIN { nk=split(rx, K, ",") }
    { l=tolower($0); c=0; d=0; for (i=1; i<=nk; i++) if (l ~ K[i]) { c++; if (index(dist, " " (i-1) " ")) d=1 }
      if (c>=need || d) print substr($0, 1, 110) }' "$FEATURE_DOC" 2>/dev/null | head -4)
  if [ -n "$feat" ]; then hit=1; out+="FEATURES:"$'\n'"$(echo "$feat" | sed 's/^/  /')"$'\n'; fi
fi
if [ "$TRACKER" = local ]; then
  iss=$(for i in "${!kws[@]}"; do grep -rilE "${kws[$i]}" "$TRACKER_DIR"/*/issues/ 2>/dev/null | sed "s#^#$i #"; done | score | head -8 \
    | while read -r f; do echo "  ${f#$TRACKER_DIR/} [$(sed -n 's/^Status: *//p' "$f" | head -1)] $(sed -n '1s/^# *//p' "$f" | cut -c1-70)"; done)
else iss=$(gh issue list -R "$REPO" -s all --search "$*" -L 8 --json number,state,title -q '.[]|"  #\(.number) \(.state) \(.title[0:80])"' 2>/dev/null); fi
if [ -n "$iss" ]; then hit=1; out+="ISSUES:"$'\n'"$iss"$'\n'; fi
if [ $hit -eq 1 ]; then printf '%s' "$out" | head -20; echo "DUPLICATE? review the hits above before filing"; exit 1; fi
echo "clean: no matches for \"$*\""; exit 0
