#!/usr/bin/env bash
# Builds, checks and packages a redistributable Fret Positive release into dist/.
#
#   ./scripts/package_release.sh
#       ad hoc signed .zip and .dmg, for testing the release bundle on this Mac
#
#   SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" NOTARY_PROFILE=fretpositive ./scripts/package_release.sh
#       signed with the Hardened Runtime, notarized by Apple and stapled: the build to publish
#
# Environment:
#   VERSION          release version (default 2.0); it names the artifacts and goes into Info.plist
#   SIGN_IDENTITY    codesign identity (default "-", ad hoc)
#   NOTARY_PROFILE   notarytool keychain profile. When set, the app and the disk image are notarized and stapled.
#                    Create one once with:
#                      xcrun notarytool store-credentials <profile> --apple-id <id> --team-id <TEAMID> --password <app-specific password>
#
# Output:
#   dist/FretPositive-v<version>-macos-<arch>.zip
#   dist/FretPositive-v<version>-macos-<arch>.dmg
#   dist/SHA256SUMS.txt
#
# The release bundle is built with REDISTRIBUTABLE=1, so it holds none of the Apple-derived samples in
# live_jam/kit_socal. The checks below fail the release if any are found (see LICENSING_AND_ASSETS.md).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT_DIR/FretPositive.app"
RES="$APP/Contents/Resources"
PLIST="$APP/Contents/Info.plist"
DIST="$ROOT_DIR/dist"
VERSION="${VERSION:-2.0}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
ARCH="$(uname -m)"
NAME="FretPositive-v${VERSION}-macos-${ARCH}"
ZIP="$DIST/$NAME.zip"
DMG="$DIST/$NAME.dmg"

fail() { echo "package_release.sh: FAILED: $*" >&2; exit 1; }
pass() { echo "  [ok] $*"; }

if [ -n "$NOTARY_PROFILE" ] && [ "$SIGN_IDENTITY" = "-" ]; then
  fail "NOTARY_PROFILE is set but SIGN_IDENTITY is ad hoc. Apple notarizes Developer ID signed builds only."
fi

echo "==> 1/6 Building the redistributable bundle (version $VERSION, $ARCH, identity: $SIGN_IDENTITY)"
REDISTRIBUTABLE=1 VERSION="$VERSION" SIGN_IDENTITY="$SIGN_IDENTITY" "$ROOT_DIR/live_jam/build_app.sh"

echo "==> 2/6 Stripping stray metadata"
# .DS_Store files are outside the code signature's seal, and so are extended attributes, so neither removal
# disturbs the signature made by the build. The verification below proves it.
find "$APP" \( -name .DS_Store -o -name '._*' -o -name '.git*' \) -print -delete
xattr -cr "$APP"

echo "==> 3/6 Checking the bundle"
[ -f "$APP/Contents/MacOS/FretPositive" ] && [ -x "$APP/Contents/MacOS/FretPositive" ] \
  || fail "Contents/MacOS/FretPositive is missing or not executable"
pass "Contents/MacOS/FretPositive is executable ($(lipo -archs "$APP/Contents/MacOS/FretPositive"))"

plutil -lint "$PLIST" >/dev/null || fail "Info.plist does not pass plutil -lint"
pass "Info.plist passes plutil -lint"
plist_value() { plutil -extract "$1" raw -o - "$PLIST"; }
[ "$(plist_value CFBundleIdentifier)" = "com.fretpositive.app" ] || fail "CFBundleIdentifier is $(plist_value CFBundleIdentifier), expected com.fretpositive.app"
pass "CFBundleIdentifier is com.fretpositive.app"
[ "$(plist_value LSMinimumSystemVersion)" = "15.0" ] || fail "LSMinimumSystemVersion is $(plist_value LSMinimumSystemVersion), expected 15.0"
pass "LSMinimumSystemVersion is 15.0"
[ "$(plist_value CFBundleShortVersionString)" = "$VERSION" ] || fail "CFBundleShortVersionString is $(plist_value CFBundleShortVersionString), expected $VERSION"
pass "CFBundleShortVersionString is $VERSION (build $(plist_value CFBundleVersion))"
plist_value NSMicrophoneUsageDescription >/dev/null || fail "NSMicrophoneUsageDescription is missing"
pass "NSMicrophoneUsageDescription is present"

for required in LICENSE THIRD_PARTY_LICENSES.md JIT_MPE_LICENSE.txt jit_mpe_s1.bin; do
  [ -s "$RES/$required" ] || fail "Contents/Resources/$required is missing or empty"
  pass "Contents/Resources/$required"
done

