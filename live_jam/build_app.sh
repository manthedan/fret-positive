#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LIVE_DIR="$ROOT_DIR/live_jam"
APP_DIR="$ROOT_DIR/LiveJam.app"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"

echo "Building LiveJam.app..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR"

# 1. Compile native macOS SwiftUI app sharing the EXACT same core audio/DSP/FSM files!
swiftc -O \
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
  "$LIVE_DIR/gui/RousseauStageView.swift" \
  "$LIVE_DIR/gui/JamStudioViewModel.swift" \
  "$LIVE_DIR/gui/JamStudioView.swift" \
  "$LIVE_DIR/gui/LiveJamApp.swift" \
  -o "$MACOS_DIR/LiveJam"

# 2. Bundle Studio SoCal Drum Kit & MIT JIT-MPE S-s1 weights (403 KB) inside Resources
if [ -d "$LIVE_DIR/kit_socal" ]; then
  cp -R "$LIVE_DIR/kit_socal" "$RES_DIR/kit_socal"
fi
if [ -f "$LIVE_DIR/models/jit_mpe_s1.bin" ]; then
  cp "$LIVE_DIR/models/jit_mpe_s1.bin" "$RES_DIR/jit_mpe_s1.bin"
fi

# 3. Write Info.plist with Microphone usage description so macOS shows the real native prompt
cat > "$CONTENTS/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>LiveJam</string>
    <key>CFBundleIdentifier</key>
    <string>com.livejam.studio</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>LiveJam</string>
    <key>CFBundleDisplayName</key>
    <string>Live Acoustic Jam Studio</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.4</string>
    <key>CFBundleVersion</key>
    <string>14</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Live Acoustic Jam Studio listens to your acoustic guitar in real time on-device so the band and orchestra can follow your timing, dynamics, and solos.</string>
</dict>
</plist>
EOF

# 4. Ad-hoc sign the bundle so macOS Gatekeeper / TCC Microphone permission works cleanly
codesign --force --deep --sign - "$APP_DIR" >/dev/null 2>&1 || true

echo "Built $APP_DIR successfully!"
