#!/bin/bash
# Assembles Flickrino.app from the SwiftPM build products.
#
# SwiftPM produces a bare executable; a SwiftUI app needs a real bundle to get a
# Dock icon, a menu bar, and a stable identity for the keychain.
#
# Environment:
#   CONFIG             release (default) or debug
#   CODESIGN_IDENTITY  identity to sign with, or "-" for ad-hoc. By default, the
#                      Developer ID Application certificate in the keychain when
#                      there is exactly one, and ad-hoc otherwise.
#   ARCHS              architectures to build, e.g. "arm64 x86_64" (default: this Mac's)
#   APP                where to put the app (default: dist/Flickrino.app)
#   SCRATCH            SwiftPM build folder (default: .build)
#   BUILD_NUMBER       CFBundleVersion to stamp (default: the one in Info.plist)
#
# Scripts/release.sh uses this to build what gets notarized and published.
set -euo pipefail

cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
APP="${APP:-dist/Flickrino.app}"
[[ "$APP" == *.app ]] || { echo "APP must end in .app, got '$APP'" >&2; exit 1; }

# An identity that was asked for gets a secure timestamp, which notarization
# requires. One that was only found is for local use, and stays usable offline.
TIMESTAMP="--timestamp"
if [ -z "${CODESIGN_IDENTITY:-}" ]; then
  TIMESTAMP="--timestamp=none"
  FOUND="$(security find-identity -v -p codesigning | awk '/"Developer ID Application/ {print $2}' | sort -u)"
  if [ -n "$FOUND" ] && [ "$(wc -l <<<"$FOUND")" -eq 1 ]; then
    CODESIGN_IDENTITY="$FOUND"
  else
    CODESIGN_IDENTITY="-"
  fi
elif [ "$CODESIGN_IDENTITY" = "-" ]; then
  TIMESTAMP="--timestamp=none"
fi

BUILD=(swift build -c "$CONFIG" --product Flickrino --scratch-path "${SCRATCH:-.build}")
for arch in ${ARCHS:-}; do BUILD+=(--arch "$arch"); done

echo "==> Building ($CONFIG${ARCHS:+, $ARCHS})"
"${BUILD[@]}"

BIN="$("${BUILD[@]}" --show-bin-path)/Flickrino"
[ -f "$BIN" ] || { echo "build product missing at $BIN" >&2; exit 1; }

if [ ! -f Resources/AppIcon.icns ]; then
  echo "==> Generating app icon"
  swift Scripts/make-icon.swift
  iconutil -c icns Resources/AppIcon.iconset -o Resources/AppIcon.icns
  rm -rf Resources/AppIcon.iconset
fi

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Flickrino"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"
if [ -n "${BUILD_NUMBER:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"
fi

# Every build gets the Hardened Runtime (mitigating DYLD injection, task
# debugging, and unsigned executable memory): even local ones hold real
# keychain items.
if [ "$CODESIGN_IDENTITY" = "-" ]; then
  echo "==> Signing (ad-hoc)"
else
  echo "==> Signing ($CODESIGN_IDENTITY)"
fi
codesign --force --sign "$CODESIGN_IDENTITY" --options runtime "$TIMESTAMP" "$APP"

echo
echo "Built $APP"
echo "Run it:      open $APP"
echo "Install it:  cp -R $APP /Applications/"
