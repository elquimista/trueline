#!/bin/bash
# Builds TrueLine.app into ./build.
#   scripts/build-app.sh            release build for this Mac's architecture
#   scripts/build-app.sh universal  release build for Apple silicon + Intel
#   SIGN_IDENTITY="Developer ID Application: …" scripts/build-app.sh universal
#
# Signing: with SIGN_IDENTITY unset, local builds use this Mac's Apple Development
# certificate if the keychain has one, and are ad-hoc signed otherwise (and on CI).
# SIGN_IDENTITY=- forces ad-hoc.
#
# Optional environment:
#   SIGN_IDENTITY      codesigning identity (name or SHA-1), or - for ad-hoc
#   MARKETING_VERSION  sets CFBundleShortVersionString, e.g. 1.2.0
#   BUILD_NUMBER       sets CFBundleVersion, e.g. 42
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
if [[ -n "${MARKETING_VERSION:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $MARKETING_VERSION" "$APP/Contents/Info.plist"
fi
if [[ -n "${BUILD_NUMBER:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"
fi
if [[ ! -f Resources/AppIcon.icns ]]; then
  swift scripts/make-icon.swift Resources/AppIcon.icns
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

if [[ -n "${SIGN_IDENTITY:-}" ]]; then
  IDENTITY="$SIGN_IDENTITY"
  # Notarization needs a secure timestamp; ad-hoc builds skip it to stay offline.
  if [[ "$IDENTITY" == "-" ]]; then TIMESTAMP="--timestamp=none"; else TIMESTAMP="--timestamp"; fi
else
  # Local builds sign with this Mac's Apple Development certificate when there is
  # one, so macOS keeps microphone and Contacts permissions across rebuilds.
  IDENTITY="-"
  if [[ -z "${CI:-}" ]]; then
    DEV_HASH="$(security find-identity -v -p codesigning 2>/dev/null \
      | awk '/"Apple Development: / && !found { print $2; found = 1 }' || true)"
    if [[ -n "$DEV_HASH" ]]; then IDENTITY="$DEV_HASH"; fi
  fi
  TIMESTAMP="--timestamp=none"
fi

codesign --force --options runtime "$TIMESTAMP" \
  --entitlements Resources/TrueLine.entitlements \
  --sign "$IDENTITY" "$APP"

SIGNER="$(codesign -dvv "$APP" 2>&1 | sed -n '1,/^Authority=/s/^Authority=//p' || true)"
echo "Built $APP ($(du -sh "$APP" | cut -f1)), signed by: ${SIGNER:-ad-hoc}"
