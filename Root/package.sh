#!/bin/bash
# Builds the root program for a release into Root/dist. Publishes nothing, signs nothing.
#
#   pteron-root-x86_64, pteron-root-aarch64   static programs (musl), one file each
#   setup-x86_64.txt, setup-aarch64.txt       the line that the person runs as administrator
#                                             (setup.txt) with that file's SHA-256 in it. The app
#                                             holds both, word for word
#   licences.txt                              the notices of what the programs are built with. Each
#                                             program also carries them (pteron-root --licences)
#   build.txt                                 version, commit, the test run, and both SHA-256
#
# It builds the commit that is checked out, from git and not from the folder, and only if
# root.yml was green for exactly that commit: TestFlight doesn't wait for that workflow, so
# nothing else would notice. A run for a pull request doesn't count, because it tests a merge and
# not the commit. To get a run:  gh workflow run root.yml --ref <branch>
#
# Needs Rust with both musl targets, cargo-zigbuild, zig (ZIG, or zig on PATH) and gh.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repository="${REPOSITORY:-theabecaster/pteron}"
dist="$here/dist"
die() { echo "error: $*" >&2; exit 1; }
[[ $# == 0 ]] || die "package.sh takes no options"
command -v cargo >/dev/null || export PATH="/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH"
[[ -n "${ZIG:-}" ]] && export PATH="$(dirname "$ZIG"):$PATH"
for tool in cargo cargo-zigbuild zig gh python3; do command -v "$tool" >/dev/null || die "$tool not found"; done

commit="$(git -C "$here" rev-parse HEAD)"
[[ -z "$(git -C "$here" status --porcelain -- . ../.github/workflows/root.yml)" ]] || die "Root/ has changes that are not in a commit"
run="$(gh api "repos/$repository/actions/workflows/root.yml/runs?head_sha=$commit&per_page=100" \
  --jq "[.workflow_runs[] | select(.head_sha == \"$commit\" and .conclusion == \"success\" and (.event == \"push\" or .event == \"workflow_dispatch\"))][0].html_url // \"\"")" \
  || die "can't ask GitHub for the runs of root.yml"
[[ -n "$run" ]] || die "root.yml has no green run for commit $commit"

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
git -C "$here/.." archive "$commit" Root Relay/third-party-licenses.py | tar -x -C "$stage"
cd "$stage/Root"
python3 licences.py --check
version="$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)"
# Panic messages carry source paths, which start in this Mac's home folder and name its user.
remap="--remap-path-prefix=$HOME=~ --remap-path-prefix=$stage=~ --remap-path-prefix=/private$stage=~"
CARGO_TARGET_DIR="$stage/target" CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="$remap" CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="$remap" \
  cargo zigbuild --release --locked --bin pteron-root --target x86_64-unknown-linux-musl --target aarch64-unknown-linux-musl

rm -rf "$dist"
mkdir "$dist"
cp licences.txt "$dist/"
{ echo "version $version"; echo "commit $commit"; echo "tested $run"; } > "$dist/build.txt"
for arch in x86_64 aarch64; do
  name="pteron-root-$arch"
  file "$stage/target/$arch-unknown-linux-musl/release/pteron-root" | grep -qE 'static(ally|-pie)? linked' || die "$name isn't static"
  if grep -qaF "$HOME" "$stage/target/$arch-unknown-linux-musl/release/pteron-root"; then die "$name names this Mac's home folder"; fi
  install -m 0755 "$stage/target/$arch-unknown-linux-musl/release/pteron-root" "$dist/$name"
  hash="$(shasum -a 256 "$dist/$name" | cut -c 1-64)"
  echo "$hash  $name" >> "$dist/build.txt"
  sed -e "s/<sha256>/$hash/" -e "s/<arch>/$arch/" setup.txt > "$dist/setup-$arch.txt"
  if grep -q '[<>]' "$dist/setup-$arch.txt"; then die "setup.txt has a place that wasn't filled in"; fi
done
cat "$dist/build.txt"
