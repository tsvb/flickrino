#!/bin/bash
# Builds the Mac App Store version and the package to upload. See APP_STORE.md.
#
#   Scripts/app-store.sh           archive, sign for the App Store, and export dist/app-store/*.pkg.
#                                  Needs an Apple ID in Xcode, and AppStore/Secrets.xcconfig.
#   Scripts/app-store.sh --check   build it signed for this Mac only, and check what's inside. Needs neither.
#
# It never uploads anything, and never opens the app: that would move your library into its container.
set -euo pipefail

cd "$(dirname "$0")/.."

fail() { echo "✗ $*" >&2; exit 1; }

CHECK=""
case "${1:-}" in
  "") ;;
  --check) CHECK=1 ;;
  *) fail "usage: Scripts/app-store.sh [--check]" ;;
esac

# Kept between runs, so that only what changed is built again.
WORK=.build/app-store
OUT=dist/app-store
LOG="$WORK/build.log"
mkdir -p "$WORK"

# Runs a command, showing what went wrong only if it fails.
quietly() {
  "$@" >"$LOG" 2>&1 || { grep -E 'error:|\*\* ' "$LOG" >&2 || tail -30 "$LOG" >&2; fail "failed; the full log is in $LOG"; }
}

if [ -z "$CHECK" ]; then
  [ -f AppStore/Secrets.xcconfig ] || fail "AppStore/Secrets.xcconfig is missing; see APP_STORE.md"
  [ -z "$(git status --porcelain)" ] || fail "the working tree is not clean, so nobody could tell what was submitted"
fi

BUILD_NUMBER="$(git rev-list --count HEAD)"
BUILD=(xcodebuild -project AppStore/Flickrino.xcodeproj -scheme Flickrino -configuration Release
  -destination "generic/platform=macOS" -derivedDataPath "$WORK/derived" -quiet
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER")

# Reads one value of the built app's Info.plist, or nothing.
info() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist" 2>/dev/null || true; }

if [ -n "$CHECK" ]; then
  echo "▸ build"
  quietly "${BUILD[@]}" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
  APP="$WORK/derived/Build/Products/Release/Shutterkeep.app"
else
  echo "▸ archive"
  rm -rf "$WORK/Flickrino.xcarchive" "$OUT"
  quietly "${BUILD[@]}" -archivePath "$WORK/Flickrino.xcarchive" -allowProvisioningUpdates archive
  APP="$(echo "$WORK"/Flickrino.xcarchive/Products/Applications/*.app)"
fi

echo "▸ check what's inside"
codesign --verify --strict --deep "$APP" || fail "the signature is broken"
RIGHTS="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null | plutil -convert json -o - -)"
for right in app-sandbox network.client network.server files.user-selected.read-write files.bookmarks.app-scope; do
  grep -q "\"com.apple.security.$right\":true" <<<"$RIGHTS" || fail "the app isn't entitled to $right"
done
[ "$(lipo -archs "$APP/Contents/MacOS/$(info CFBundleExecutable)" | wc -w)" -eq 2 ] || fail "the app isn't universal"
for file in Assets.car AppIcon.icns container-migration.plist PrivacyInfo.xcprivacy; do
  [ -f "$APP/Contents/Resources/$file" ] || fail "$file is missing"
done
for key in CFBundleIconName LSApplicationCategoryType NSHumanReadableCopyright; do
  [ -n "$(info $key)" ] || fail "$key is missing from Info.plist"
done
[ "$(info ITSAppUsesNonExemptEncryption)" = false ] || fail "the answer about encryption is missing"
if [ -z "$(info FlickrAPIKey)" ] || [ -z "$(info FlickrAPISecret)" ]; then
  [ -n "$CHECK" ] || fail "no Flickr key is built in; set it in AppStore/Secrets.xcconfig"
  echo "  no Flickr key is built in, so people would need their own"
fi

if [ -n "$CHECK" ]; then
  echo "✓ $(info CFBundleDisplayName) $(info CFBundleShortVersionString) is fit to archive"
  exit 0
fi

echo "▸ export"
cat >"$WORK/export.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>method</key><string>app-store-connect</string>
<key>destination</key><string>export</string>
</dict></plist>
PLIST
quietly xcodebuild -exportArchive -archivePath "$WORK/Flickrino.xcarchive" -exportPath "$OUT" \
  -exportOptionsPlist "$WORK/export.plist" -allowProvisioningUpdates
echo "✓ $(ls "$OUT"/*.pkg), version $(info CFBundleShortVersionString), build $(info CFBundleVersion)"
echo "  To upload it, open it in Apple's Transporter app and choose Deliver."
