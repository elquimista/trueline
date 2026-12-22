#!/bin/bash
# Builds TrueLine.app into ./build.
#   scripts/build-app.sh            release build for this Mac's architecture
#   scripts/build-app.sh universal  release build for Apple silicon + Intel
#   scripts/build-app.sh dev        debug build as "TrueLine Dev", with its own icon,
#                                   settings and data, to run beside the real app
#   SIGN_IDENTITY="Developer ID Application: …" scripts/build-app.sh universal
#
# Signing: with SIGN_IDENTITY unset, local builds use this Mac's Apple Development
# certificate if the keychain has one, and are ad-hoc signed otherwise (and on CI).
# SIGN_IDENTITY=- forces ad-hoc.
#
# Optional environment:
#   SIGN_IDENTITY      codesigning identity (name or SHA-1), or - for ad-hoc
#   MARKETING_VERSION  CFBundleShortVersionString; default: latest v* tag
#   BUILD_NUMBER       CFBundleVersion; default: number of commits in HEAD
set -euo pipefail
cd "$(dirname "$0")/.."

MODE="${1:-native}"
APP="build/TrueLine.app"
ICON="Resources/AppIcon.icns"

if [[ "$MODE" == "dev" ]]; then
  APP="build/TrueLine Dev.app"
  ICON=".build/AppIconDev.icns"
  swift build --product TrueLine
  BIN=".build/debug/TrueLine"
elif [[ "$MODE" == "universal" ]]; then
  swift build -c release --arch arm64 --arch x86_64
  BIN=".build/apple/Products/Release/TrueLine"
else
  swift build -c release
  BIN=".build/release/TrueLine"
fi

# Version: the latest v* tag reachable from HEAD (v1.2.3 → 1.2.3), and the
# number of commits as the build number, unless the caller sets them.
if [[ -z "${MARKETING_VERSION:-}" ]]; then
  LATEST_TAG="$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)"
  if [[ -n "$LATEST_TAG" ]]; then
    MARKETING_VERSION="${LATEST_TAG#v}"
    MARKETING_VERSION="${MARKETING_VERSION%%-*}"
  fi
fi
if [[ -z "${BUILD_NUMBER:-}" ]]; then
  BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || true)"
fi

if pgrep -qf "$PWD/$APP/Contents/MacOS/TrueLine" 2>/dev/null; then
  echo "warning: TrueLine is running from $APP. Quit and reopen it to use this build." >&2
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
if [[ "$MODE" == "dev" ]]; then
  # tel: and sip: links stay with the real app. Only the phone numbers in its own texts come here.
  /usr/libexec/PlistBuddy -c "Set :CFBundleName TrueLine Dev" -c "Set :CFBundleDisplayName TrueLine Dev" \
    -c "Set :CFBundleIdentifier app.trueline.mac.dev" -c "Delete :CFBundleURLTypes:0:CFBundleURLSchemes" \
    -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes array" \
    -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes:0 string app.trueline.mac.dev" "$APP/Contents/Info.plist"
  if [[ scripts/make-icon.swift -nt "$ICON" ]]; then swift -O scripts/make-icon.swift --dev "$ICON"; fi
elif [[ ! -f "$ICON" ]]; then
  swift -O scripts/make-icon.swift "$ICON"
fi
cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"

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
SHOWN_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")"
SHOWN_BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP/Contents/Info.plist")"
echo "Built $APP $SHOWN_VERSION ($SHOWN_BUILD), $(du -sh "$APP" | cut -f1), signed by: ${SIGNER:-ad-hoc}"
