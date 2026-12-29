#!/bin/bash
# Makes a release of the root program in Root/dist. Publishes nothing, signs nothing.
#
#   pteron-root-x86_64, pteron-root-aarch64   static programs (musl), one file each
#   setup-x86_64.txt, setup-aarch64.txt       the line that the person runs as administrator
#                                             (setup.txt) with that file's SHA-256 in it. The app
#                                             holds both, word for word
#   licences.txt                              the notices of what the programs are built with. Each
#                                             program also carries them (pteron-root --licences)
#   build.txt                                 version, commit, the test run, and both SHA-256
#
# It builds nothing. The programs are the files that root.yml built for the commit that is checked
# out, and that every test of that run started. The newest run of the commit has to be green, and
# no run may have failed after it. A run for a pull request tests a merge and not the commit, so
# it can't be the one, but it counts if it failed. To get a run:
# gh workflow run root.yml --ref <branch>
#
# Needs gh and jq.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repository="${REPOSITORY:-theabecaster/pteron}"
dist="$here/dist"
die() { echo "error: $*" >&2; exit 1; }
[[ $# == 0 ]] || die "package.sh takes no options"
for tool in gh jq unzip file; do command -v "$tool" >/dev/null || die "$tool not found"; done

commit="$(git -C "$here" rev-parse HEAD)"
[[ -z "$(git -C "$here" status --porcelain -- . ../.github/workflows/root.yml)" ]] || die "Root/ has changes that are not in a commit"

# By the time of the last start, so that a run that was started again counts from then.
runs="$(gh api "repos/$repository/actions/workflows/root.yml/runs?head_sha=$commit&per_page=100")" || die "can't ask GitHub for the runs of root.yml"
runs="$(jq --arg commit "$commit" '[.workflow_runs[] | select(.head_sha == $commit)] | sort_by(.run_started_at)' <<< "$runs")"
run="$(jq '[.[] | select(.event == "push" or .event == "workflow_dispatch")] | last // empty' <<< "$runs")"
[[ -n "$run" ]] || die "root.yml has no run for commit $commit"
url="$(jq -r .html_url <<< "$run")"
[[ "$(jq -r .status <<< "$run")" == completed ]] || die "the newest run of commit $commit hasn't ended: $url"
[[ "$(jq -r .conclusion <<< "$run")" == success ]] || die "the newest run of commit $commit isn't green: $url"
failed="$(jq -r --argjson run "$run" '[.[] | select(.run_started_at >= $run.run_started_at and .status == "completed"
  and (.conclusion | IN("success", "cancelled", "skipped", "neutral") | not))][0].html_url // ""' <<< "$runs")"
[[ -z "$failed" ]] || die "a run of commit $commit failed after its green one: $failed"

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
artifacts="$(gh api "repos/$repository/actions/runs/$(jq -r .id <<< "$run")/artifacts?per_page=100")" || die "can't ask GitHub for the files of $url"
mkdir "$stage/dist"
version="$(sed -n 's/^version = "\(.*\)"/\1/p' "$here/Cargo.toml" | head -1)"
cp "$here/licences.txt" "$stage/dist/"
{ echo "version $version"; echo "commit $commit"; echo "tested $url"; } > "$stage/dist/build.txt"
for arch in x86_64 aarch64; do
  name="pteron-root-$arch"
  read -r id digest < <(jq -r --arg name "box-$arch" '[.artifacts[] | select(.name == $name and (.expired | not))] | sort_by(.created_at) | last // empty | "\(.id) \(.digest)"' <<< "$artifacts") \
    || die "GitHub no longer has the files of $url. Start a new run"
  gh api "repos/$repository/actions/artifacts/$id/zip" > "$stage/$arch.zip" || die "can't get $name from $url"
  # The tests started the same file: download-artifact fails if this hash is another.
  [[ "sha256:$(shasum -a 256 "$stage/$arch.zip" | cut -c 1-64)" == "$digest" ]] || die "$name isn't what the run built: its SHA-256 is another"
  unzip -q "$stage/$arch.zip" pteron-root -d "$stage/$arch"
  file "$stage/$arch/pteron-root" | grep -E 'static(ally|-pie)? linked' | grep -qE "$([[ $arch == aarch64 ]] && echo aarch64 || echo x86-64)" || die "$name isn't a static program for $arch"
  install -m 0755 "$stage/$arch/pteron-root" "$stage/dist/$name"
  hash="$(shasum -a 256 "$stage/dist/$name" | cut -c 1-64)"
  echo "$hash  $name" >> "$stage/dist/build.txt"
  sed -e "s/<sha256>/$hash/" -e "s/<arch>/$arch/" "$here/setup.txt" > "$stage/dist/setup-$arch.txt"
  if grep -q '[<>]' "$stage/dist/setup-$arch.txt"; then die "setup.txt has a place that wasn't filled in"; fi
done
rm -rf "$dist"
mv "$stage/dist" "$dist"
cat "$dist/build.txt"
