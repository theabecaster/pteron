#!/bin/bash
# Builds Beacon for macOS, Linux and Windows into Relay/dist:
#
#   Beacon-macOS.zip                   the Mac app: the Rust binary in a signed, notarized bundle,
#                                      with rex-duo-notify (Packaging/notify.swift) beside it.
#                                      The zip holds it as "<name>.app"
#   rex-duo-helper-linux-x86_64        static Linux binaries (musl)
#   rex-duo-helper-linux-aarch64
#   rex-duo-helper-windows-x86_64.exe      Windows's console program (rex-duo-helper.exe)
#   rex-duo-helper-windows-x86_64-run.exe  Windows's background run (rex-duo-helperw.exe)
#   windows-build.txt                  the version both Windows programs were built as and the
#                                      SHA-256 of each. release.sh signs them only when it
#                                      matches them and Cargo.toml: it can't run them to ask.
#
#   Relay/package.sh                   everything: sign, notarize, staple, verify
#   Relay/package.sh --no-notarize     sign only, for a quick local test
#   Relay/package.sh --mac-only | --linux-only | --windows-only
#
# Needs Rust (rustup targets aarch64/x86_64-apple-darwin, -unknown-linux-musl and
# x86_64-pc-windows-msvc), Xcode, cargo-zigbuild and zig (ZIG, or zig on PATH) for Linux,
# cargo-xwin and Homebrew's llvm and lld for Windows, the Developer ID Application identity,
# and an App Store Connect API key for notarytool. Every path and id below can be overridden
# from the environment.
#
# The Windows programs are not code-signed (no Authenticode): the update's own ed25519
# signatures and install.ps1's checks are what vouch for them (docs/helper.md, Windows). Their
# file names are the release's; installed, they are rex-duo-helper.exe and rex-duo-helperw.exe.
#
# What the app is called is asked of the binary that was just built (`rex-duo-helper brand`,
# Relay/src/brand.rs): its folder, its Info.plist and its icon's title take the name from
# there. The icon is Brand/BeaconIcon.icon, an Icon Composer document that actool compiles.
#
# The binaries hold no key: pushes go through the push gateway (src/gateway.rs). The only key
# material compiled in is the public update key, Relay/update-key.pub. Relay/.stage is deleted
# when the script exits.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN=rex-duo-helper
NOTIFIER=rex-duo-notify
BUNDLE_ID="dev.abrahamgonzalez.rexduo.helper"
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "$HERE/Cargo.toml" | head -1)"
BUILD_NUMBER="${BUILD_NUMBER:-$(git -C "$HERE" rev-list --count HEAD 2>/dev/null || echo 1)}"
IDENTITY="${IDENTITY:-Developer ID Application: Abraham Gonzalez (R2PVQ496X7)}"

# notarytool auth. ASC_ISS (the issuer id) comes from the environment or $ASC_ENV.
ASC_KEY_ID="${ASC_KEY_ID:-DWSFK499HH}"
ASC_KEY="${ASC_KEY:-$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8}"
# Default: .asc.env at the top of the main checkout, whatever its folder is called; a worktree
# finds it there too, through the repository they share.
MAIN_CHECKOUT="$(cd "$(git -C "$HERE" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/.." 2>/dev/null && pwd || echo "$HERE/..")"
ASC_ENV="${ASC_ENV:-$MAIN_CHECKOUT/.asc.env}"

ICON_SRC="$HERE/../Brand/BeaconIcon.icon"
STAGE="$HERE/.stage"
DIST="$HERE/dist"
# The zip's name says nothing of what the app is called, so it stays when that changes.
ZIP="$DIST/Beacon-macOS.zip"

NOTARIZE=1 MAC=1 LINUX=1 WINDOWS=1
for a in "$@"; do
  case "$a" in
    --no-notarize) NOTARIZE=0 ;;
    --mac-only) LINUX=0 WINDOWS=0 ;;
    --linux-only) MAC=0 WINDOWS=0 ;;
    --windows-only) MAC=0 LINUX=0 ;;
    *) echo "unknown option $a" >&2; exit 2 ;;
  esac
done

die() { echo "error: $*" >&2; exit 1; }
# rustup's proxies, if cargo isn't already on PATH.
command -v cargo >/dev/null || export PATH="/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH"
if [[ $MAC == 1 && $NOTARIZE == 1 ]]; then
  [[ -f "$ASC_KEY" ]] || die "App Store Connect API key not found: $ASC_KEY"
  if [[ -z "${ASC_ISS:-}" && -f "$ASC_ENV" ]]; then
    # shellcheck disable=SC1090
    source "$ASC_ENV"
  fi
  [[ -n "${ASC_ISS:-}" ]] || die "ASC_ISS is not set (looked in $ASC_ENV)"
