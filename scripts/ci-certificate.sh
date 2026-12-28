#!/bin/zsh
# The TestFlight workflow's lasting development certificate on GitHub's machines (docs/release.md,
# The signing certificate). Archiving with an App Store Connect API key makes a new certificate on
# every machine that has none, so the workflow brings one. Usage, in this order:
#   import           puts the certificate from SIGNING_CERT_P12 (a .p12 in base64) and
#                    SIGNING_CERT_PASSWORD into a temporary keychain that only codesign may use.
#                    Stops when it is missing, expired or no development certificate, and warns
#                    from 30 days before it ends.
#   apple            stops when Apple no longer lists the certificate, prints how many the account
#                    has, and on the second call compares. Needs ASC_ISS, ASC_KEY and ASC_KEY_ID.
#   check <archive>  stops unless everything in the archive is signed with this certificate and the
#                    machine has no other development certificate. ship-macdesk.sh runs it before
#                    the upload.
#   remove           deletes the keychain and the files.
set -u -o pipefail
[[ ${GITHUB_ACTIONS:-} == true && -n ${RUNNER_TEMP:-} ]] || { echo "ci-certificate.sh runs on GitHub's machines only" >&2; exit 2; }
cd "${0:A:h}/.." || exit 1
umask 077
DIR=$RUNNER_TEMP/signing
KEYCHAIN=$DIR/signing.keychain-db
# macOS's own, whatever a runner has first in its path.
OPENSSL=/usr/bin/openssl
RENEW="see docs/release.md, The signing certificate"
fail() { echo "::error::$1"; exit 1; }
sha1() { $OPENSSL x509 "$@" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d :; }
# Every keychain xcodebuild looks in, one per line.
keychains() { security list-keychains -d user | sed -E 's/^ *"(.*)"$/\1/'; }

case ${1:-} in
import)
  [[ -n ${SIGNING_CERT_P12:-} && -n ${SIGNING_CERT_PASSWORD:-} ]] || fail "The signing certificate is missing from the testflight environment; $RENEW"
  mkdir -p "$DIR" || exit 1
  trap 'rm -f "$DIR/cert.p12"' EXIT
  printf %s "$SIGNING_CERT_P12" | base64 -D > "$DIR/cert.p12" || fail "SIGNING_CERT_P12 is not base64; $RENEW"
  $OPENSSL pkcs12 -in "$DIR/cert.p12" -passin env:SIGNING_CERT_PASSWORD -clcerts -nokeys 2>/dev/null \
    | $OPENSSL x509 -out "$DIR/cert.pem" 2>/dev/null || fail "The signing certificate can't be opened with its password; $RENEW"
  $OPENSSL x509 -in "$DIR/cert.pem" -noout -subject | grep -q 'Apple Development: ' || fail "The signing certificate is no Apple Development certificate; $RENEW"
  END=$($OPENSSL x509 -in "$DIR/cert.pem" -noout -enddate | cut -d= -f2)
  $OPENSSL x509 -in "$DIR/cert.pem" -noout -checkend 0 >/dev/null || fail "The signing certificate expired on $END; $RENEW"
  $OPENSSL x509 -in "$DIR/cert.pem" -noout -checkend $((30 * 86400)) >/dev/null || echo "::warning::The signing certificate expires on $END; $RENEW"
  PASS=$($OPENSSL rand -hex 32)
  security create-keychain -p "$PASS" "$KEYCHAIN" || exit 1
  # Stays open for longer than the job may run.
  security set-keychain-settings -lut 21600 "$KEYCHAIN" || exit 1
  security unlock-keychain -p "$PASS" "$KEYCHAIN" || exit 1
  security import "$DIR/cert.p12" -f pkcs12 -k "$KEYCHAIN" -P "$SIGNING_CERT_PASSWORD" -T /usr/bin/codesign >/dev/null || fail "The signing certificate could not be imported"
  # Without this macOS asks on screen whether codesign may use the key.
  security set-key-partition-list -S apple-tool:,apple: -s -k "$PASS" "$KEYCHAIN" >/dev/null || exit 1
  security list-keychains -d user -s "$KEYCHAIN" ${(f)"$(keychains)"} || exit 1
  # Only a certificate that is valid here, with its key, keeps xcodebuild from making another.
  security find-identity -v -p codesigning "$KEYCHAIN" | grep -qi "$(sha1 -in "$DIR/cert.pem")" || fail "macOS does not accept the signing certificate; $RENEW"
  echo "signing certificate ready, valid until $END" ;;
