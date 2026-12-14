#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MAC_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="${1:-$MAC_ROOT/dist}"
VERSION="${FRAMELOCK_VERSION:-1.0.0}"
DMG_PATH="$DIST_DIR/Framelock-${VERSION}-mac-arm64.dmg"

"$SCRIPT_DIR/build-app.sh" "$DIST_DIR"

echo "==> Creating DMG at $DMG_PATH..."
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

cp -R "$DIST_DIR/Framelock.app" "$STAGE_DIR/Framelock.app"
ln -s /Applications "$STAGE_DIR/Applications"

rm -f "$DMG_PATH"
hdiutil create \
    -volname "Framelock" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH"

shasum -a 256 "$DMG_PATH"
echo "==> DMG ready: $DMG_PATH"