fi

# Panic messages carry source paths, and every one starts in this Mac's home folder (the
# registry, the toolchain, this checkout), which names its user. The binaries say ~ instead.
REMAP="--remap-path-prefix=$HOME=~"

trap 'rm -rf "$STAGE"' EXIT
rm -rf "$STAGE"
mkdir -p "$STAGE" "$DIST"
cd "$HERE"

if [[ $LINUX == 1 ]]; then
  echo "==> Building Linux x86_64 and aarch64 (static, musl)"
  [[ -n "${ZIG:-}" ]] && export PATH="$(dirname "$ZIG"):$PATH"
  command -v zig >/dev/null || die "zig not found: set ZIG=/path/to/zig"
  CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="$REMAP" CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="$REMAP" \
    cargo zigbuild --release --locked --target x86_64-unknown-linux-musl --target aarch64-unknown-linux-musl
  for arch in x86_64 aarch64; do
    install -m 0755 "target/$arch-unknown-linux-musl/release/$BIN" "$DIST/$BIN-linux-$arch"
  done
fi

if [[ $WINDOWS == 1 ]]; then
  echo "==> Building Windows x86_64 (MSVC, C runtime linked in)"
  # cargo-xwin drives clang-cl, lld-link and llvm-lib, which Homebrew keeps off PATH.
  for dir in /opt/homebrew/opt/llvm/bin /opt/homebrew/opt/lld/bin /usr/local/opt/llvm/bin /usr/local/opt/lld/bin; do
    [[ -d "$dir" ]] && export PATH="$PATH:$dir"
  done
  command -v cargo-xwin >/dev/null || die "cargo-xwin not found: cargo install --locked cargo-xwin"
  for tool in clang-cl lld-link llvm-lib; do
    command -v "$tool" >/dev/null || die "$tool not found: brew install llvm lld"
  done
  # The note of the earlier build goes first: if this one fails, the programs left in dist
  # have no note, and release.sh refuses them.
  WIN_NOTE="$DIST/windows-build.txt"
  rm -f "$WIN_NOTE"
  # +crt-static is in .cargo/config.toml too; said here as well, because these flags take the
  # place of the config's for this target.
  CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_RUSTFLAGS="-C target-feature=+crt-static $REMAP" \
    cargo xwin build --release --locked --target x86_64-pc-windows-msvc
  WIN_OUT="target/x86_64-pc-windows-msvc/release"
  install -m 0644 "$WIN_OUT/$BIN.exe" "$DIST/$BIN-windows-x86_64.exe"
  install -m 0644 "$WIN_OUT/${BIN}w.exe" "$DIST/$BIN-windows-x86_64-run.exe"
  # Each imports Windows's own DLLs only: no Visual C++ runtime to install first.
  if command -v llvm-readobj >/dev/null; then
    for exe in "$DIST/$BIN-windows-x86_64.exe" "$DIST/$BIN-windows-x86_64-run.exe"; do
      if llvm-readobj --coff-imports "$exe" | grep -iE '^ *Name: *(vcruntime|msvcp|ucrtbase|api-ms-win-crt)' >&2; then
        die "${exe##*/} needs the Visual C++ runtime: the C runtime was not linked in"
      fi
    done
  fi
  # What release.sh checks the two programs against: this build's version and their hashes.
  {
    echo "# Written by package.sh with the two Windows programs of one build. release.sh signs them"
    echo "# only when this names the version in Cargo.toml and each file's SHA-256."
    echo "version $VERSION"
    echo "commit $(git -C "$HERE" rev-parse HEAD 2>/dev/null || echo unknown)"
    for exe in "$BIN-windows-x86_64.exe" "$BIN-windows-x86_64-run.exe"; do
      echo "$(shasum -a 256 "$DIST/$exe" | cut -c 1-64)  $exe"
    done
  } > "$WIN_NOTE.part"
  mv "$WIN_NOTE.part" "$WIN_NOTE"
fi

