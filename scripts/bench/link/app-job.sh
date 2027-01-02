#!/bin/zsh
# One batch of the app's half of the slow link benchmark on a build Mac: the build (skipped when
# LINK_APP names a finished Pteron.app), a simulator and a Rex server of its own, both deleted at the end.
#
#   scripts/bench/link/app-job.sh <content folder> <results folder> [app.mjs's options, as --runs 5 --only first]
#
# LINK_ROOT: the checkout to build, this one without it. LINK_SAVE=<file.tgz>: keeps the built app there.
# <content folder>: `node server.mjs content <folder>`, made where the repository's history is.
# Free of other work: the simulator is named pteron-fast-bench (LINK_SIM=<lane>: pteron-<lane>), the server listens on a socket in a
# temporary folder, and nothing here names the computer's own Rex server.
set -euo pipefail
here=${0:A:h}; root=${LINK_ROOT:-${here:h:h:h}}
[[ $# -ge 2 && -f $1/colour.txt ]] || { sed -n '2,12p' $0 | sed 's/^# \{0,1\}//'; exit 2; }
content=${1:A}; out=${2:A}; shift 2
export REX_BIN=${REX_BIN:-$HOME/.local/bin/rex}
unset REX_SERVER REX_BLOCK REX_APP 2>/dev/null || true
app=${LINK_APP:-$root/build/dd-link/Build/Products/Release-iphonesimulator/Pteron.app}
tmp=$(mktemp -d /tmp/plink-XXXXXX); sim=
cleanup() {
  [[ -n $sim ]] && { xcrun simctl shutdown $sim >/dev/null 2>&1 || true; xcrun simctl delete $sim >/dev/null 2>&1 || true; }
  [[ -f $tmp/rex/pid ]] && node $here/server.mjs stop $tmp/rex
  rm -rf $tmp
}
trap cleanup EXIT; trap 'exit 130' INT TERM HUP
mkdir -p $out
if [[ -z ${LINK_APP:-} ]]; then
  echo "building"; mkdir -p $root/build
  (cd $root && xcodebuild -project Pteron.xcodeproj -scheme Pteron -configuration Release -xcconfig scripts/release.xcconfig \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath build/dd-link -jobs 6 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) BENCH' build) > $root/build/link-build.log 2>&1 \
    || { grep -aE 'error: ' $root/build/link-build.log | head -20; tail -5 $root/build/link-build.log; exit 1; }
fi
[[ -z ${LINK_SAVE:-} ]] || tar czf $LINK_SAVE -C ${app:h} ${app:t}
$REX_BIN version | tee $out/rex-version.txt
{ sw_vers; sysctl -n machdep.cpu.brand_string; } > $out/machine.txt
node $here/server.mjs start $tmp/rex $content > /dev/null
node $here/server.mjs facts $tmp/rex $out
runtime=$(xcrun simctl list runtimes | grep -oE 'com.apple.CoreSimulator.SimRuntime.iOS-27-[0-9]+$' | tail -1)
sim=$(xcrun simctl create pteron-${LINK_SIM:-fast-bench} com.apple.CoreSimulator.SimDeviceType.iPhone-17 $runtime)
xcrun simctl bootstatus $sim -b > /dev/null
for i in {1..18}; do (( $(sysctl -n vm.loadavg | awk '{print $2}') < 10 )) && break; sleep 10; done
echo "load $(sysctl -n vm.loadavg)" | tee $out/load.txt
node $here/app.mjs --sim $sim --app $app --rex $tmp/rex --out $out "$@"
xcrun simctl io $sim screenshot $out/last.png >/dev/null 2>&1 || true
echo "load $(sysctl -n vm.loadavg)" | tee -a $out/load.txt
