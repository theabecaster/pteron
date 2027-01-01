#!/bin/zsh
# Measures another checkout's RexKit against a first one's on the same links, run by run in turns, and prints
# the difference. Ends with 1 when any cell is worse or a letter arrived twice.
#
#   scripts/bench/link/against.sh <dev checkout> <new checkout> <results folder> [run.mjs's options, as --runs 7 --profiles fast]
#   scripts/bench/link/against.sh <dev checkout> - <results folder> [options]      the first one alone: a baseline, no comparison
#
# It builds this checkout's harness with each one's Packages/RexKit and runs them on this Mac, without the
# app, each run with a server and a proxy of its own. It sees what RexKit does (sockets, handshakes, compression, streams,
# what becomes of a key), not what the app's own code asks for and when (`ServerConnection`): the harness has that order
# written down. The app's half is app.mjs.
# Without options: 3g, and 5 runs of launches, switches and keys. What a weak link needs, and what a good one must not lose:
#   against.sh … --only faults --profiles 3g,3gl10,3gl20,3gl30,edge,k64,fast --jobs 8
#   against.sh … --runs 7 --profiles fast,none
# It waits for a load under 10 (LINK_LOAD), 15 minutes at most, and leaves nothing but the results, in `dev` and `new`.
# The same command goes on after a stop.
set -euo pipefail
here=${0:A:h}
[[ $# -ge 3 && -d $1/Packages/RexKit && ( $2 = - || -d $2/Packages/RexKit ) ]] || { sed -n '2,18p' $0 | sed 's/^# \{0,1\}//'; exit 2; }
typeset -A tree; tree[dev]=${1:A}; [[ $2 = - ]] || tree[new]=${2:A}; out=${3:A}; shift 3
tmp=$(mktemp -d /tmp/linkb-XXXXXX); pid=
cleanup() { [[ -z $pid ]] || { kill $pid 2>/dev/null && wait $pid || true; }; rm -rf $tmp; }
trap cleanup EXIT; trap 'exit 130' INT TERM HUP
for i in {1..90}; do (( $(sysctl -n vm.loadavg | awk '{print $2}') < ${LINK_LOAD:-10} )) && break; (( i < 90 )) || { echo "the load stays high" >&2; exit 1; }; sleep 10; done
harness=()
for name in ${(ok)tree}; do
  REXKIT=$tree[$name]/Packages/RexKit nice swift build -c release --package-path $here/Harness --scratch-path $tmp/$name > $tmp/$name.log 2>&1 || { grep error: $tmp/$name.log >&2; exit 1; }
  cp $(find $tmp/$name -name linkharness -type f -perm +111 | head -1) $tmp/harness-$name; rm -rf $tmp/$name
  harness+=$name=$tmp/harness-$name
done
node $here/run.mjs --harness ${(j:,:)harness} --out $out --profiles 3g "$@" >&2 & pid=$!
wait $pid; pid=
[[ -z ${tree[new]:-} ]] || node $here/compare.mjs $out/dev $out/new