if [[ $MAC == 1 ]]; then
  echo "==> Building the Mac app $VERSION ($BUILD_NUMBER), universal"
  # The minimum macOS goes to the two target links only. Set for the whole build
  # (MACOSX_DEPLOYMENT_TARGET), it also reaches the proc-macro crates cargo builds for this Mac,
  # and rustc then fails to find them ("can't find crate for tokio_macros").
  MIN_MACOS="-C link-arg=-mmacosx-version-min=14.0"
  CARGO_TARGET_AARCH64_APPLE_DARWIN_RUSTFLAGS="$MIN_MACOS $REMAP" CARGO_TARGET_X86_64_APPLE_DARWIN_RUSTFLAGS="$MIN_MACOS $REMAP" \
    cargo build --release --locked --target aarch64-apple-darwin --target x86_64-apple-darwin
  # The name, from the build for this Mac's own processor. Nothing else of it is run.
  case "$(uname -m)" in arm64) HOST=aarch64 ;; *) HOST=x86_64 ;; esac
  APP_NAME="$("target/$HOST-apple-darwin/release/$BIN" brand)"
  [[ "$APP_NAME" == *" Beacon" && "$APP_NAME" != *$'\n'* ]] || die "the build did not say what it is called: $APP_NAME"
  PHONE_APP="${APP_NAME% Beacon}"
  APP="$STAGE/$APP_NAME.app"
  echo "    $APP_NAME"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
  # The notices of the crates in the binary go with it.
  python3 "$HERE/third-party-licenses.py" "$APP/Contents/Resources/THIRD_PARTY_LICENSES.txt" "$APP_NAME"
  lipo -create -output "$APP/Contents/MacOS/$BIN" \
    "target/aarch64-apple-darwin/release/$BIN" "target/x86_64-apple-darwin/release/$BIN"

  # The notifier: what posts a desktop notification under the app's own name (src/notice.rs).
  for arch in arm64 x86_64; do
    xcrun swiftc -O -swift-version 6 -parse-as-library -target "$arch-apple-macos14.0" \
      -o "$STAGE/$NOTIFIER-$arch" "$HERE/Packaging/notify.swift"
  done
  lipo -create -output "$APP/Contents/MacOS/$NOTIFIER" "$STAGE/$NOTIFIER-arm64" "$STAGE/$NOTIFIER-x86_64"

  # The binary is the app: opened from Finder it starts itself as a LaunchAgent and shows
  # one dialog (src/service.rs, open_app). No Dock icon.
  cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>$BIN</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHumanReadableCopyright</key><string>Sends $PHONE_APP notifications from Rex on this Mac.</string>
</dict>
</plist>
EOF
  plutil -lint "$APP/Contents/Info.plist" >/dev/null
  printf 'APPL????' > "$APP/Contents/PkgInfo"
  # The icon: Assets.car (the layered icon and its flattened sizes) and AppIcon.icns. actool
  # names what it writes after the document, so it compiles a copy named AppIcon.icon.
  [[ -f "$ICON_SRC/icon.json" ]] || die "no icon at $ICON_SRC"
  cp -R "$ICON_SRC" "$STAGE/AppIcon.icon"
  xcrun actool "$STAGE/AppIcon.icon" --compile "$APP/Contents/Resources" --platform macosx \
    --minimum-deployment-target 14.0 --app-icon AppIcon \
    --output-partial-info-plist "$STAGE/icon-info.plist" >"$STAGE/actool.log" 2>&1 || { cat "$STAGE/actool.log" >&2; die "actool could not compile the icon"; }
  for made in Assets.car AppIcon.icns; do
    [[ -s "$APP/Contents/Resources/$made" ]] || { cat "$STAGE/actool.log" >&2; die "actool did not write $made"; }
  done
  [[ "$(plutil -extract CFBundleIconName raw -o - "$STAGE/icon-info.plist")" == AppIcon ]] || die "actool named the icon something else than AppIcon"

  echo "==> Signing with $IDENTITY (hardened runtime, no entitlements)"
  # Code inside the bundle is signed before the bundle that seals it.
  codesign --force --timestamp --options runtime --sign "$IDENTITY" "$APP/Contents/MacOS/$NOTIFIER"
  codesign --force --timestamp --options runtime --sign "$IDENTITY" "$APP"
  codesign --verify --strict --verbose=2 "$APP"

  if [[ $NOTARIZE == 1 ]]; then
    echo "==> Notarizing"
    ditto -c -k --keepParent "$APP" "$STAGE/upload.zip"
    xcrun notarytool submit "$STAGE/upload.zip" \
      --key "$ASC_KEY" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISS" \
      --wait --output-format json > "$STAGE/notary.json"
    STATUS="$(plutil -extract status raw -o - "$STAGE/notary.json")"
    SUBMISSION="$(plutil -extract id raw -o - "$STAGE/notary.json")"
    echo "    submission $SUBMISSION: $STATUS"
    if [[ "$STATUS" != "Accepted" ]]; then
      xcrun notarytool log "$SUBMISSION" --key "$ASC_KEY" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISS" || true
      die "notarization failed"
    fi
    xcrun stapler staple "$APP"

    echo "==> Verifying"
    xcrun stapler validate "$APP"
    spctl -a -vv -t exec "$APP"
  fi

  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
fi

echo "==> $DIST"
ls -l "$DIST"
