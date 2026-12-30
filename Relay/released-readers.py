#!/usr/bin/env python3
"""Checks that the release-list readers the tests run are the ones released Beacons run.

    released-readers.py [--remote <name>] <crate folder>

`update::tests::released_beacons_take_the_release_list` (release.sh runs it on every list it
writes) reads a list with two readers: `released::Manifest::parse`, a copy of the reader of the
Beacons released so far, and this Beacon's own `Manifest::parse`. That proves something about
the Beacons in the field only while each released tag's reader is one of those two, letter for
letter, and the functions both share are still the released ones. This reads each tag's
`Relay/src/update.rs` and `Relay/src/util.rs` from git and says so, or names what differs.

Compared, with comment lines and spacing left out: `Manifest::parse` (against the copy and this
Beacon's own), and `release_url_ok`, `key_from_base64`, `Version::parse`, `clip`,
`RELEASE_PREFIX`, `MAX_ASSET`, `parse_iso8601` and `Json::str` (against this Beacon's own, which
the copy calls). The ones before 0.3.0 had no list.

Every released version is checked, and a missing one fails the check: a checkout that has only
some of the tags proves nothing about the others. Released are the versions in RELEASED below,
every helper-v<version> tag here, and with `--remote <name>` every one that remote has (`git
ls-remote`), whose tag here must then be the remote's. release.sh passes `--remote origin` to a
run that publishes. Fetch the tags first (`git fetch --tags`); add each version to RELEASED as it
is published.
"""
import re
import subprocess
import sys

FIRST = (0, 3, 0)
# Every version published so far. A tag here or on the remote adds to it; nothing takes away.
RELEASED = ["0.3.0", "0.3.1", "0.4.0", "0.5.0", "0.6.0", "0.7.0", "0.8.0", "0.9.0", "0.10.0", "0.11.0", "0.12.0", "0.12.1", "0.13.0", "0.14.0", "0.14.1", "0.14.2"]
TAG = re.compile(r"helper-v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")


def git(crate, *args):
    return subprocess.run(["git", "-C", crate, *args], check=True, capture_output=True, text=True).stdout


def block(text, start, after=0):
    """The lines of the item whose first line matches `start`, found at or after `after`, to the
    line that closes it at the same indent (a one-line item is that line). None when absent."""
    lines = text.split("\n")
    pos = 0
    for i, line in enumerate(lines):
        if pos >= after and re.search(start, line):
            indent = len(line) - len(line.lstrip())
            if not line.rstrip().endswith("{"):
                return normal([line])
            for j in range(i + 1, len(lines)):
                if lines[j].rstrip() == " " * indent + "}":
                    return normal(lines[i : j + 1])
            return None
        pos += len(line) + 1
    return None


def normal(lines):
    kept = [l.strip() for l in lines if l.strip() and not l.strip().startswith("//")]
    return "\n".join(kept)


ITEMS = {
    "release_url_ok": r"^pub fn release_url_ok\(",
    "key_from_base64": r"^fn key_from_base64\(",
    "Version::parse": r"^    pub fn parse\(s: &str\) -> Option<Version>",
    "clip": r"^fn clip\(",
    "RELEASE_PREFIX": r"^pub const RELEASE_PREFIX:",
    "MAX_ASSET": r"^pub const MAX_ASSET:",
}
UTIL = {
    "parse_iso8601": r"^pub fn parse_iso8601\(",
    "Json::str": r"^    fn str\(&self, k: &str\) -> Option<&str> \{",
}
PARSE = r"^\s*pub fn parse\(data: &\[u8\]\) -> Result<Manifest, String>"


def version_of(tag):
    """The version of a helper-v<version> tag as numbers, or None for any other name."""
    m = TAG.fullmatch(tag)
    return tuple(map(int, m.groups())) if m else None


def remote_tags(crate, remote):
    """The remote's helper-v tags: name to the object the tag names, as `git ls-remote` says."""
    try:
        listed = git(crate, "ls-remote", "--tags", "--refs", remote, "refs/tags/helper-v*")
    except subprocess.CalledProcessError as e:
        sys.exit(f"released-readers: could not list the tags of {remote} (git ls-remote): {e.stderr.strip()}")
    tags = {}
    for line in listed.splitlines():
        sha, _, ref = line.partition("\t")
        tags[ref.removeprefix("refs/tags/")] = sha
    return tags


def released_tags(crate, remote):
    """Every released tag, oldest first. Exits naming what is missing: a version of RELEASED or
    of the remote with no tag here, or a tag here that is not the remote's."""
    local = git(crate, "tag", "-l", "helper-v*").split()
    wanted = {f"helper-v{v}" for v in RELEASED} | set(local)
    problems = []
    if remote:
        theirs = remote_tags(crate, remote)
        wanted |= set(theirs)
        for tag, sha in sorted(theirs.items()):
            if tag in local and git(crate, "rev-parse", f"refs/tags/{tag}").strip() != sha:
                problems.append(f"{tag} here is not {remote}'s (git fetch --tags --force)")
    tags = sorted((version_of(t), t) for t in wanted if version_of(t) and version_of(t) >= FIRST)
    missing = [t for _, t in tags if t not in local]
    if missing:
        problems.append(f"no tag here for {', '.join(missing)} (git fetch --tags)")
    if problems:
        print("released-readers: every released Beacon is checked, and these can't be:", file=sys.stderr)
        for p in problems:
            print(f"  {p}", file=sys.stderr)
        sys.exit(1)
    return tags


def main():
    args = sys.argv[1:]
    remote = None
    if args[:1] == ["--remote"] and len(args) == 3:
        remote, args = args[1], args[2:]
    if len(args) != 1:
        sys.exit(__doc__)
    crate = args[0]
    here = open(f"{crate}/src/update.rs").read()
    here_util = open(f"{crate}/src/util.rs").read()
    tests_at = here.find("\n    mod released {")
    if tests_at < 0:
        sys.exit("released-readers: src/update.rs has no `mod released` in its tests")
    readers = {"this Beacon's": block(here, PARSE), "the released copy's": block(here, PARSE, tests_at)}
    if None in readers.values():
        sys.exit("released-readers: Manifest::parse was not found in src/update.rs")
    own = {name: block(here, rx) for name, rx in ITEMS.items()}
    own.update({name: block(here_util, rx) for name, rx in UTIL.items()})
    tags = released_tags(crate, remote)
    problems = []
    for _, tag in sorted(tags):
        try:
            text = git(crate, "show", f"{tag}:Relay/src/update.rs")
            util = git(crate, "show", f"{tag}:Relay/src/util.rs")
        except subprocess.CalledProcessError:
            problems.append(f"{tag}: its Relay/src/update.rs or util.rs can't be read")
            continue
        theirs = block(text, PARSE)
        if theirs not in readers.values():
            problems.append(f"{tag}: Manifest::parse is neither this Beacon's nor the released copy's (update.rs, mod released)")
        for name, rx in ITEMS.items():
            if block(text, rx) != own[name]:
                problems.append(f"{tag}: {name} differs from this Beacon's")
        for name, rx in UTIL.items():
            if block(util, rx) != own[name]:
                problems.append(f"{tag}: {name} (util.rs) differs from this Beacon's")
    if problems:
        print("released-readers: the readers the tests run are not the released ones:", file=sys.stderr)
        for p in problems:
            print(f"  {p}", file=sys.stderr)
        sys.exit(1)
    print(f"    The readers of {', '.join(tag for _, tag in sorted(tags))} are the ones the check runs.")


if __name__ == "__main__":
    main()