[ ! -e "$RES/kit_socal" ] || fail "Contents/Resources/kit_socal is in the bundle: Apple-derived samples must not be redistributed"
pass "Contents/Resources/kit_socal is absent"
SAMPLES="$(find "$APP" -type f \( -iname '*.wav' -o -iname '*.caf' -o -iname '*.aif' -o -iname '*.aiff' -o -iname '*.exs' -o -iname '*.dls' -o -iname '*.sf2' \))"
[ -z "$SAMPLES" ] || fail "sample or instrument files found in the bundle:"$'\n'"$SAMPLES"
pass "no sample or sampler-instrument files anywhere in the bundle"

codesign --verify --deep --strict --verbose=2 "$APP" || fail "codesign --verify --deep --strict rejected the bundle"
pass "codesign --verify --deep --strict"

mkdir -p "$DIST"
rm -f "$ZIP" "$DMG"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/fretpositive_release.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

if [ -n "$NOTARY_PROFILE" ]; then
  echo "==> 4/6 Notarizing the app"
  ditto -c -k --keepParent "$APP" "$STAGE/notarize.zip"
  xcrun notarytool submit "$STAGE/notarize.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
else
  echo "==> 4/6 Notarization skipped (NOTARY_PROFILE is not set)"
fi

echo "==> 5/6 Packaging"
ditto -c -k --keepParent "$APP" "$ZIP"
# Prove the archive round-trips: what a user unzips must still carry a valid signature.
ditto -x -k "$ZIP" "$STAGE/unzipped"
codesign --verify --deep --strict "$STAGE/unzipped/FretPositive.app" || fail "the app inside $ZIP no longer verifies"
pass "$ZIP (unzips to a bundle that passes codesign --verify)"

mkdir "$STAGE/dmg"
ditto "$APP" "$STAGE/dmg/FretPositive.app"
ln -s /Applications "$STAGE/dmg/Applications"
codesign --verify --deep --strict "$STAGE/dmg/FretPositive.app" || fail "the app staged for the disk image no longer verifies"
# hdiutil is used because it exists on every macOS this app supports (15+). Its output, including the
# deprecation notice newer systems print in favour of `diskutil image`, is shown only if it fails.
hdiutil create -volname "Fret Positive" -srcfolder "$STAGE/dmg" -ov -format UDZO "$DMG" >"$STAGE/hdiutil.log" 2>&1 \
  || { cat "$STAGE/hdiutil.log" >&2; fail "hdiutil create failed"; }
hdiutil verify "$DMG" >"$STAGE/hdiutil.log" 2>&1 || { cat "$STAGE/hdiutil.log" >&2; fail "hdiutil verify rejected $DMG"; }
if [ "$SIGN_IDENTITY" != "-" ]; then
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
fi
if [ -n "$NOTARY_PROFILE" ]; then
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
fi
pass "$DMG (hdiutil verify)"

echo "==> 6/6 Checksums"
(cd "$DIST" && shasum -a 256 "$NAME.zip" "$NAME.dmg" > SHA256SUMS.txt && cat SHA256SUMS.txt)

echo
echo "Release artifacts in $DIST:"
ls -lh "$ZIP" "$DMG" "$DIST/SHA256SUMS.txt" | awk '{ print "  " $5 "\t" $9 }'
echo
if [ "$SIGN_IDENTITY" = "-" ]; then
  cat <<NEXT
This build is signed AD HOC. It runs on this Mac; on any other Mac, Gatekeeper will refuse it.
To publish a build that opens everywhere:

  1. Join the Apple Developer Program and install a "Developer ID Application" certificate.
     List your identities:  security find-identity -v -p codesigning
  2. Store notarization credentials once:
       xcrun notarytool store-credentials fretpositive --apple-id <apple-id> --team-id <TEAMID> --password <app-specific password>
  3. Build, sign, notarize and staple in one step:
       SIGN_IDENTITY="Developer ID Application: <Name> (<TEAMID>)" NOTARY_PROFILE=fretpositive ./scripts/package_release.sh
  4. Check the result the way Gatekeeper will:
       spctl --assess --type execute --verbose=4 FretPositive.app
NEXT
elif [ -z "$NOTARY_PROFILE" ]; then
  cat <<NEXT
This build is signed with "$SIGN_IDENTITY" but NOT notarized. Gatekeeper still warns on other Macs.
Notarize and staple by running again with NOTARY_PROFILE set:
  SIGN_IDENTITY="$SIGN_IDENTITY" NOTARY_PROFILE=<profile> ./scripts/package_release.sh
NEXT
else
  echo "This build is Developer ID signed, notarized and stapled. Publish the .dmg (or .zip) with SHA256SUMS.txt."
fi
