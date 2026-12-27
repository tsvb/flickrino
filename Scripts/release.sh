#!/bin/bash
# Tests, builds, signs, notarizes, packages, and tags a Shutterkeep release.
#
#   Scripts/release.sh              release the version in Resources/Info.plist
#   Scripts/release.sh --rehearse   the same, notarization included, but from the
#                                   working tree as it is, and without a tag
#
# Produces dist/Shutterkeep-<version>.dmg and its .sha256: a universal app that opens
# without a Gatekeeper warning. Publishing it is printed at the end, not done here.
#
# Environment:
#   CODESIGN_IDENTITY  the "Developer ID Application" identity (default: the only one)
#   NOTARY_PROFILE     notarytool keychain profile (default: PhotoDropNotary, which holds
#                      the notary credentials this Mac keeps for all its apps). See
#                      RELEASING.md for how to store one.
set -euo pipefail

cd "$(dirname "$0")/.."

fail() { echo "✗ $*" >&2; exit 1; }

REHEARSE=""
case "${1:-}" in
  "") ;;
  --rehearse) REHEARSE=1 ;;
  *) fail "usage: Scripts/release.sh [--rehearse]" ;;
esac
NOTARY_PROFILE="${NOTARY_PROFILE:-PhotoDropNotary}"

# Preflight: everything that can fail cheaply fails before the build.
VERSION="$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "the version in Info.plist must be X.Y.Z, got '$VERSION'"
COMMIT="$(git rev-parse HEAD)"
if [ -z "$REHEARSE" ]; then
  # A release is built from what is on GitHub, so that its tag names its source.
  [ -z "$(git status --porcelain)" ] || fail "the working tree is not clean"
  remote="$(git ls-remote origin refs/heads/main "refs/tags/v$VERSION")" || fail "can't reach origin"
  grep -q "^$COMMIT	refs/heads/main$" <<<"$remote" || fail "HEAD (${COMMIT:0:7}) is not what main on origin points at"
  ! grep -q "refs/tags/v$VERSION$" <<<"$remote" || fail "v$VERSION is already tagged on origin; raise the version in Info.plist"
  ! git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null || fail "v$VERSION is already tagged here"
fi
if [ -z "${CODESIGN_IDENTITY:-}" ]; then
  CODESIGN_IDENTITY="$(security find-identity -v -p codesigning | awk '/"Developer ID Application/ {print $2}' | sort -u)"
  [ -n "$CODESIGN_IDENTITY" ] || fail "no Developer ID Application certificate in the keychain"
  [ "$(wc -l <<<"$CODESIGN_IDENTITY")" -eq 1 ] || fail "several Developer ID Application certificates; set CODESIGN_IDENTITY"
fi
arch -x86_64 /usr/bin/true 2>/dev/null || fail "Rosetta is needed to test the Intel half: softwareupdate --install-rosetta"
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
  || fail "no usable notarytool profile '$NOTARY_PROFILE'; see RELEASING.md"

