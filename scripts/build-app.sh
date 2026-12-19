#!/bin/bash
# Builds TrueLine.app into ./build.
#   scripts/build-app.sh            release build for this Mac's architecture
#   scripts/build-app.sh universal  release build for Apple silicon + Intel
#   SIGN_IDENTITY="Developer ID Application: …" scripts/build-app.sh universal
set -euo pipefail
cd "$(dirname "$0")/.."

MODE="${1:-native}"
APP="build/TrueLine.app"

if [[ "$MODE" == "universal" ]]; then
  swift build -c release --arch arm64 --arch x86_64
  BIN=".build/apple/Products/Release/TrueLine"
else
  swift build -c release
  BIN=".build/release/TrueLine"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/TrueLine"
cp Resources/Info.plist "$APP/Contents/Info.plist"
if [[ ! -f Resources/AppIcon.icns ]]; then
  swift scripts/make-icon.swift Resources/AppIcon.icns
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

IDENTITY="${SIGN_IDENTITY:--}"
codesign --force --options runtime --timestamp=none \
  --entitlements Resources/TrueLine.entitlements \
  --sign "$IDENTITY" "$APP"

echo "Built $APP ($(du -sh "$APP" | cut -f1))"
