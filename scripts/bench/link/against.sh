#!/bin/zsh
# Measures another checkout's RexKit on the slow link and prints the difference to the baseline.
#
#   scripts/bench/link/against.sh <worktree> <baseline folder> [run.mjs's options, as --runs 3 --only launch:colour]
#
# It runs this checkout's harness, server and proxy with that worktree's Packages/RexKit, on this
# Mac, without the app: 3g, 3 runs of each scenario, about 7 minutes. It sees what RexKit does
# (sockets, handshakes, compression, streams), not what the app's own code asks for and when
# (`ServerConnection`): the harness has that order written down. The app's half is app.mjs.
# It waits for a load under 10, 15 minutes at most, and leaves nothing but the results, whose folder it prints.
# The baseline is a results folder of run.mjs; the new results go beside it.
set -euo pipefail
here=${0:A:h}
[[ $# -ge 2 && -d $1/Packages/RexKit && -d $2 ]] || { sed -n '2,14p' $0 | sed 's/^# \{0,1\}//'; exit 2; }
tree=${1:A}; base=${2:A}; shift 2
tmp=$(mktemp -d /tmp/link-XXXXXX); out=${LINK_OUT:-${base:h}/${tree:t}-$(date +%m%d-%H%M)}
cleanup() { [[ -f $tmp/rex/pid ]] && node $here/server.mjs stop $tmp/rex; rm -rf $tmp; }
trap cleanup EXIT; trap 'exit 130' INT TERM
for i in {1..90}; do (( $(sysctl -n vm.loadavg | awk '{print $2}') < 10 )) && break; (( i < 90 )) || { echo "the load stays over 10" >&2; exit 1; }; sleep 10; done
REXKIT=$tree/Packages/RexKit nice swift build -c release --package-path $here/Harness --scratch-path $tmp/build > $tmp/build.log 2>&1 || { grep error $tmp/build.log >&2; exit 1; }
harness=$(find $tmp/build -name linkharness -type f -perm +111 | head -1)
node $here/server.mjs start $tmp/rex > /dev/null
node $here/run.mjs --rex $tmp/rex --harness $harness --out $out --profiles 3g --runs 3 "$@" >&2
echo "results: $out" >&2
node $here/compare.mjs $base $out
