#!/usr/bin/env bash
# The SSH library in Packages/NIOSSH is a copy of apple/swift-nio-ssh with our patches
# (Packages/NIOSSH/PATCHES.md).
#
#   scripts/check-nio-ssh.sh         takes upstream at its commit, applies the patches, and fails
#                                    when the result isn't what the package holds
#   scripts/check-nio-ssh.sh --news  prints what upstream has that the app doesn't: releases and
#                                    security advisories of every package the app gets through it,
#                                    and patches that were merged or changed. Prints nothing when
#                                    there is nothing. Needs gh, signed in, and jq.
#
# Runs in CI: bash and git are all the check needs.
set -euo pipefail
cd "$(dirname "$0")/.."

TAG=0.15.5
COMMIT=e5c5ca7f3a57d8a5361e8c773c9ef98d8db3ca7e
# The pull requests two patches come from, with the commit each was taken at.
PULLS="273:f1a781868902ba5e6e292a54b3d987d0872b2d14 235:6baa1197336d3aa28ff986e79494c62e8fd1bc19"
# Advisories up to this day were read, and the versions used have the fix of each that names them.
READ_UNTIL=2026-12-27

if [ "${1:-}" = --news ]; then
  release() { gh api "repos/apple/$1/releases/latest" --jq .tag_name; }
  advisories() {
    gh api --paginate "repos/apple/$1/security-advisories?per_page=100" --jq ".[] | select(.published_at > \"$READ_UNTIL\")
      | \"- **$1** advisory [\(.ghsa_id)](\(.html_url)), \(.severity): \(.summary) (affects \([.vulnerabilities[].vulnerable_version_range] | join(\", \")))\""
  }
  new=$(release swift-nio-ssh)
  [ "$new" = "$TAG" ] || echo "- **swift-nio-ssh** $new is out. The copy is of $TAG."
  advisories swift-nio-ssh
  # On its own, where its failure ends the script: a list that can't be read isn't one with no news.
  packages=$(jq -er '.pins | select(length > 0)[] | "\(.identity) \(.state.version // error("no version"))"' Packages/RexSSH/Package.resolved)
  while read -r name version; do
    new=$(release "$name")
    [ "$new" = "$version" ] || echo "- **$name** $new is out. The app has $version."
    advisories "$name"
  done <<<"$packages"
  for pull in $PULLS; do
    now=$(gh api "repos/apple/swift-nio-ssh/pulls/${pull%%:*}" --jq 'if .merged then "merged" elif .state == "closed" then "closed" else .head.sha end')
    [ "$now" = "${pull#*:}" ] || echo "- swift-nio-ssh pull request ${pull%%:*}, which a patch is from, is now at: $now"
  done
  exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git init -q "$tmp"
git -C "$tmp" fetch -q --depth 1 https://github.com/apple/swift-nio-ssh.git "$COMMIT"
git -C "$tmp" checkout -q FETCH_HEAD
for patch in "$PWD"/Packages/NIOSSH/patches/*.patch; do git -C "$tmp" apply --whitespace=nowarn "$patch"; done
for path in Sources/NIOSSH Tests/NIOSSHTests LICENSE.txt; do
  diff -r "$tmp/$path" "Packages/NIOSSH/$path" || {
    echo "Packages/NIOSSH/$path is not swift-nio-ssh $TAG with our patches: put the change into a patch"
    exit 1
  }
done
# The licence asks for a word in each file of theirs that we changed (Apache-2.0 §4b).
git -C "$tmp" diff --name-only -z --diff-filter=M | while IFS= read -r -d '' file; do
  grep -q '^// Changed for Pteron: ' "$tmp/$file" || {
    echo "$file is changed and doesn't say so"
    exit 1
  }
done
echo "Packages/NIOSSH is swift-nio-ssh $TAG with $(find Packages/NIOSSH/patches -name '*.patch' | wc -l | tr -d ' ') patches"
