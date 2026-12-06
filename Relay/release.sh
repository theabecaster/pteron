#!/usr/bin/env bash
# Builds a Beacon release and, with --publish, puts it on GitHub.
#
#   Relay/release.sh                 # build, sign, notarize, write Relay/dist/release. Publishes nothing.
#   Relay/release.sh --skip-build    # reuse what Relay/package.sh already left in Relay/dist
#   Relay/release.sh --publish       # also create the GitHub releases (asks nothing: be sure)
#   Relay/release.sh --resign        # sign the current release list again with a new expiry date.
#                                    # Builds nothing. With --publish, uploads the list and install.sh.
#   Relay/release.sh --resign --disable port_share
#   Relay/release.sh --resign --enable port_share
#                                    # the same, and turn a feature off or back on in every Beacon
#                                    # that reads the list (below). Builds nothing.
#
# What a release is (the helper's updater, the phone app and setup.sh rely on every part):
#   - a GitHub release tagged helper-v<version> with the Mac app (zipped, three times), the two
#     Linux binaries, Windows's two programs (rex-duo-helper-windows-x86_64.exe, the console
#     program, and rex-duo-helper-windows-x86_64-run.exe, the background run), a signature beside
#     each Linux and Windows file, and install.ps1, Windows's installer (Relay/install.ps1,
#     unchanged). The Mac app is one signed,
#     notarized bundle in three zips, one for each folder name it has had:
#       Beacon-macOS.zip    holds it as "<name>.app", the manifest's macos-app entry, which the
#                           installer, the phone app and the helper's updater take;
#       Rex-DUO-Beacon.zip  holds it under the folder name of version 0.3.1, the manifest's
#                           macos-universal-beacon entry, which that version's updater reads;
#       Rex-DUO-Helper.zip  holds it under the folder name of version 0.3.0, the manifest's
#                           macos-universal entry, which that version's updater reads.
#     The three file names and the three entries stay for good: copies that shipped ask for
#     them by name. A bundle's folder name is no part of its code signature, and the app gives
#     itself its name once it runs (src/rename.rs). What it is called is asked of the bundle's
#     own binary (`rex-duo-helper brand`), which runs nothing else;
#   - the release tagged helper-latest, which only ever holds manifest.json, manifest.json.sig,
#     install.sh and install.ps1, so their addresses never change. install.sh is Relay/setup.sh under the name
#     people run it by, with two values written in: the release's version and the list's expiry
#     date. Run by hand on a Mac, it installs nothing older and nothing after that date. They
#     go into that copy only: Relay/setup.sh, which the app carries, is read and never changed.
#     The copy's SHA-256 is printed and written into docs/helper.md between the install-sha
#     markers, for people who check the script before they run it. Commit that with the release.
#
# The manifest (the release list) is signed as a file. A Linux or Windows file's signature covers
# the text
#   rex-duo-helper|<version>|<platform>|<sha256 of the file>
# so a signed file can't be served as another version or for another architecture. <platform>
# is the file's entry in the list: its name without `rex-duo-helper-` and `.exe`. Both are made
# with the ed25519 key at UPDATE_KEY (default ~/.config/rexduo/helper-update.key), which must be
# one of the two in Relay/update-key.pub: the primary key, or the recovery key. The Mac app is
# signed and notarized by package.sh; the helper checks that with macOS's own tools.
#
# The manifest also says:
#   min_version  helpers older than this are told they must update. Default: this release.
#                Set MIN_VERSION to an older version when this release still works with it:
#                until an installed helper has updated itself, which takes up to 12 hours,
#                every phone says of it that it needs an update.
#   disabled     the features turned off in every Beacon from 0.7.0 on, by name (Relay/README.md,
#                "Turning it off"; `port_share` is the one there is). A Beacon follows the newest
#                list it accepted that has the field; a list without it changes nothing, and a
#                Beacon that never saw one has everything on. Every list this script writes
#                starts from what the PUBLISHED list turns off: a release carries it over, and
#                --resign signs the published list. --disable <name> adds a name and --enable
#                <name> takes one out (each may be given more than once); --enable of the last
#                name leaves an empty list, which is what turns it back on. Beacons before
#                0.7.0, the app and setup.sh don't read it. release-list.py writes it.
#   windows_install_url, windows_install_sha256
#                the address of this release's install.ps1 (under helper-v<version>, never
#                helper-latest, so it can't change under the list) and its SHA-256. The phone
#                app's bootstrap checks the script against them before it runs it. Top-level
#                fields, not entries of "assets": released Beacons would take an entry as a
#                file of theirs. Every older reader leaves a field it doesn't know.
#   signed_at    beside disabled: when the list was signed, always later than the published
#                list says. A Beacon takes `disabled` only from a list signed after the one it
#                last took it from, so an older signed list played back can't turn anything
#                back on.
#
# The published list is downloaded with gh before anything is written, and its signature is
# checked against update-key.pub. PUBLISHED_LIST=<file> names a copy to use in its place, with
# its signature in <file>.sig, checked the same way; PUBLISHED_LIST=none says nothing is
# published yet (the first release). Neither goes with --publish.
#   expires_at   EXPIRES_DAYS from now (default 180). The helper, the app and setup.sh refuse
#                the list after that, so a list must be signed again (--resign) before then even
#                when nothing is released.
#   next_key     null, or with NEXT_KEY=<base64 of 32 bytes> a public key helpers trust from then
#                on. That is how the signing key is replaced: publish a list that names the new
#                key, signed with a key helpers already trust (the recovery key, if the primary
#                is the one being replaced), then sign with the new key.
#
# Before a list is signed, the readers of the Beacons in the field read it (check_readers):
# released-readers.py holds the reader the tests run to each released tag's (every released
# version: a tag that is missing here fails it, and with --publish so does one the release
# repository has that is not here), and
# `cargo test released_beacons_take_the_release_list` runs the list through it and through this
# Beacon's own. Either failing stops the run. READERS_CHECK=0 leaves it out of a run that
# publishes nothing; --publish always runs it. BEACON_CRATE (default: this folder) is the crate
# whose tests run it.
#
# Beside the release it writes Relay/dist/release/fixtures: the same list and one Linux
# signature, signed by a key made on the spot and thrown away, with that key's public half in
# test-key.pub. Tests of the app read them; they are never published.
#
# Needs: what package.sh needs, openssl 3 (OPENSSL, or Homebrew's), python3, git with the
# helper-v tags, cargo, and gh for --publish.
set -euo pipefail

