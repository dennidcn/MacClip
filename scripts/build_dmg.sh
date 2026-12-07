#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Clipboard History"
VERSION="${VERSION:-1.2.0}"
BUILD_NUMBER="${BUILD_NUMBER:-3}"
UNIVERSAL="${UNIVERSAL:-0}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
SKIP_APP_BUILD="${SKIP_APP_BUILD:-0}"

if [[ ! "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}(-[A-Za-z0-9.]+)?$ ]]; then
    echo "Error: Invalid VERSION '$VERSION' (expected semver like 1.0.0)." >&2
    exit 1
fi
if [[ ! "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
    echo "Error: Invalid BUILD_NUMBER '$BUILD_NUMBER' (expected positive integer)." >&2
    exit 1
fi

BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
DMG_NAME="Clipboard-History-${VERSION}.dmg"
DMG_PATH="$BUILD_DIR/$DMG_NAME"
CHECKSUM_PATH="$DMG_PATH.sha256"

if [[ "$SKIP_APP_BUILD" != "1" || ! -d "$APP_BUNDLE" ]]; then
    VERSION="$VERSION" BUILD_NUMBER="$BUILD_NUMBER" UNIVERSAL="$UNIVERSAL" SIGN_IDENTITY="$SIGN_IDENTITY" \
        "$ROOT_DIR/scripts/build_app.sh"
fi

if [[ ! -d "$APP_BUNDLE" ]]; then
    echo "Error: App bundle not found at $APP_BUNDLE"
    exit 1
fi

codesign --verify --deep --strict "$APP_BUNDLE"

STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/macclip-dmg.XXXXXX")"
RW_DMG="$STAGING_DIR/temp.dmg"
MOUNT_DIR=""

cleanup() {
    if [[ -n "$MOUNT_DIR" && -d "$MOUNT_DIR" ]]; then
        hdiutil detach "$MOUNT_DIR" -force >/dev/null 2>&1 || true
    fi
    rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

echo "Staging DMG contents for $APP_NAME v$VERSION..."
CONTENT_DIR="$STAGING_DIR/content"
mkdir -p "$CONTENT_DIR"

# Preserve bundle structure, symlinks, and code signature exactly.
ditto "$APP_BUNDLE" "$CONTENT_DIR/$APP_NAME.app"
ln -s /Applications "$CONTENT_DIR/Applications"

# Use the app's icon as the mounted DMG volume icon when possible.
if [[ -f "$APP_BUNDLE/Contents/Resources/AppIcon.icns" ]]; then
    cp "$APP_BUNDLE/Contents/Resources/AppIcon.icns" "$CONTENT_DIR/.VolumeIcon.icns"
fi

rm -f "$DMG_PATH" "$CHECKSUM_PATH"

echo "Creating compressed DMG: $DMG_PATH..."
# Create a temporary read-write DMG first so we can mark the custom volume icon if SetFile is available,
# then convert to a compact, internet-ready UDZO image.
hdiutil create \
    -volname "$APP_NAME" \
    -srcfolder "$CONTENT_DIR" \
    -ov \
    -format UDRW \
    "$RW_DMG" >/dev/null

if command -v SetFile >/dev/null 2>&1; then
    MOUNT_DIR="$STAGING_DIR/mnt"
    mkdir -p "$MOUNT_DIR"
    if hdiutil attach -readwrite -noverify -noautoopen -mountpoint "$MOUNT_DIR" "$RW_DMG" >/dev/null 2>&1; then
        SetFile -a C "$MOUNT_DIR" || true
        hdiutil detach "$MOUNT_DIR" >/dev/null
        MOUNT_DIR=""
    fi
fi

hdiutil convert "$RW_DMG" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -ov \
    -o "$DMG_PATH" >/dev/null

# Sign the DMG itself when using a real Developer ID certificate.
if [[ "$SIGN_IDENTITY" != "-" ]]; then
    echo "Signing DMG with $SIGN_IDENTITY..."
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
    codesign --verify --strict "$DMG_PATH"
fi

# Optionally notarize and staple if a notarytool keychain profile is configured.
if [[ -n "$NOTARY_PROFILE" ]]; then
    if [[ "$SIGN_IDENTITY" == "-" ]]; then
        echo "Error: NOTARY_PROFILE requires a Developer ID SIGN_IDENTITY."
        exit 1
    fi
    echo "Submitting $DMG_NAME for notarization (profile: $NOTARY_PROFILE)..."
    xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
    echo "Stapling notarization ticket to $DMG_NAME..."
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"
fi

echo "Generating SHA-256 checksum..."
(cd "$BUILD_DIR" && shasum -a 256 "$DMG_NAME" > "$(basename "$CHECKSUM_PATH")")

DMG_SIZE="$(du -h "$DMG_PATH" | awk '{print $1}')"
SHA256_VAL="$(awk '{print $1}' "$CHECKSUM_PATH")"

echo ""
echo "Release artifacts ready:"
echo "  App:      $APP_BUNDLE"
echo "  DMG:      $DMG_PATH ($DMG_SIZE)"
echo "  SHA-256:  $SHA256_VAL"
echo "  Checksum: $CHECKSUM_PATH"