apple)
  # openssl writes whole bytes; Apple lists and finds the number without a zero in front.
  SERIAL=$($OPENSSL x509 -in "$DIR/cert.pem" -noout -serial | cut -d= -f2 | sed 's/^0*//')
  [[ $SERIAL =~ '^[0-9A-F]+$' ]] || fail "There is no signing certificate to look up"
  FOUND=$(node scripts/asc.mjs GET "/v1/certificates?filter[serialNumber]=$SERIAL&fields[certificates]=serialNumber" | tail -n +2 \
    | jq -r --arg s "$SERIAL" 'if .data then [.data[] | select((.attributes.serialNumber | ascii_upcase | ltrimstr("0")) == ($s | ltrimstr("0")))] | length else empty end')
  [[ $FOUND =~ '^[0-9]+$' ]] || fail "App Store Connect did not answer about the signing certificate"
  (( FOUND == 1 )) || fail "Apple no longer lists the signing certificate (revoked?); $RENEW"
  COUNT=$(node scripts/asc.mjs GET "/v1/certificates?limit=1&fields[certificates]=certificateType" | tail -n +2 | jq -r '.meta.paging.total // empty')
  [[ $COUNT =~ '^[0-9]+$' ]] || fail "App Store Connect did not say how many certificates there are"
  if [[ ! -f $DIR/count ]]; then
    echo "$COUNT" > "$DIR/count"; echo "certificates before: $COUNT"
  else
    BEFORE=$(<"$DIR/count"); echo "certificates before: $BEFORE, after: $COUNT"
    # `check` is what stops the job: this number also moves when someone makes one elsewhere.
    (( COUNT == BEFORE )) || echo "::warning::The number of certificates changed from $BEFORE to $COUNT during this run"
  fi ;;
check)
  APP=${2:?usage: ci-certificate.sh check <archive>}/Products/Applications
  OURS=$(sha1 -in "$DIR/cert.pem"); [[ -n $OURS ]] || exit 1
  # The search finds ours at least; one that finds nothing has failed.
  ALL=$(security find-certificate -a -Z -c "Apple Development" | sed -n 's/^SHA-1 hash: //p' | sort -u) && [[ -n $ALL ]] || fail "The certificates on this machine could not be read; nothing is uploaded"
  OTHERS=$(print -r -- "$ALL" | grep -vix "$OURS")
  [[ -z $OTHERS ]] || fail "xcodebuild made a development certificate of its own; nothing is uploaded"
  n=0
  for bundle in "$APP"/**/*.(app|appex)(N/); do
    rm -f "$DIR"/leaf*(N); codesign -d --extract-certificates="$DIR/leaf" "$bundle" 2>/dev/null
    [[ -f $DIR/leaf0 && $(sha1 -inform DER -in "$DIR/leaf0") == $OURS ]] || fail "${bundle:t} is not signed with the signing certificate; nothing is uploaded"
    n=$((n+1))
  done
  (( n > 0 )) || fail "no app in $2"
  echo "ok: $n bundles signed with the signing certificate, no other on this machine" ;;
remove)
  rc=0
  [[ ! -f $KEYCHAIN ]] || security delete-keychain "$KEYCHAIN" || rc=1
  rm -rf "$DIR" || rc=1
  exit $rc ;;
*) echo "usage: scripts/ci-certificate.sh import | apple | check <archive> | remove" >&2; exit 2 ;;
esac
