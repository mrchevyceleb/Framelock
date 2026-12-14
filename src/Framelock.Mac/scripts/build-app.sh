#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MAC_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="${1:-$MAC_ROOT/dist}"
APP_BUNDLE="$DIST_DIR/Framelock.app"
VERSION="${FRAMELOCK_VERSION:-1.0.0}"

echo "==> Building Framelock (Release, Apple Silicon arm64)..."
cd "$MAC_ROOT"
swift build -c release --arch arm64

BIN_PATH="$MAC_ROOT/.build/arm64-apple-macosx/release/Framelock"
if [[ ! -f "$BIN_PATH" ]]; then
    BIN_PATH="$(swift build -c release --arch arm64 --show-bin-path)/Framelock"
fi
if [[ ! -f "$BIN_PATH" ]]; then
    echo "ERROR: Built binary not found at $BIN_PATH" >&2
    exit 1
fi

echo "==> Packaging $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/Framelock"
chmod +x "$APP_BUNDLE/Contents/MacOS/Framelock"

# Generate native .icns icon
ICONSET_TMP="$(mktemp -d)/AppIcon.iconset"
swift "$SCRIPT_DIR/generate-icon.swift" "$ICONSET_TMP"
iconutil -c icns "$ICONSET_TMP" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$ICONSET_TMP")"

printf 'APPLFLCK' > "$APP_BUNDLE/Contents/PkgInfo"

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>Framelock</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.framelock.mac</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Framelock</string>
    <key>CFBundleDisplayName</key>
    <string>Framelock</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.video</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Framelock captures your display, windows, regions, and native macOS system audio using ScreenCaptureKit.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Framelock records your microphone alongside desktop audio and keeps separate editing tracks for Fix Audio.</string>
    <key>NSCameraUsageDescription</key>
    <string>Framelock captures your webcam for standalone camera recordings or picture-in-picture overlays.</string>
</dict>
</plist>
EOF

echo "==> Ad-hoc code signing..."
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Built: $APP_BUNDLE"
"$BIN_PATH" --version
