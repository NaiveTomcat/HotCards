#!/bin/bash
set -euo pipefail

CONFIG="${1:-Release}"
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

DERIVED="$ROOT/build/DerivedData-ipa"
PAYLOAD="$ROOT/build/Payload"
IPA="$ROOT/build/AirCardHotdog.ipa"

echo "==> Building AirCardHotdog ($CONFIG) for iOS with the BTQCLGS649 team..."
mkdir -p "$ROOT/build"
xcodebuild -project AirCardHotdog.xcodeproj \
    -scheme AirCardHotdog \
    -configuration "$CONFIG" \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$DERIVED" \
    build

APP="$DERIVED/Build/Products/${CONFIG}-iphoneos/AirCardHotdog.app"
if [ ! -d "$APP" ]; then
    echo "Error: AirCardHotdog.app not found at $APP"
    exit 1
fi

echo "==> Verifying the signature..."
codesign --verify --strict --verbose=2 "$APP"
codesign -dv --verbose=4 "$APP" 2>&1 | grep -E "Identifier=|TeamIdentifier=|Authority="

echo "==> Packaging the IPA..."
if [ -d "$PAYLOAD" ]; then
    rm -rf "$PAYLOAD"
fi
mkdir -p "$PAYLOAD"
cp -R "$APP" "$PAYLOAD/AirCardHotdog.app"
if [ -f "$IPA" ]; then
    rm -f "$IPA"
fi
(cd "$ROOT/build" && zip -qr "AirCardHotdog.ipa" Payload)
rm -rf "$PAYLOAD"

echo "==> Done: $IPA"
ls -lh "$IPA"
