#!/bin/zsh
# Runs capture.py on a build Mac and brings the pictures back to build/store/raw (previews to build/store/clips).
# Fresh simulators index themselves for minutes, which is too much for the Mac that runs Rex.
# usage: scripts/store/capture.sh <Pteron.app> [capture id or prefix…]
#   STORE_HOST    the ssh host (default macdesk), or "local"
#   STORE_SCRIPT  capture.py (default) or record.py
set -euo pipefail
APP=${1:?the path of a Debug simulator build of Pteron.app}; shift
APP=${APP:A}
cd ${0:A:h:h:h}
HOST=${STORE_HOST:-macdesk} RUN=${STORE_SCRIPT:-capture.py} DIR=rexduo-build-storeart
if [[ $HOST == local ]]; then exec python3 scripts/store/$RUN $APP "$@"; fi
# Another project asked for that Mac to itself in the last 3 hours: use the other one.
if [[ -n $(ssh $HOST "find /tmp/ -maxdepth 1 -name 'plain-priority.*' -mmin -180") ]]; then
  echo "capture.sh: $HOST is reserved (/tmp/plain-priority.*); set STORE_HOST to the other build Mac" >&2
  exit 75
fi
ssh $HOST "mkdir -p $DIR/scripts"
trap 'ssh $HOST "rm -rf $DIR"' EXIT
rsync -a --delete scripts/store $HOST:$DIR/scripts/
rsync -a --delete $APP $HOST:$DIR/
# One of the two slots the projects on that Mac share, for the whole run. 75: both are taken.
while true; do
  for n in 1 2; do
    rc=0
    ssh $HOST "/usr/bin/lockf -s -t 0 -k /tmp/plain-sim-$n.lock zsh -lc 'python3 $DIR/scripts/store/$RUN $DIR/Pteron.app $*'" || rc=$?
    (( rc == 75 )) && continue
    mkdir -p build/store
    for kind in raw clips; do
      ssh $HOST "[ -d $DIR/build/store/$kind ]" && rsync -a $HOST:$DIR/build/store/$kind build/store/
    done
    exit $rc
  done
  sleep 20
done
