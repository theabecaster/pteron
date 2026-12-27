#!/bin/zsh
# Builds the App Store art into build/store/out: the header, the search image, the screenshots and
# the previews, then checks them. docs/release.md, Store art, says how to refresh it.
# usage: scripts/store/make.sh [--capture <Pteron.app>]
#   --capture   photograph and film the app first (a Debug simulator build), on STORE_HOST
set -euo pipefail
cd ${0:A:h:h:h}
if [[ ${1:-} == --capture ]]; then
  scripts/store/capture.sh ${2:?the path of a Debug simulator build of Pteron.app}
  STORE_SCRIPT=record.py scripts/store/capture.sh $2
elif (( $# )); then
  sed -n '2,6p' $0; exit 2
fi
[[ -d build/store/raw && -d build/store/clips ]] || { echo "make.sh: no captures yet, run it with --capture" >&2; exit 1; }
rm -rf build/store/out
python3 scripts/store/compose.py
# Given files: a new one needs a watchOS simulator runtime (docs/release.md).
mkdir -p build/store/out/watch && cp scripts/store/watch/*.png build/store/out/watch/
python3 scripts/store/preview.py
python3 scripts/store/check.py
