#!/bin/zsh
# Fails when an app in an archive was signed without an entitlement its target asks for. The export
# takes the entitlements from the archive's signatures, so one that is missing there would ship an
# app without its App Group or push, and nothing else says so.
# Usage: scripts/check-entitlements.sh <archive>. Every <Target>/<Target>.entitlements in the tree
# is compared with the bundle of that name. Run by ship-macdesk.sh before the export.
set -u -o pipefail
ARCHIVE=${1:?usage: scripts/check-entitlements.sh <archive>}
ARCHIVE=${ARCHIVE:A}
cd "${0:A:h}/.." || exit 1
rc=0 n=0
for file in *(N/e:'[[ -f $REPLY/$REPLY.entitlements ]]':); do
  bundles=("$ARCHIVE"/Products/Applications/**/$file.(app|appex)(N/))
  if (( $#bundles != 1 )); then echo "error: $file is in the archive $#bundles times"; rc=1; continue; fi
  want=$(plutil -convert json -o - "$file/$file.entitlements") || { rc=1; continue; }
  have=$(codesign -d --entitlements - --xml "$bundles[1]" 2>/dev/null | plutil -convert json -o - - 2>/dev/null) || have='{}'
  # aps-environment only has to be there: the export turns development into production.
  missing=$(jq -rn --argjson w "$want" --argjson h "$have" \
    '$w | to_entries[] | select(.key as $k | if $k == "aps-environment" then $h[$k] == null else $h[$k] != .value end) | .key') || { rc=1; continue; }
  if [[ -n $missing ]]; then echo "error: $file is signed without ${(j:, :)${(f)missing}}"; rc=1; fi
  n=$((n+1))
done
(( n > 0 )) || { echo "error: no entitlements were compared"; exit 1; }
(( rc == 0 )) && echo "ok: the entitlements of $n bundles"
exit $rc
