#!/bin/bash
# Assembles Flickrino.app from the SwiftPM build products.
#
# SwiftPM produces a bare executable; a SwiftUI app needs a real bundle to get a
# Dock icon, a menu bar, and a stable identity for the keychain.
set -euo pipefail

cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
APP="dist/Flickrino.app"
IDENTITY="${CODESIGN_IDENTITY:--}"

echo "==> Building ($CONFIG)"
swift build -c "$CONFIG" --product Flickrino

BIN="$(swift build -c "$CONFIG" --product Flickrino --show-bin-path)/Flickrino"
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

echo "==> Signing (identity: $IDENTITY)"
if [ "$IDENTITY" = "-" ]; then
  # Ad-hoc local builds cannot use a secure timestamp server, but they still
  # get Hardened Runtime: this is the build that holds real keychain items.
  codesign --force --sign - --options runtime --timestamp=none "$APP"
else
  # Signed releases enable Hardened Runtime (mitigating DYLD injection, task
  # debugging, and unsigned executable memory) and include a secure timestamp.
  codesign --force --sign "$IDENTITY" --options runtime --timestamp "$APP"
fi

echo
echo "Built $APP"
echo "Run it:      open $APP"
echo "Install it:  cp -R $APP /Applications/"
