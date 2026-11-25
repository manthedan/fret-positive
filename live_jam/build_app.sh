#!/usr/bin/env bash
# Builds FretPositive.app at the repository root.
#
#   ./live_jam/build_app.sh                       local development build, signed ad hoc
#   REDISTRIBUTABLE=1 ./live_jam/build_app.sh     release build (same as --redistributable): leaves out
#                                                 live_jam/kit_socal, so the bundle holds no third-party samples
#
# Environment:
#   VERSION         CFBundleShortVersionString (default 2.0)
#   BUILD_NUMBER    CFBundleVersion (default: VERSION without its dots, so 2.0 -> 20)
#   SIGN_IDENTITY   codesign identity (default "-", ad hoc). A real identity, such as
#                   "Developer ID Application: Name (TEAMID)", signs with the Hardened Runtime, a secure
#                   timestamp and live_jam/entitlements.plist, ready for notarization.
#
# scripts/package_release.sh wraps this into a checked .zip / .dmg release.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REDISTRIBUTABLE="${REDISTRIBUTABLE:-0}"
for arg in "$@"; do
  case "$arg" in
    --redistributable) REDISTRIBUTABLE=1 ;;
    *) echo "build_app.sh: unknown argument: $arg" >&2; exit 2 ;;
  esac
done
VERSION="${VERSION:-2.0}"
BUILD_NUMBER="${BUILD_NUMBER:-${VERSION//./}}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
LIVE_DIR="$ROOT_DIR/live_jam"
APP_DIR="$ROOT_DIR/FretPositive.app"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"

echo "Building FretPositive.app..."
rm -rf "$APP_DIR" "$ROOT_DIR/LiveJam.app"
mkdir -p "$MACOS_DIR" "$RES_DIR"

# 1. Compile native macOS SwiftUI app sharing the EXACT same core audio/DSP/FSM files!
swiftc -I "$LIVE_DIR/RealtimeAudio" -target "$(uname -m)-apple-macosx15.0" -O -DACCELERATE_NEW_LAPACK -Xcc -DACCELERATE_NEW_LAPACK \
  -parse-as-library \
  -framework SwiftUI \
  -framework AppKit \
  -framework AVFoundation \
  -framework CoreAudio \
  -framework AudioToolbox \
  -framework Accelerate \
  -framework UniformTypeIdentifiers \
  "$LIVE_DIR/StateMachines.swift" \
  "$LIVE_DIR/ChordChart.swift" \
  "$LIVE_DIR/StudioDrumRack.swift" \
  "$LIVE_DIR/LiveMusicalEar.swift" \
  "$LIVE_DIR/JITMPECore.swift" \
  "$LIVE_DIR/PolyphonicGuitarTracker.swift" \
  "$LIVE_DIR/LiveBandBrain.swift" \
  "$LIVE_DIR/AudioEngine.swift" \
  "$LIVE_DIR/gui/StageSignal.swift" \
  "$LIVE_DIR/gui/StageTheme.swift" \
  "$LIVE_DIR/gui/ChordShapes.swift" \
  "$LIVE_DIR/gui/RousseauStageView.swift" \
  "$LIVE_DIR/gui/FretboardGlowView.swift" \
  "$LIVE_DIR/gui/StageViews.swift" \
  "$LIVE_DIR/gui/ChartViews.swift" \
  "$LIVE_DIR/gui/DeckViews.swift" \
  "$LIVE_DIR/gui/JamStudioViewModel.swift" \
  "$LIVE_DIR/gui/JamStudioView.swift" \
  "$LIVE_DIR/gui/LiveJamApp.swift" \
  -o "$MACOS_DIR/FretPositive"

# 2. Resources: the MIT JIT-MPE S-s1 weights (404 KB) and every licence notice the bundle must carry.
#    The SoCal studio kit is copied into local development builds only. It is extracted from Apple's Logic Pro
#    sound library and may not be redistributed (see LICENSING_AND_ASSETS.md); without it the app plays its
#    built-in acoustic kit.
if [ "$REDISTRIBUTABLE" = "1" ]; then
  echo "Redistributable build: live_jam/kit_socal is left out (the built-in acoustic kit plays instead)."
elif [ -d "$LIVE_DIR/kit_socal" ]; then
  cp -R "$LIVE_DIR/kit_socal" "$RES_DIR/kit_socal"
fi
if [ -f "$LIVE_DIR/models/jit_mpe_s1.bin" ]; then
  cp "$LIVE_DIR/models/jit_mpe_s1.bin" "$RES_DIR/jit_mpe_s1.bin"
fi
cp "$ROOT_DIR/LICENSE" "$RES_DIR/LICENSE"
cp "$ROOT_DIR/THIRD_PARTY_LICENSES.md" "$RES_DIR/THIRD_PARTY_LICENSES.md"
cp "$LIVE_DIR/models/JIT_MPE_LICENSE.txt" "$RES_DIR/JIT_MPE_LICENSE.txt"

# 2b. Draw the app icon procedurally (sunburst soundhole + beat ring) -> Resources/AppIcon.icns
#     Non-fatal: if icon tooling is unavailable the app still builds, just with the generic icon.
ICON_TMP="$(mktemp -d "${TMPDIR:-/tmp}/livejam_icon.XXXXXX")"
if swiftc -O -framework AppKit "$LIVE_DIR/gui/make_icon.swift" -o "$ICON_TMP/make_icon" \
   && "$ICON_TMP/make_icon" "$ICON_TMP/AppIcon.iconset" \
   && iconutil -c icns "$ICON_TMP/AppIcon.iconset" -o "$RES_DIR/AppIcon.icns"; then
  :
else
  echo "Note: app icon generation skipped (swiftc/iconutil step failed)."
fi
rm -rf "$ICON_TMP"

# 3. Write Info.plist with Microphone usage description so macOS shows the real native prompt
cat > "$CONTENTS/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>FretPositive</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.fretpositive.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>FretPositive</string>
    <key>CFBundleDisplayName</key>
    <string>Fret Positive</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 Fret Positive Contributors. MIT License.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Fret Positive listens to your acoustic guitar in real time on-device so the band and orchestra can follow your timing, dynamics, and solos.</string>
</dict>
</plist>
EOF

# 4. Sign the bundle. Finder metadata is removed first: codesign refuses to seal it.
#    Ad hoc (the default) is enough for Gatekeeper and the microphone prompt on the Mac that built it. A real
#    identity signs for distribution: Hardened Runtime, secure timestamp and the microphone entitlement.
find "$APP_DIR" \( -name .DS_Store -o -name '._*' \) -delete
xattr -cr "$APP_DIR"
if [ "$SIGN_IDENTITY" = "-" ]; then
  codesign --force --deep --sign - "$APP_DIR"
else
  codesign --force --deep --options runtime --entitlements "$LIVE_DIR/entitlements.plist" --timestamp \
    --sign "$SIGN_IDENTITY" "$APP_DIR"
fi

echo "Built $APP_DIR successfully! (version $VERSION, build $BUILD_NUMBER)"
