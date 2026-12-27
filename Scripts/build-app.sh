#!/bin/bash
# Assembles Shutterkeep.app from the SwiftPM build products.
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
#   SANDBOX            1 to run the app in the App Sandbox, as the Mac App Store requires
#                      (default: 0). Its entitlements are in Resources/Flickrino.entitlements.
#   BUNDLE_ID          bundle identifier to stamp (default: com.flickrino.app, which
#                      the app keeps from its old name so that it finds its settings, or
#                      com.flickrino.app.sandbox with SANDBOX=1, so that a trial build has
#                      its own library, settings, and keychain item)
#   APP                where to put the app (default: dist/Shutterkeep.app, or
#                      dist/Shutterkeep-Sandbox.app with SANDBOX=1)
#   SCRATCH            SwiftPM build folder (default: .build)
#   FLICKR_API_KEY, FLICKR_API_SECRET
#                      a Flickr key to build in, so that people don't need their own
#                      (default: none)
#   BUILD_NUMBER       CFBundleVersion to stamp (default: 1)
#
# Scripts/release.sh uses this to build what gets notarized and published.
set -euo pipefail

cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
SANDBOX="${SANDBOX:-0}"
case "$SANDBOX" in
  0) APP="${APP:-dist/Shutterkeep.app}" ;;
  1)
    APP="${APP:-dist/Shutterkeep-Sandbox.app}"
    BUNDLE_ID="${BUNDLE_ID:-com.flickrino.app.sandbox}"
    ;;
  *) echo "SANDBOX must be 0 or 1, got '$SANDBOX'" >&2; exit 1 ;;
esac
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
cp "$BIN" "$APP/Contents/MacOS/Shutterkeep"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"
# Xcode fills these in for the App Store build. Here they come from the environment, or stay empty.
/usr/libexec/PlistBuddy -c "Set :FlickrAPIKey ${FLICKR_API_KEY:-}" -c "Set :FlickrAPISecret ${FLICKR_API_SECRET:-}" \
  "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_NUMBER:-1}" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${BUNDLE_ID:-com.flickrino.app}" "$APP/Contents/Info.plist"

# Every build gets the Hardened Runtime (mitigating DYLD injection, task
# debugging, and unsigned executable memory): even local ones hold real
# keychain items.
if [ "$CODESIGN_IDENTITY" = "-" ]; then
  echo "==> Signing (ad-hoc)"
else
  echo "==> Signing ($CODESIGN_IDENTITY)"
fi
SIGN=(codesign --force --sign "$CODESIGN_IDENTITY" --options runtime "$TIMESTAMP")
if [ "$SANDBOX" = 1 ]; then SIGN+=(--entitlements Resources/Flickrino.entitlements); fi
"${SIGN[@]}" "$APP"

echo
echo "Built $APP"
echo "Run it:      open $APP"
echo "Install it:  cp -R $APP /Applications/"
