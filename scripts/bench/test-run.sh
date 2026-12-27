#!/bin/zsh
# Checks that run.sh keeps the results of runs with --args apart from the others, so neither is
# skipped for the other's. No simulator and no build: xcrun and node are stand-ins.
set -euo pipefail
here=${0:A:h}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/data/Documents/perf" "$tmp/dd/Build/Products/Release-iphonesimulator/Pteron.app"
cat > "$tmp/bin/xcrun" <<EOF
#!/bin/zsh
case \$2 in
  get_app_container) echo "$tmp/data" ;;
  launch) echo "\$@" > "$tmp/data/Documents/perf/\$6.json" ;;
esac
EOF
print '#!/bin/sh\nexit 0' > "$tmp/bin/node"
chmod +x "$tmp/bin/xcrun" "$tmp/bin/node"
run() { PATH="$tmp/bin:$PATH" BENCH_DD="$tmp/dd" BENCH_LOAD_FLOOR=100000 "$here/run.sh" sim --skip-build --runs 1 --only claude --out "$tmp/out" "$@" >/dev/null 2>&1; }
fail() { echo "test-run.sh: $1" >&2; exit 1; }

run
run --args "-terminalFont Menlo-Regular"
plain="$tmp/out/results/claude__1.json"
menlo="$tmp/out/results--terminalFont_Menlo-Regular/claude__1.json"
[[ -f $plain ]] || fail "no result for the plain run"
grep -q terminalFont "$plain" && fail "the plain run's result was replaced"
[[ -f $menlo ]] || fail "the run in Menlo was skipped"
grep -q -- "-terminalFont Menlo-Regular" "$menlo" || fail "the run in Menlo wasn't in Menlo"
# --fresh starts over what it runs, and only that.
run --fresh
[[ -f $menlo ]] || fail "--fresh of the plain runs deleted Menlo's"
echo "test-run.sh: passed"
