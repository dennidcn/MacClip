#!/usr/bin/env bash
set -euo pipefail

# Builds a universal Clipboard History.app + DMG + SHA-256 checksum, generates an EdDSA-signed
# Sparkle 2 appcast.xml, and optionally publishes a GitHub Release.
#
# Usage:
#   scripts/release.sh --version 1.2.0 --build 3 [--sparkle-key <base64>] [--sparkle-account <name>] [--notes-file <md>] [--native] [--publish] [--allow-unsigned]

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

VERSION=""
BUILD="3"
UNIVERSAL="1"
SPARKLE_PUBLIC_KEY="${SPARKLE_PUBLIC_KEY:-}"
SPARKLE_ACCOUNT="${SPARKLE_ACCOUNT:-macclip}"
PUBLISH=false
ALLOW_UNSIGNED=false
NOTES_FILE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) VERSION="$2"; shift 2 ;;
        --build) BUILD="$2"; shift 2 ;;
        --sparkle-key) SPARKLE_PUBLIC_KEY="$2"; shift 2 ;;
        --sparkle-account) SPARKLE_ACCOUNT="$2"; shift 2 ;;
        --notes-file) NOTES_FILE="$2"; shift 2 ;;
        --native) UNIVERSAL="0"; shift ;;
        --universal) UNIVERSAL="1"; shift ;;
        --publish) PUBLISH=true; shift ;;
        --allow-unsigned) ALLOW_UNSIGNED=true; shift ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
done

if [[ -z "$VERSION" ]]; then
    echo "Usage: scripts/release.sh --version <x.y.z> [--build <n>] [--sparkle-key <base64>] [--sparkle-account <name>] [--notes-file <md>] [--native] [--publish] [--allow-unsigned]" >&2
    exit 1
fi
if [[ ! "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}(-[A-Za-z0-9.]+)?$ ]]; then
    echo "Error: Invalid VERSION '$VERSION' (expected semver like 1.2.0)." >&2
    exit 1
fi
if [[ ! "$BUILD" =~ ^[0-9]+$ ]]; then
    echo "Error: Invalid BUILD '$BUILD' (expected positive integer)." >&2
    exit 1
fi
if [[ "$PUBLISH" == true && "$ALLOW_UNSIGNED" == true ]]; then
    echo "Error: refusing to publish an unsigned Sparkle appcast (--publish cannot be combined with --allow-unsigned)." >&2
    exit 1
fi

BUILD_ENV=(
    "VERSION=$VERSION"
    "BUILD_NUMBER=$BUILD"
    "UNIVERSAL=$UNIVERSAL"
)
if [[ -n "$SPARKLE_PUBLIC_KEY" ]]; then
    BUILD_ENV+=("SPARKLE_PUBLIC_KEY=$SPARKLE_PUBLIC_KEY")
fi
env "${BUILD_ENV[@]}" "$ROOT_DIR/scripts/build_dmg.sh"

DMG_NAME="Clipboard-History-${VERSION}.dmg"
DMG_PATH="$ROOT_DIR/build/$DMG_NAME"
CHECKSUM_PATH="${DMG_PATH}.sha256"
DMG_SIZE="$(stat -f%z "$DMG_PATH")"
DMG_URL="https://github.com/dennidcn/MacClip/releases/download/v${VERSION}/${DMG_NAME}"
PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"

# Look for Sparkle's sign_update helper (on PATH or inside SwiftPM Sparkle artifacts).
SIGN_UPDATE="$(command -v sign_update || true)"
if [[ -z "$SIGN_UPDATE" ]] && [[ -x "$ROOT_DIR/.build/artifacts/sparkle/Sparkle/bin/sign_update" ]]; then
    SIGN_UPDATE="$ROOT_DIR/.build/artifacts/sparkle/Sparkle/bin/sign_update"
fi

ED_SIG_ATTR=""
if [[ -n "$SIGN_UPDATE" ]]; then
    echo "Signing $DMG_NAME for Sparkle appcast (Keychain account: $SPARKLE_ACCOUNT)..."
    SIG_OUT="$("$SIGN_UPDATE" --account "$SPARKLE_ACCOUNT" "$DMG_PATH")"
    # sign_update prints: sparkle:edSignature="..." length="..."
    ED_SIG_ATTR="$(echo "$SIG_OUT" | sed -n 's/.*\(sparkle:edSignature="[^"]*"\).*/\1/p')"
fi

if [[ -z "$ED_SIG_ATTR" ]]; then
    if [[ "$ALLOW_UNSIGNED" == true ]]; then
        echo "Warning: writing unsigned appcast.xml (--allow-unsigned was set)." >&2
    else
        echo "Error: Sparkle EdDSA signature was not generated (sign_update missing or failed). Pass --allow-unsigned only for local dry-runs." >&2
        exit 1
    fi
fi

APPCAST_PATH="$ROOT_DIR/build/appcast.xml"
cat > "$APPCAST_PATH" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>Clipboard History Changelog</title>
    <link>https://github.com/dennidcn/MacClip/releases</link>
    <description>Most recent updates to Clipboard History (MacClip) for macOS.</description>
    <language>en</language>
    <item>
      <title>Clipboard History ${VERSION}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:version>${BUILD}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <sparkle:fullReleaseNotesLink>https://github.com/dennidcn/MacClip/releases/tag/v${VERSION}</sparkle:fullReleaseNotesLink>
      <enclosure url="${DMG_URL}" length="${DMG_SIZE}" type="application/octet-stream" ${ED_SIG_ATTR}/>
    </item>
  </channel>
</rss>
EOF

echo "Wrote $APPCAST_PATH"

if [[ "$PUBLISH" == true ]]; then
    ARGS=(
        "release" "create" "v${VERSION}"
        "$DMG_PATH" "$CHECKSUM_PATH" "$APPCAST_PATH"
        "--title" "MacClip v${VERSION}"
    )
    if [[ -n "$NOTES_FILE" ]]; then
        ARGS+=("--notes-file" "$NOTES_FILE")
    else
        DEFAULT_NOTES="$(cat <<NOTES_EOF
### First-Launch Note (Unnotarized Build)
If macOS shows *"Apple could not verify 'Clipboard History' is free of malware..."*, drag **Clipboard History.app** to **Applications** and run:
\`\`\`bash
xattr -dr com.apple.quarantine "/Applications/Clipboard History.app"
\`\`\`
*(Or open **System Settings → Privacy & Security** and click **Open Anyway**.)*

### Verify Download (Optional)
\`\`\`bash
shasum -a 256 -c ${DMG_NAME}.sha256
\`\`\`
NOTES_EOF
)"
        ARGS+=("--notes" "$DEFAULT_NOTES" "--generate-notes")
    fi
    gh "${ARGS[@]}"
fi