# Built from scratch in a folder of its own, so nothing stale gets into a release.
WORK="$(mktemp -d)"
MOUNT=""
cleanup() {
  if [ -n "$MOUNT" ]; then hdiutil detach -quiet "$MOUNT" || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT

# Runs a command, showing its output only if it fails.
quietly() { "$@" >"$WORK/log" 2>&1 || { cat "$WORK/log" >&2; fail "failed: $*"; }; }

# Says how many tests the last command ran, and fails if it ran none.
count_tests() {
  local n
  # The runner's total includes the tests it skipped.
  n="$(awk '/Test run with [0-9]+ test.* passed/ {for (i = 1; i < NF; i++) if ($i == "with") n += $(i + 1)}
            /Test .* skipped: / {n--}
            END {print n + 0}' "$WORK/log")"
  [ "$n" -gt 0 ] || { cat "$WORK/log" >&2; fail "no tests ran"; }
  echo "  $n tests passed"
}

# Submits a file for notarization, and fails unless Apple accepts it.
notarize() {
  local out
  out="$(xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1)" \
    || { echo "$out" >&2; fail "notarytool failed"; }
  grep -q 'status: Accepted' <<<"$out" \
    || { echo "$out" >&2; fail "not accepted; see: xcrun notarytool log <id> --keychain-profile $NOTARY_PROFILE"; }
  awk '/^ *id:/ {print "  accepted, submission " $2; exit}' <<<"$out"
}

echo "▸ Shutterkeep $VERSION from ${COMMIT:0:7}${REHEARSE:+ (rehearsal)}"

echo "▸ test (Apple silicon)"
quietly swift test --scratch-path "$WORK/build"
count_tests
echo "▸ test (Intel, under Rosetta)"
quietly swift build --build-tests --arch x86_64 --scratch-path "$WORK/build"
tests="$(swift build --build-tests --arch x86_64 --scratch-path "$WORK/build" --show-bin-path)"
for bundle in "$tests"/*.xctest; do
  quietly arch -x86_64 "$(xcrun --find xctest)" "$bundle"
  count_tests
done

echo "▸ build and sign"
APP="$WORK/stage/Shutterkeep.app"
quietly env APP="$APP" SCRATCH="$WORK/build" ARCHS="arm64 x86_64" CONFIG=release \
  BUILD_NUMBER="$(git rev-list --count HEAD)" CODESIGN_IDENTITY="$CODESIGN_IDENTITY" Scripts/build-app.sh
archs=" $(lipo -archs "$APP/Contents/MacOS/Shutterkeep") "
[[ "$archs" == *" arm64 "* && "$archs" == *" x86_64 "* ]] || fail "the app is not universal:$archs"
quietly codesign --verify --deep --strict "$APP"
signature="$(codesign -dvv "$APP" 2>&1)"
grep -q '^Authority=Developer ID Application' <<<"$signature" || fail "the app is not signed with a Developer ID"
grep -q 'flags=.*runtime' <<<"$signature" || fail "the app is not signed with the Hardened Runtime"
grep -q '^Timestamp=' <<<"$signature" || fail "the app's signature has no secure timestamp"

echo "▸ notarize the app"
ditto -c -k --keepParent "$APP" "$WORK/app.zip"
notarize "$WORK/app.zip"
quietly xcrun stapler staple "$APP"

echo "▸ package and notarize the disk image"
NAME="Shutterkeep-$VERSION${REHEARSE:+-rehearsal}.dmg"
ln -s /Applications "$WORK/stage/Applications"
quietly hdiutil create -volname Shutterkeep -srcfolder "$WORK/stage" -format UDZO "$WORK/$NAME"
quietly codesign --sign "$CODESIGN_IDENTITY" --timestamp "$WORK/$NAME"
notarize "$WORK/$NAME"
quietly xcrun stapler staple "$WORK/$NAME"

echo "▸ check it as a download"
# Marked as a browser marks what it saves. spctl only assesses: nothing is opened.
xattr -w com.apple.quarantine "0081;$(printf %x "$(date +%s)");release.sh;" "$WORK/$NAME"
verdict="$(spctl --assess --type open --context context:primary-signature -vv "$WORK/$NAME" 2>&1)" \
  || { echo "$verdict" >&2; fail "Gatekeeper rejects the disk image"; }
grep -q 'source=Notarized Developer ID' <<<"$verdict" || { echo "$verdict" >&2; fail "the disk image is not seen as notarized"; }
mkdir "$WORK/mount"
quietly hdiutil attach -nobrowse -readonly -mountpoint "$WORK/mount" "$WORK/$NAME"
MOUNT="$WORK/mount"
quietly xcrun stapler validate "$MOUNT/Shutterkeep.app"
verdict="$(spctl --assess --type execute -vv "$MOUNT/Shutterkeep.app" 2>&1)" \
  || { echo "$verdict" >&2; fail "Gatekeeper rejects the app"; }
grep -q 'source=Notarized Developer ID' <<<"$verdict" || { echo "$verdict" >&2; fail "the app is not seen as notarized"; }
quietly hdiutil detach "$MOUNT"
MOUNT=""
xattr -d com.apple.quarantine "$WORK/$NAME"

if [ -z "$REHEARSE" ]; then
  [ "$(git rev-parse HEAD)" = "$COMMIT" ] && [ -z "$(git status --porcelain)" ] \
    || fail "the repository changed during the build; v$VERSION was not tagged"
fi
mkdir -p dist
mv -f "$WORK/$NAME" "dist/$NAME"
# From inside dist/, so that `shasum -c` works wherever the two files are downloaded to.
(cd dist && shasum -a 256 "$NAME" > "$NAME.sha256")

echo
if [ -n "$REHEARSE" ]; then
  echo "✓ dist/$NAME is signed and notarized. This was a rehearsal: nothing was tagged."
  exit
fi
git tag -a "v$VERSION" -m "Shutterkeep $VERSION" "$COMMIT"
cat <<DONE
✓ dist/$NAME is signed and notarized, and ${COMMIT:0:7} is tagged v$VERSION.
To publish it:
  git push origin v$VERSION
  gh release create v$VERSION dist/$NAME dist/$NAME.sha256 --verify-tag --title "Shutterkeep $VERSION" --generate-notes
DONE