cd "$(dirname "$0")"
# rustup's proxies, if cargo isn't already on PATH.
command -v cargo >/dev/null || export PATH="/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH"
BEACON_CRATE="${BEACON_CRATE:-$PWD}"
READERS_CHECK="${READERS_CHECK:-1}"

REPO="${REPO:-theabecaster/pteron}"
UPDATE_KEY="${UPDATE_KEY:-$HOME/.config/rexduo/helper-update.key}"
OPENSSL="${OPENSSL:-}"
PUBLISH=0
BUILD=1
RESIGN=0
PACKAGE_ARGS=()
# Feature names, each followed by a comma.
DISABLE=""
ENABLE=""

die() {
  echo "release: $*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --publish) PUBLISH=1 ;;
    --skip-build) BUILD=0 ;;
    --resign) RESIGN=1 ;;
    --no-notarize) PACKAGE_ARGS+=("--no-notarize") ;;
    --disable | --enable)
      [[ $# -ge 2 && "$2" =~ ^[a-z0-9_]{1,64}$ ]] || die "$1 takes a feature's name, such as port_share"
      if [[ "$1" == --disable ]]; then DISABLE+="$2,"; else ENABLE+="$2,"; fi
      shift
      ;;
    *) die "unknown option $1" ;;
  esac
  shift
done
[[ $PUBLISH -eq 1 && ${#PACKAGE_ARGS[@]} -gt 0 ]] && die "--publish needs a notarized build: the helper refuses to install any other"

if [[ -z "$OPENSSL" ]]; then
  for candidate in /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl openssl; do
    if command -v "$candidate" >/dev/null 2>&1 && "$candidate" pkeyutl -help 2>&1 | grep -q -- '-rawin'; then
      OPENSSL="$candidate"
      break
    fi
  done
fi
[[ -n "$OPENSSL" ]] || die "openssl 3 is needed (macOS's own is LibreSSL). Install it or set OPENSSL."

VERSION="$(sed -n 's/^version = "\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)"$/\1/p' Cargo.toml | head -n 1)"
[[ -n "$VERSION" ]] || die "no version in Cargo.toml"
TAG="helper-v$VERSION"
# The manifest lists files under the repository's earlier name, which GitHub redirects: Beacons
# 0.3.0 to 0.5.0 and the app accept only addresses under it (RELEASE_PREFIX in src/update.rs).
BASE="https://github.com/theabecaster/rexduo/releases/download"
MIN_VERSION="${MIN_VERSION:-$VERSION}"
[[ "$MIN_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "MIN_VERSION must look like 1.2.3"
NEXT_KEY="${NEXT_KEY:-}"
EXPIRES_DAYS="${EXPIRES_DAYS:-180}"
[[ "$EXPIRES_DAYS" =~ ^[1-9][0-9]{0,3}$ ]] || die "EXPIRES_DAYS must be a number of days from 1 to 9999"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The committed public keys, and that the signing key is one of them and setup.sh agrees.
committed_key() { sed -n "s/^$1[[:space:]][[:space:]]*\([A-Za-z0-9+\/=]*\)[[:space:]]*$/\1/p" update-key.pub; }
PRIMARY="$(committed_key primary)"
RECOVERY="$(committed_key recovery)"
[[ ${#PRIMARY} -eq 44 && ${#RECOVERY} -eq 44 ]] || die "update-key.pub must hold a primary and a recovery key"
[[ -r "$UPDATE_KEY" ]] || die "no signing key at $UPDATE_KEY (set UPDATE_KEY)"
public="$("$OPENSSL" pkey -in "$UPDATE_KEY" -pubout -outform DER | tail -c 32 | "$OPENSSL" base64 -A)"
case "$public" in
  "$PRIMARY") SIGNER=primary ;;
  "$RECOVERY") SIGNER=recovery ;;
  *) die "the signing key is neither the primary nor the recovery key in update-key.pub" ;;
esac
grep -q "^PRIMARY_KEY=\"$PRIMARY\"$" setup.sh || die "setup.sh carries a different primary key than update-key.pub"
grep -q "^RECOVERY_KEY=\"$RECOVERY\"$" setup.sh || die "setup.sh carries a different recovery key than update-key.pub"
# install.ps1 carries them too, and the address releases are under, and is published as it is.
grep -qxF "    \$PrimaryKey = '$PRIMARY'" install.ps1 || die "install.ps1 carries a different primary key than update-key.pub"
grep -qxF "    \$RecoveryKey = '$RECOVERY'" install.ps1 || die "install.ps1 carries a different recovery key than update-key.pub"
grep -qxF "function Get-BeaconBase { '$BASE' }" install.ps1 || die "install.ps1 names another address for releases than $BASE"
! LC_ALL=C grep -q '[^[:print:][:space:]]' install.ps1 || die "install.ps1 must be pure ASCII: irm hands it to PowerShell as text"
if [[ -n "$NEXT_KEY" ]]; then
  [[ "$(printf '%s' "$NEXT_KEY" | "$OPENSSL" base64 -d -A 2>/dev/null | wc -c | tr -d ' ')" == "32" && ${#NEXT_KEY} -eq 44 ]] \
    || die "NEXT_KEY must be the base64 of a 32-byte ed25519 public key"
fi
echo "==> Signing with the $SIGNER key"

# A public key as a file openssl reads: the fixed 12-byte header of an ed25519 key, then the key.
key_der() { # key_der <base64 key> <out>
  { printf '\060\052\060\005\006\003\053\145\160\003\041\000'; printf '%s' "$1" | "$OPENSSL" base64 -d -A; } > "$2"
}
key_der "$PRIMARY" "$work/primary.der"
key_der "$RECOVERY" "$work/recovery.der"

sign_with() { # sign_with <key file> <file> <signature file>: the base64 of the raw signature over the file's bytes
  "$OPENSSL" pkeyutl -sign -inkey "$1" -rawin -in "$2" | "$OPENSSL" base64 -A > "$3"
  echo >> "$3"
}
sign() { sign_with "$UPDATE_KEY" "$@"; } # sign <file> <signature file>
verify() { # verify <file> <signature file>: against the committed public keys, never the private one
  "$OPENSSL" base64 -d -A -in "$2" -out "$work/sig.raw"
  [[ "$(wc -c < "$work/sig.raw" | tr -d ' ')" == "64" ]] || return 1
  local der
  for der in "$work/primary.der" "$work/recovery.der"; do
    if "$OPENSSL" pkeyutl -verify -pubin -keyform DER -inkey "$der" -rawin -in "$1" -sigfile "$work/sig.raw" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}
sha256_of() { "$OPENSSL" dgst -sha256 -r "$1" | cut -c 1-64; }
# What a Linux or Windows file's signature covers. No newline at the end.
binary_text() { # binary_text <file> <platform> <out>
  printf 'rex-duo-helper|%s|%s|%s' "$VERSION" "$2" "$(sha256_of "$1")" > "$3"
}
# A signed file's entry in the list: its name without rex-duo-helper- and .exe.
entry_of() { # entry_of <file name>
  local entry="${1#rex-duo-helper-}"
  printf '%s' "${entry%.exe}"
}

# check_readers <list>: what the Beacons in the field make of the list (see the top).
check_readers() {
  if [[ "$READERS_CHECK" == 0 && $PUBLISH -eq 0 ]]; then
    echo "    Not checked with the readers of released Beacons (READERS_CHECK=0)."
    return 0
  fi
  echo "==> Checking the list with the readers of released Beacons"
  # Every released version is checked: the ones released-readers.py knows, the tags here and,
  # for a run that publishes, every tag of the repository the releases are on.
  local remote=()
  [[ $PUBLISH -eq 1 ]] && remote=(--remote "https://github.com/$REPO.git")
  python3 "$BEACON_CRATE/released-readers.py" ${remote[@]+"${remote[@]}"} "$BEACON_CRATE" || die "the readers the check runs are not the released ones (above)"
  command -v cargo >/dev/null 2>&1 || die "cargo is needed to check the list with the readers of released Beacons"
  PTERON_RELEASE_LIST="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")" \
    cargo test --quiet --locked --manifest-path "$BEACON_CRATE/Cargo.toml" --lib released_beacons_take_the_release_list -- --ignored > "$work/readers.log" 2>&1 \
    || { cat "$work/readers.log" >&2; die "a released Beacon, or this one, would refuse the list (above). Nothing was signed."; }
  grep -q '1 passed' "$work/readers.log" || { cat "$work/readers.log" >&2; die "the check of the list with the readers of released Beacons did not run"; }
  echo "    Every released Beacon and this one read it."
}

OUT="dist/release"
DOC="../docs/helper.md"

# The list as it is published now, in "$published"; no such file when nothing is published.
# Its signature has to verify against the committed public keys, wherever it comes from.
published="$work/published.json"
if [[ -n "${PUBLISHED_LIST:-}" ]]; then
  [[ $PUBLISH -eq 0 ]] || die "PUBLISHED_LIST stands in for the published list, so nothing can be published with it: leave it out with --publish"
  if [[ "$PUBLISHED_LIST" != none ]]; then
    [[ -f "$PUBLISHED_LIST" ]] || die "PUBLISHED_LIST names no file: $PUBLISHED_LIST (PUBLISHED_LIST=none says nothing is published yet)"
    [[ -f "$PUBLISHED_LIST.sig" ]] || die "no signature beside it: $PUBLISHED_LIST.sig"
    verify "$PUBLISHED_LIST" "$PUBLISHED_LIST.sig" || die "the signature of $PUBLISHED_LIST does not verify"
    cp "$PUBLISHED_LIST" "$published"
  fi
else
  command -v gh >/dev/null 2>&1 || die "gh is needed to read the published list (PUBLISHED_LIST=<file> names a copy to use in its place)"
  mkdir -p "$work/published"
  gh release download helper-latest --repo "$REPO" --pattern manifest.json --pattern manifest.json.sig --dir "$work/published" \
    || die "the published list could not be downloaded (PUBLISHED_LIST=<file> names a copy to use in its place)"
  verify "$work/published/manifest.json" "$work/published/manifest.json.sig" || die "the published list's signature does not verify"
  cp "$work/published/manifest.json" "$published"
fi

# EXPIRES_DAYS from now, in the one spelling the helper, the app and setup.sh read.
EXPIRES_AT="$(python3 -c 'import datetime, sys; print((datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=int(sys.argv[1]))).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$EXPIRES_DAYS")"

# What the app's tests read: the release list as it is published and the signature of its
# x86_64 Linux binary, both signed by a key that exists only for the length of this function.
write_fixtures() {
  local dir="$OUT/fixtures" key="$work/fixture.key"
  rm -rf "$dir"
  mkdir -p "$dir"
  "$OPENSSL" genpkey -algorithm ed25519 -out "$key" 2>/dev/null
  {
    echo "# A key made by Relay/release.sh for tests and thrown away. It signs nothing that is published."
    echo "primary  $("$OPENSSL" pkey -in "$key" -pubout -outform DER | tail -c 32 | "$OPENSSL" base64 -A)"
  } > "$dir/test-key.pub"
  cp "$OUT/manifest.json" "$dir/manifest.json"
  sign_with "$key" "$dir/manifest.json" "$dir/manifest.json.sig"
  python3 - "$dir/manifest.json" > "$work/fixture.txt" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
sys.stdout.write("rex-duo-helper|%s|linux-x86_64|%s" % (m["version"], m["assets"]["linux-x86_64"]["sha256"]))
PY
  sign_with "$key" "$work/fixture.txt" "$dir/rex-duo-helper-linux-x86_64.sig"
  rm -f "$key"
}

# write_installer <version> <expires at>: setup.sh as install.sh, with the two values a run by
# hand on a Mac goes by. Nothing else differs, and setup.sh itself is only read.
write_installer() {
  [[ "$(grep -c '^MANUAL_MAC_FLOOR=""$' setup.sh)" == 1 && "$(grep -c '^MANUAL_MAC_EXPIRES=""$' setup.sh)" == 1 ]] \
    || die "setup.sh must have the lines MANUAL_MAC_FLOOR=\"\" and MANUAL_MAC_EXPIRES=\"\" once each"
  sed -e "s|^MANUAL_MAC_FLOOR=\"\"\$|MANUAL_MAC_FLOOR=\"$1\"|" -e "s|^MANUAL_MAC_EXPIRES=\"\"\$|MANUAL_MAC_EXPIRES=\"$2\"|" setup.sh > "$OUT/install.sh"
  chmod 0755 "$OUT/install.sh"
  [[ "$(diff setup.sh "$OUT/install.sh" | grep -c '^>')" == 2 ]] || die "install.sh differs from setup.sh in more than the two values"
  INSTALL_SHA="$(sha256_of "$OUT/install.sh")"
}

# Says the SHA-256 of install.sh and writes it into docs/helper.md between its two markers.
note_installer() {
  echo "==> SHA-256 of install.sh: $INSTALL_SHA"
  if [[ -f "$DOC" ]] && grep -qx '<!-- install-sha -->' "$DOC" && grep -qx '<!-- /install-sha -->' "$DOC"; then
    python3 - "$DOC" "$INSTALL_SHA" <<'PY'
import re, sys
path, digest = sys.argv[1:]
with open(path) as f:
    text = f.read()
block = "<!-- install-sha -->\n```\n%s  install.sh\n```\n<!-- /install-sha -->" % digest
text, count = re.subn(r"<!-- install-sha -->\n.*?<!-- /install-sha -->", lambda _: block, text, count=1, flags=re.S)
if count != 1:
    sys.exit("release: the install-sha markers in %s are not in order" % path)
with open(path, "w") as f:
    f.write(text)
PY
    echo "    docs/helper.md now names it. Commit that with the release."
  else
    echo "    It goes into docs/helper.md, between <!-- install-sha --> and <!-- /install-sha -->."
  fi
}

if [[ $RESIGN -eq 1 ]]; then
  [[ $BUILD -eq 1 && ${#PACKAGE_ARGS[@]} -eq 0 ]] || die "--resign builds nothing: leave out --skip-build and --no-notarize"
  # The list that is signed again is the published one, whatever copy is here: a run
  # without --publish leaves its list here, and the run with --publish that follows starts
  # from the published one again.
  [[ -f "$published" ]] || die "there is no published list to sign again"
  mkdir -p "$OUT"
  cp "$published" "$OUT/manifest.json"
  python3 ./release-list.py resign "$OUT/manifest.json" "$published" "$DISABLE" "$ENABLE" || die "the list was not written"
  # Besides that, only the dates and, when asked, the next key change. The files it names
  # stay as they are.
  python3 - "$OUT/manifest.json" "$EXPIRES_AT" "$NEXT_KEY" <<'PY'
import json, re, sys
path, expires_at, next_key = sys.argv[1:]
with open(path) as f:
    manifest = json.load(f)
if not re.fullmatch(r"\d+\.\d+\.\d+", str(manifest.get("version", ""))) or not isinstance(manifest.get("assets"), dict):
    sys.exit(f"release: {path} is not a release list")
manifest.setdefault("min_version", manifest["version"])
manifest["expires_at"] = expires_at
if next_key:
    manifest["next_key"] = next_key
manifest.setdefault("next_key", None)
# Desk presence has no switch: the field of the one that never shipped doesn't stay in a list.
manifest.pop("desk", None)
with open(path, "w") as f:
    json.dump(manifest, f, indent=2)
    f.write("\n")
PY
  check_readers "$OUT/manifest.json"
  sign "$OUT/manifest.json" "$OUT/manifest.json.sig"
  verify "$OUT/manifest.json" "$OUT/manifest.json.sig" || die "the new signature of manifest.json does not verify"
  write_fixtures
  # install.sh carries the expiry date, so it is written again for the version the list names.
  rm -f "$OUT/install.sh"
  write_installer "$(sed -n 's/^  "version": "\([0-9.]*\)",$/\1/p' "$OUT/manifest.json")" "$EXPIRES_AT"
  echo "==> Signed Relay/$OUT/manifest.json again. It expires at $EXPIRES_AT."
  if grep -q '^  "disabled": ' "$OUT/manifest.json"; then
    echo "    Turned off in every Beacon that reads it: $(python3 -c 'import json, sys; print(", ".join(json.load(open(sys.argv[1]))["disabled"]) or "nothing")' "$OUT/manifest.json")."
  fi
  note_installer
  if [[ $PUBLISH -eq 0 ]]; then
    echo "Nothing was published. Run again with --resign --publish."
    exit 0
  fi
  command -v gh >/dev/null 2>&1 || die "gh is needed to publish"
  gh release upload helper-latest --repo "$REPO" --clobber "$OUT/install.sh"
  # The signature before the manifest: a helper that reads the new manifest finds its signature.
  gh release upload helper-latest --repo "$REPO" --clobber "$OUT/manifest.json.sig"
  gh release upload helper-latest --repo "$REPO" --clobber "$OUT/manifest.json"
  echo "==> Published the re-signed list and install.sh."
  exit 0
fi

if [[ $BUILD -eq 1 ]]; then
  ./package.sh ${PACKAGE_ARGS[@]+"${PACKAGE_ARGS[@]}"}
fi

ZIP_SRC="dist/Beacon-macOS.zip"
LINUX=(rex-duo-helper-linux-x86_64 rex-duo-helper-linux-aarch64)
# Windows's console program and its background run, in this order (the manifest's entries
# windows-x86_64 and windows-x86_64-run).
WINDOWS=(rex-duo-helper-windows-x86_64.exe rex-duo-helper-windows-x86_64-run.exe)
SIGNED=("${LINUX[@]}" "${WINDOWS[@]}")
INSTALLER_PS1="install.ps1"
[[ -f "$ZIP_SRC" ]] || die "missing $ZIP_SRC (run without --skip-build)"
for f in "${SIGNED[@]}"; do [[ -f "dist/$f" ]] || die "missing dist/$f"; done
# A Windows program starts with MZ; anything else in its place would never run there.
for f in "${WINDOWS[@]}"; do [[ "$(head -c 2 "dist/$f")" == MZ ]] || die "dist/$f is not a Windows program"; done
# Windows's programs can't run here to say their version, so package.sh writes down, beside
# them, the version it built them as and the SHA-256 of each. They are signed as this version
# only when that note names it and both files are, byte for byte, the two it built together:
# a --skip-build after the version was raised can't sign an earlier build's programs as this one.
WIN_NOTE="dist/windows-build.txt"
WIN_AGAIN="build Windows's programs again (Relay/package.sh --windows-only)"
[[ -f "$WIN_NOTE" ]] || die "missing $WIN_NOTE, which package.sh writes with Windows's programs: $WIN_AGAIN"
[[ "$(grep -c '^version ' "$WIN_NOTE")" == 1 ]] || die "$WIN_NOTE must name one version: $WIN_AGAIN"
built="$(sed -n 's/^version \([0-9][0-9.]*\)$/\1/p' "$WIN_NOTE")"
[[ "$built" == "$VERSION" ]] || die "Windows's programs in dist were built as version ${built:-unknown}, not $VERSION: $WIN_AGAIN"
for f in "${WINDOWS[@]}"; do
  noted="$(awk -v f="$f" 'NF == 2 && $2 == f { print $1 }' "$WIN_NOTE")"
  [[ "$noted" =~ ^[0-9a-f]{64}$ ]] || die "$WIN_NOTE must name the SHA-256 of $f once: $WIN_AGAIN"
  [[ "$(sha256_of "dist/$f")" == "$noted" ]] || die "dist/$f is not the one package.sh built as $VERSION with the other: $WIN_AGAIN"
  # And the version is in the program itself: the gateway's User-Agent, rex-duo-helper/<version>.
  LC_ALL=C grep -qaF "rex-duo-helper/$VERSION" "dist/$f" || die "dist/$f does not carry version $VERSION: $WIN_AGAIN"
done
echo "==> Windows's programs: version $VERSION, built from $(sed -n 's/^commit //p' "$WIN_NOTE")"

rm -rf "$OUT"
mkdir -p "$OUT"
# No spaces in a release file's name: GitHub would rewrite them. The three names are fixed.
ZIP="Beacon-macOS.zip"
EARLIER_ZIPS=("Rex-DUO-Beacon.zip" "Rex-DUO-Helper.zip")
EARLIER_APP_DIRS=("Rex DUO Beacon.app" "Rex DUO Helper.app")
cp "$ZIP_SRC" "$OUT/$ZIP"
/usr/bin/ditto -x -k "$OUT/$ZIP" "$work/app"
# The zip holds one thing: the app, in a folder of the name its own binary gives.
APP_DIR="$(ls -A "$work/app")"
[[ "$APP_DIR" == *.app && "$APP_DIR" != .* && "$APP_DIR" != *$'\n'* && -d "$work/app/$APP_DIR" && ! -L "$work/app/$APP_DIR" ]] || die "$ZIP_SRC must hold the app alone"
[[ -f "$work/app/$APP_DIR/Contents/MacOS/rex-duo-helper" && ! -L "$work/app/$APP_DIR/Contents/MacOS/rex-duo-helper" ]] || die "$ZIP_SRC does not hold the helper"
BEACON="$("$work/app/$APP_DIR/Contents/MacOS/rex-duo-helper" brand)" || die "the app in $ZIP_SRC did not say what it is called"
[[ "$BEACON" == *" Beacon" && "$BEACON" != *$'\n'* ]] || die "the app in $ZIP_SRC calls itself \"$BEACON\""
[[ "$APP_DIR" == "$BEACON.app" ]] || die "$ZIP_SRC holds $APP_DIR, and the app in it calls itself $BEACON"
grep -qxF "BEACON=\"$BEACON\"" setup.sh || die "setup.sh names the program differently than the build ($BEACON)"
for name in "${EARLIER_APP_DIRS[@]}"; do
  [[ "$name" != "$APP_DIR" ]] || die "the app is called by one of its earlier names, $name"
done
# The other zips: the same bundle, file for file, in a folder of each earlier name.
for i in "${!EARLIER_ZIPS[@]}"; do
  mkdir "$work/old-$i"
  /usr/bin/ditto "$work/app/$APP_DIR" "$work/old-$i/${EARLIER_APP_DIRS[$i]}"
  /usr/bin/ditto -c -k --keepParent "$work/old-$i/${EARLIER_APP_DIRS[$i]}" "$OUT/${EARLIER_ZIPS[$i]}"
done
for f in "${SIGNED[@]}"; do cp "dist/$f" "$OUT/$f"; done
# Windows's installer goes out as it is, under the release's own tag.
cp "$INSTALLER_PS1" "$OUT/$INSTALLER_PS1"
# The notices of the crates in the binaries, and a stop for a crate whose terms are not listed.
NOTICES="THIRD_PARTY_LICENSES.txt"
python3 ./third-party-licenses.py "$OUT/$NOTICES" "$BEACON" || die "the crate licences could not be listed"
# The installer goes out under the name people run it by.
write_installer "$VERSION" "$EXPIRES_AT"

# The app in each zip must be this version and call itself by the name, or every helper would
# refuse it, and the three zips must hold the same bundle, each alone under its folder name.
APPS=("$work/app/$APP_DIR")
for i in "${!EARLIER_ZIPS[@]}"; do
  /usr/bin/ditto -x -k "$OUT/${EARLIER_ZIPS[$i]}" "$work/app-old-$i"
  [[ "$(ls -A "$work/app-old-$i")" == "${EARLIER_APP_DIRS[$i]}" ]] || die "${EARLIER_ZIPS[$i]} must hold ${EARLIER_APP_DIRS[$i]} alone"
  APPS+=("$work/app-old-$i/${EARLIER_APP_DIRS[$i]}")
done
for app in "${APPS[@]}"; do
  found="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")"
  [[ "$found" == "$VERSION" ]] || die "the app in ${app##*/} is version $found, not $VERSION"
  [[ "$(/usr/bin/plutil -extract CFBundleName raw -o - "$app/Contents/Info.plist")" == "$BEACON" ]] || die "the app in ${app##*/} is not named $BEACON"
  diff -r "${APPS[0]}" "$app" >/dev/null || die "the zips hold different apps (${app##*/})"
done
# A signed build keeps its code signature under every folder name.
if /usr/bin/codesign --verify --deep --strict "${APPS[0]}" >/dev/null 2>&1; then
  for app in "${APPS[@]}"; do
    /usr/bin/codesign --verify --deep --strict "$app" >/dev/null 2>&1 || die "the app in ${app##*/} lost its code signature"
  done
fi

for f in "${SIGNED[@]}"; do
  binary_text "$OUT/$f" "$(entry_of "$f")" "$work/$f.txt"
  sign "$work/$f.txt" "$OUT/$f.sig"
done

# One field per line (indent=2): setup.sh reads this file with sed and awk.
python3 - "$OUT" "$VERSION" "$BASE/$TAG" "$ZIP" "${EARLIER_ZIPS[0]}" "${EARLIER_ZIPS[1]}" "$MIN_VERSION" "$EXPIRES_AT" "$NEXT_KEY" "$INSTALLER_PS1" "${SIGNED[@]}" <<'PY'
import datetime, hashlib, json, os, sys
out, version, base, zip_name, beacon_zip_name, helper_zip_name, min_version, expires_at, next_key, installer, *signed = sys.argv[1:]

def number(v):
    return tuple(int(part) for part in v.split("."))

if number(min_version) > number(version):
    sys.exit(f"release: MIN_VERSION {min_version} is newer than the release, {version}")

def asset(name):
    path = os.path.join(out, name)
    with open(path, "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()
    return {"url": f"{base}/{name}", "sha256": digest, "size": os.path.getsize(path)}

# macos-universal is the entry the updater of version 0.3.0 reads, and macos-universal-beacon
# the one the updater of version 0.3.1 prefers: each names the zip with the folder that
# updater looks for. Both take every entry of "assets" that has these three fields, so the
# entries sit side by side. macos-app is the one everything newer takes.
assets = {"macos-universal": asset(helper_zip_name), "macos-universal-beacon": asset(beacon_zip_name), "macos-app": asset(zip_name)}
# Linux's and Windows's files under their entry: the name without rex-duo-helper- and .exe.
for name in signed:
    assets[name.removeprefix("rex-duo-helper-").removesuffix(".exe")] = asset(name)
script = asset(installer)
manifest = {
    "version": version,
    "min_version": min_version,
    "released_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "expires_at": expires_at,
    "next_key": next_key or None,
    # Windows's installer, which the app's bootstrap checks before it runs it. Not an entry of
    # "assets": a released Beacon would take any entry there as a file of its own.
    "windows_install_url": script["url"],
    "windows_install_sha256": script["sha256"],
}
manifest["assets"] = assets
with open(os.path.join(out, "manifest.json"), "w") as f:
    json.dump(manifest, f, indent=2)
    f.write("\n")
PY
# What the published list turns off stays off in this one, unless --enable says otherwise.
if [[ -f "$published" ]]; then carried="$published"; else carried="-"; fi
python3 ./release-list.py release "$OUT/manifest.json" "$carried" "$DISABLE" "$ENABLE" || die "the list was not written"
if grep -q '^  "disabled": ' "$OUT/manifest.json"; then
  echo "    Turned off in every Beacon that reads it: $(python3 -c 'import json, sys; print(", ".join(json.load(open(sys.argv[1]))["disabled"]) or "nothing")' "$OUT/manifest.json")."
fi
check_readers "$OUT/manifest.json"
sign "$OUT/manifest.json" "$OUT/manifest.json.sig"

# Everything again, from the files as they will be published and the committed public keys.
verify "$OUT/manifest.json" "$OUT/manifest.json.sig" || die "the signature of manifest.json does not verify"
for f in "${SIGNED[@]}"; do
  binary_text "$OUT/$f" "$(entry_of "$f")" "$work/$f.check"
  verify "$work/$f.check" "$OUT/$f.sig" || die "the signature of $f does not verify"
  grep -q "\"sha256\": \"$(sha256_of "$OUT/$f")\"" "$OUT/manifest.json" || die "manifest.json does not name the hash of $f"
done
grep -qxF "  \"windows_install_sha256\": \"$(sha256_of "$OUT/$INSTALLER_PS1")\"," "$OUT/manifest.json" || die "manifest.json does not name the hash of $INSTALLER_PS1"
cmp -s "$INSTALLER_PS1" "$OUT/$INSTALLER_PS1" || die "$INSTALLER_PS1 changed on its way into the release"
for f in "$ZIP" "${EARLIER_ZIPS[@]}"; do
  grep -q "\"sha256\": \"$(sha256_of "$OUT/$f")\"" "$OUT/manifest.json" || die "manifest.json does not name the hash of $f"
done
write_fixtures

echo "==> Release $VERSION is in Relay/$OUT (min_version $MIN_VERSION, expires $EXPIRES_AT):"
ls -1 "$OUT"
note_installer

if [[ $PUBLISH -eq 0 ]]; then
  echo "Nothing was published. Run again with --publish (add --skip-build to reuse this build)."
  exit 0
fi

command -v gh >/dev/null 2>&1 || die "gh is needed to publish"
# The app must be notarized and stapled, or no Mac would take the update.
for app in "${APPS[@]}"; do
  xcrun stapler validate "$app" >/dev/null 2>&1 || die "the Mac app in ${app##*/} is not notarized and stapled"
done
if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
  die "$TAG is already released. Raise the version in Cargo.toml."
fi
# Every file of the release: the three zips, each signed file and its signature, Windows's
# installer and the notices.
UPLOAD=("$OUT/$ZIP" "$OUT/${EARLIER_ZIPS[0]}" "$OUT/${EARLIER_ZIPS[1]}")
for f in "${SIGNED[@]}"; do UPLOAD+=("$OUT/$f" "$OUT/$f.sig"); done
UPLOAD+=("$OUT/$INSTALLER_PS1" "$OUT/$NOTICES")

echo "==> Publishing $TAG to $REPO"
# The files first. Helpers only learn of them from the manifest, which goes up last.
gh release create "$TAG" --repo "$REPO" --title "$BEACON $VERSION" --latest \
  --notes "$BEACON $VERSION. Install steps: https://github.com/$REPO/blob/main/docs/helper.md" \
  "${UPLOAD[@]}"

if ! gh release view helper-latest --repo "$REPO" >/dev/null 2>&1; then
  gh release create helper-latest --repo "$REPO" --title "$BEACON: latest version" --latest=false \
    --notes "Holds only the list of the current $BEACON release and the installer. Installed copies, the ${BEACON% Beacon} app and install.sh read them from here. Downloads are in the newest helper-v release."
fi
gh release upload helper-latest --repo "$REPO" --clobber "$OUT/install.sh" "$OUT/$INSTALLER_PS1"
# The signature before the manifest: a helper that reads the new manifest finds its signature.
gh release upload helper-latest --repo "$REPO" --clobber "$OUT/manifest.json.sig"
gh release upload helper-latest --repo "$REPO" --clobber "$OUT/manifest.json"

echo "==> Published. Installed copies pick it up within 12 hours, or at once with: rex-duo-helper update"
