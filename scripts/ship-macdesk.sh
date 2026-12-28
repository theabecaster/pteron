#!/bin/zsh -l
# Archive the app and upload it to App Store Connect. Runs on macdesk inside the GUI session
# (keychain unlocked), from a copy of the repo that already has the generated project:
# see docs/release.md. Usage: scripts/ship-macdesk.sh <build-number>
# DEST=export writes build/export/Pteron.ipa and uploads nothing.
# ASC_AUTH_KEY (a .p8 file), ASC_AUTH_KEY_ID and ASC_AUTH_ISSUER sign through an App Store Connect
# API key instead of the Mac's Xcode account: the TestFlight workflow on GitHub's machines sets them,
# after scripts/ci-certificate.sh put the signing certificate in place.
# Exits non-zero when any step fails. The log (build/ship.log) ends with "== done ... rc=0" only
# after a successful export or upload, and with "== <STEP>_FAILED" otherwise.
cd "${0:A:h}/.." || exit 1
# The build number has no default: one that App Store Connect already has would cost a whole
# archive and upload before it is refused.
if [[ $# -ne 1 || ! "$1" =~ '^[0-9]+(\.[0-9]+){0,2}$' ]]; then
  echo "usage: scripts/ship-macdesk.sh <build-number>   (such as 42 or 1.2.3; higher than the last upload)" >&2
  exit 2
fi
BUILD=$1
# xcodebuild, or a stand-in when the script itself is being tested.
XCODEBUILD=${XCODEBUILD:-xcodebuild}
AUTH=()
if [[ -n ${ASC_AUTH_KEY:-} ]]; then
  [[ -f $ASC_AUTH_KEY && -n ${ASC_AUTH_KEY_ID:-} && -n ${ASC_AUTH_ISSUER:-} ]] \
    || { echo "ship-macdesk.sh: ASC_AUTH_KEY needs the key file, ASC_AUTH_KEY_ID and ASC_AUTH_ISSUER" >&2; exit 2; }
  AUTH=(-authenticationKeyPath "$ASC_AUTH_KEY" -authenticationKeyID "$ASC_AUTH_KEY_ID" -authenticationKeyIssuerID "$ASC_AUTH_ISSUER")
fi
# The copy must hold the libghostty-vt framework for this tree's pins (scripts/sync-macdesk.sh
# sends it). Checked before the log redirect so the reason reaches the caller.
scripts/check-ghostty.sh || { echo "ship-macdesk.sh: run scripts/sync-macdesk.sh from a checkout with a current framework, then retry" >&2; exit 1; }
# App Store review rejects binaries that import private system symbols (ITMS-90338). Checked
# here on the framework, so a bad one costs no archive, and below on the archived app.
scripts/check-symbols.sh Vendor/GhosttyVt.xcframework || { echo "ship-macdesk.sh: the framework references non-public symbols; nothing was archived" >&2; exit 1; }
LOG=build/ship.log
mkdir -p build
exec > $LOG 2>&1
echo "== start $(date) build $BUILD"
rm -rf build/Pteron.xcarchive build/export
# Each xcodebuild's own status is taken from the pipe: the filter after it always succeeds.
$XCODEBUILD -project Pteron.xcodeproj -scheme Pteron -configuration Release -xcconfig scripts/release.xcconfig \
  -destination "generic/platform=iOS" -derivedDataPath build/dd \
  -allowProvisioningUpdates $AUTH \
  CURRENT_PROJECT_VERSION=$BUILD -archivePath build/Pteron.xcarchive archive | grep -E "error:|ARCHIVE|warning: .*sign"
rc=$pipestatus[1]
if (( rc != 0 )) || [[ ! -d build/Pteron.xcarchive ]]; then echo "== ARCHIVE_FAILED $(date) rc=$rc"; exit 1; fi
# The binary Apple will scan. Nothing is exported or uploaded if it imports a private symbol.
scripts/check-symbols.sh build/Pteron.xcarchive || { echo "== SYMBOLS_FAILED"; exit 1; }
# The export takes the entitlements from the archive, and would leave out a missing one silently.
scripts/check-entitlements.sh build/Pteron.xcarchive || { echo "== ENTITLEMENTS_FAILED"; exit 1; }
# With the API key, xcodebuild may make a certificate when it doesn't accept the one it was given.
if [[ ${GITHUB_ACTIONS:-} == true ]]; then
  scripts/ci-certificate.sh check build/Pteron.xcarchive || { echo "== CERTIFICATE_FAILED"; exit 1; }
fi
cat > build/ExportOptions.plist <<P
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>
<key>method</key><string>app-store-connect</string><key>destination</key><string>${DEST:-upload}</string>
<key>teamID</key><string>R2PVQ496X7</string><key>signingStyle</key><string>automatic</string>
<key>uploadSymbols</key><true/><key>manageAppVersionAndBuildNumber</key><false/>
<key>testFlightInternalTestingOnly</key><false/></dict></plist>
P
PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH $XCODEBUILD -exportArchive -archivePath build/Pteron.xcarchive -exportOptionsPlist build/ExportOptions.plist \
  -exportPath build/export -allowProvisioningUpdates $AUTH 2>&1 | tail -25
rc=$pipestatus[1]
if (( rc != 0 )); then echo "== EXPORT_FAILED $(date) rc=$rc"; exit 1; fi
if [[ "${DEST:-upload}" == export && ! -f build/export/Pteron.ipa ]]; then echo "== EXPORT_FAILED $(date) no build/export/Pteron.ipa"; exit 1; fi
echo "== done $(date) rc=0"
