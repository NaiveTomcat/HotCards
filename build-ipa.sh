#!/bin/bash
set -euo pipefail

# Builds HotCards for iOS and packages it as an IPA.
#
#   ./build-ipa.sh                               unsigned: build/HotCards-unsigned.ipa
#   DEVELOPMENT_TEAM=XXXXXXXXXX ./build-ipa.sh   signed with that team's certificate: build/HotCards.ipa
#
# The project carries no signing team of its own.

CONFIG="${1:-Release}"
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

DERIVED="$ROOT/build/DerivedData-ipa"
PAYLOAD="$ROOT/build/Payload"
APP="$DERIVED/Build/Products/${CONFIG}-iphoneos/HotCards.app"

if [ -n "${DEVELOPMENT_TEAM:-}" ]; then
    SIGNING=(DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM")
    IPA="$ROOT/build/HotCards.ipa"
    LABEL="signed with team $DEVELOPMENT_TEAM"
else
    SIGNING=(CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGN_ENTITLEMENTS="" CODE_SIGNING_ALLOWED=NO)
    IPA="$ROOT/build/HotCards-unsigned.ipa"
    LABEL="unsigned"
fi

echo "==> Generating the Xcode project..."
xcodegen generate

echo "==> Building HotCards ($CONFIG) for iOS, $LABEL..."
mkdir -p "$ROOT/build"
xcodebuild -project HotCards.xcodeproj \
    -scheme HotCards \
    -configuration "$CONFIG" \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$DERIVED" \
    "${SIGNING[@]}" \
    build

if [ ! -d "$APP" ]; then
    echo "Error: HotCards.app not found at $APP"
    exit 1
fi

if [ -n "${DEVELOPMENT_TEAM:-}" ]; then
    echo "==> Verifying the signature..."
    codesign --verify --strict --verbose=2 "$APP"
    codesign -dv --verbose=4 "$APP" 2>&1 | grep -E "Identifier=|TeamIdentifier=|Authority="
fi

echo "==> Packaging the IPA..."
if [ -d "$PAYLOAD" ]; then
    rm -rf "$PAYLOAD"
fi
mkdir -p "$PAYLOAD"
cp -R "$APP" "$PAYLOAD/HotCards.app"
if [ -f "$IPA" ]; then
    rm -f "$IPA"
fi
(cd "$ROOT/build" && zip -qr "$(basename "$IPA")" Payload)
rm -rf "$PAYLOAD"

echo "==> Done: $IPA"
ls -lh "$IPA"
