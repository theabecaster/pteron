#!/bin/zsh
# Revokes the development certificate that xcodebuild made on this GitHub runner. Archiving with an
# App Store Connect API key makes a new one on every fresh machine, its private key goes with the
# machine, and Apple stops the archives once too many exist. Run by the TestFlight workflow after
# the upload; the upload is signed with the distribution certificate, which this never touches.
# It revokes only a certificate that is in this machine's keychain, is a development certificate,
# and is named "Created via API". Needs ASC_ISS, ASC_KEY and ASC_KEY_ID (scripts/asc.mjs).
set -u -o pipefail
[[ ${GITHUB_ACTIONS:-} == true ]] || { echo "drop-ci-certificate.sh runs on GitHub's machines only" >&2; exit 2; }
cd "${0:A:h}/.." || exit 1
DIR=$(mktemp -d) || exit 1
trap 'rm -rf "$DIR"' EXIT
security find-certificate -a -c "Apple Development" -p 2>/dev/null \
  | awk -v d="$DIR" '/BEGIN CERT/{n++} n{print > (d "/" n ".pem")}'
rc=0
for pem in "$DIR"/*.pem(N); do
  serial=$(openssl x509 -in "$pem" -noout -serial | cut -d= -f2)
  [[ $serial =~ '^[0-9A-F]+$' ]] || continue
  found=$(node scripts/asc.mjs GET "/v1/certificates?filter[serialNumber]=$serial&fields[certificates]=displayName,certificateType,serialNumber" | tail -n +2 \
    | jq -r --arg s "$serial" '.data[]? | select(.attributes.serialNumber == $s and .attributes.certificateType == "DEVELOPMENT" and .attributes.displayName == "Created via API") | .id')
  [[ $found =~ '^[A-Z0-9]+$' ]] || { echo "a certificate in the keychain is not one of ours to revoke"; continue; }
  code=$(node scripts/asc.mjs DELETE "/v1/certificates/$found" | head -1)
  if [[ $code == 204 ]]; then echo "revoked this run's certificate $found"
  else echo "could not revoke certificate $found: $code" >&2; rc=1; fi
done
exit $rc
