#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Clipboard History"
EXECUTABLE_NAME="MacClip"
# Use a reverse-DNS identifier you control when publishing builds, e.g. io.github.<you>.macclip.
# Changing it resets the app's saved settings and its Accessibility / Login Item approvals.
BUNDLE_ID="${BUNDLE_ID:-com.macclip.clipboardhistory}"
VERSION="${VERSION:-1.2.0}"
BUILD_NUMBER="${BUILD_NUMBER:-3}"
UNIVERSAL="${UNIVERSAL:-0}"
SU_FEED_URL="${SU_FEED_URL:-https://github.com/dennidcn/MacClip/releases/latest/download/appcast.xml}"
SPARKLE_PUBLIC_KEY="${SPARKLE_PUBLIC_KEY:-9hD4EcGLAXCDnRrKPnfXlAFu70haR0uYP+w+G/GmIMQ=}"

if [[ ! "$BUNDLE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
    echo "Error: Invalid BUNDLE_ID '$BUNDLE_ID' (must be reverse-DNS alphanumeric/hyphen segments)." >&2
    exit 1
fi
if [[ ! "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}(-[A-Za-z0-9.]+)?$ ]]; then
    echo "Error: Invalid VERSION '$VERSION' (expected semver like 1.0.0)." >&2
    exit 1
fi
if [[ ! "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
    echo "Error: Invalid BUILD_NUMBER '$BUILD_NUMBER' (expected positive integer)." >&2
    exit 1
fi
if [[ -n "$SPARKLE_PUBLIC_KEY" && ! "$SPARKLE_PUBLIC_KEY" =~ ^[A-Za-z0-9+/=]+$ ]]; then
    echo "Error: Invalid SPARKLE_PUBLIC_KEY (expected base64)." >&2
    exit 1
fi
if [[ -n "$SU_FEED_URL" && ! "$SU_FEED_URL" =~ ^https://[^[:space:]\<\&\"\']+$ ]]; then
    echo "Error: Invalid SU_FEED_URL '$SU_FEED_URL' (expected HTTPS URL)." >&2
    exit 1
fi
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
FRAMEWORKS_DIR="$CONTENTS/Frameworks"
RESOURCES_DIR="$CONTENTS/Resources"

cd "$ROOT_DIR"

SWIFT_BUILD_ARGS=(-c release --product "$EXECUTABLE_NAME")
if [[ "${SWIFT_DISABLE_SANDBOX:-0}" == "1" ]]; then
    SWIFT_BUILD_ARGS+=(--disable-sandbox)
fi
if [[ "$UNIVERSAL" == "1" ]]; then
    echo "Building $EXECUTABLE_NAME $VERSION (universal arm64 + x86_64 release)..."
    SWIFT_BUILD_ARGS+=(--arch arm64 --arch x86_64)
else
    echo "Building $EXECUTABLE_NAME $VERSION (release)..."
fi

swift build "${SWIFT_BUILD_ARGS[@]}"

BIN_PATH="$(swift build "${SWIFT_BUILD_ARGS[@]}" --show-bin-path)/$EXECUTABLE_NAME"
if [[ ! -f "$BIN_PATH" ]]; then
    echo "Error: Release binary not found at $BIN_PATH"
    exit 1
fi

echo "Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$FRAMEWORKS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/$EXECUTABLE_NAME"
chmod +x "$MACOS_DIR/$EXECUTABLE_NAME"

# Embed Sparkle.framework from SwiftPM artifacts.
SPARKLE_FW="$(find "$ROOT_DIR/.build/artifacts" -path "*/macos-*/Sparkle.framework" -type d 2>/dev/null | head -n 1 || true)"
if [[ -z "$SPARKLE_FW" ]]; then
    SPARKLE_FW="$(find "$ROOT_DIR/.build" -name "Sparkle.framework" -type d 2>/dev/null | head -n 1 || true)"
fi
if [[ -z "$SPARKLE_FW" ]]; then
    echo "Error: Sparkle.framework not found under .build" >&2
    exit 1
fi
ditto "$SPARKLE_FW" "$FRAMEWORKS_DIR/Sparkle.framework"

# Generate native .icns icon directly in Swift
swift - "$RESOURCES_DIR/AppIcon.icns" <<'SWIFT_ICON'
import AppKit
import ImageIO
import UniformTypeIdentifiers

let outputPath = CommandLine.arguments[1]
let entries: [(Int, String)] = [
    (16, "icp4"),
    (32, "icp5"),
    (32, "ic11"),
    (64, "ic12"),
    (128, "ic07"),
    (256, "ic13"),
    (256, "ic08"),
    (512, "ic14"),
    (512, "ic09"),
    (1024, "ic10")
]

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
var pngCache: [Int: Data] = [:]

func renderPNG(px: Int) -> Data {
    if let cached = pngCache[px] { return cached }
    let s = CGFloat(px)
    let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx

    let bounds = NSRect(x: 0, y: 0, width: s, height: s)
    let inset = s * 0.08
    let card = bounds.insetBy(dx: inset, dy: inset)
    let radius = s * 0.22
    let bgPath = NSBezierPath(roundedRect: card, xRadius: radius, yRadius: radius)

    let gradient = NSGradient(
        starting: NSColor(srgbRed: 0.16, green: 0.48, blue: 0.96, alpha: 1.0),
        ending: NSColor(srgbRed: 0.28, green: 0.22, blue: 0.84, alpha: 1.0)
    )!
    gradient.draw(in: bgPath, angle: -55)

    // Crisp SF Symbol clipboard centered
    if let sym = NSImage(systemSymbolName: "list.clipboard.fill", accessibilityDescription: nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: s * 0.44, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        let configured = sym.withSymbolConfiguration(cfg) ?? sym
        let aspect = configured.size.width / max(1, configured.size.height)
        let targetH = s * 0.50
        let targetW = targetH * aspect
        let drawRect = NSRect(
            x: (s - targetW) / 2,
            y: (s - targetH) / 2,
            width: targetW,
            height: targetH
        )
        configured.draw(in: drawRect)
    }

    NSGraphicsContext.restoreGraphicsState()

    let cgImg = ctx.makeImage()!
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cgImg, nil)
    CGImageDestinationFinalize(dest)
    let result = data as Data
    pngCache[px] = result
    return result
}

var body = Data()
for (px, fourCC) in entries {
    let png = renderPNG(px: px)
    var chunkLen = UInt32(8 + png.count).bigEndian
    body.append(fourCC.data(using: .ascii)!)
    body.append(Data(bytes: &chunkLen, count: 4))
    body.append(png)
}

var icns = Data()
var totalLen = UInt32(8 + body.count).bigEndian
icns.append("icns".data(using: .ascii)!)
icns.append(Data(bytes: &totalLen, count: 4))
icns.append(body)

try icns.write(to: URL(fileURLWithPath: outputPath))
SWIFT_ICON

cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Clipboard History</string>
    <key>CFBundleExecutable</key>
    <string>$EXECUTABLE_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Clipboard History</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>SUEnableAutomaticChecks</key>
    <true/>
    <key>SUFeedURL</key>
    <string>$SU_FEED_URL</string>
    <key>SUPublicEDKey</key>
    <string>$SPARKLE_PUBLIC_KEY</string>
</dict>
</plist>
EOF
plutil -lint "$CONTENTS/Info.plist" >/dev/null

# Sign bundle inside-out per Sparkle 2 requirements (avoiding deprecated --deep signing).
# Ad-hoc (-) by default for open-source releases; enables Hardened Runtime + timestamp automatically
# when a "Developer ID Application: ..." SIGN_IDENTITY is supplied.
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
echo "Signing $APP_BUNDLE (identity: $SIGN_IDENTITY)..."
CODESIGN_FLAGS=(--force --sign "$SIGN_IDENTITY")
if [[ "$SIGN_IDENTITY" != "-" ]]; then
    CODESIGN_FLAGS+=(--options runtime --timestamp)
fi

SPARKLE_DEST="$FRAMEWORKS_DIR/Sparkle.framework"
SPARKLE_VER="$SPARKLE_DEST/Versions/B"
for component in \
    "$SPARKLE_VER/XPCServices/Installer.xpc" \
    "$SPARKLE_VER/XPCServices/Downloader.xpc" \
    "$SPARKLE_VER/Autoupdate" \
    "$SPARKLE_VER/Updater.app" \
    "$SPARKLE_DEST" \
    "$APP_BUNDLE"
do
    if [[ -e "$component" ]]; then
        codesign "${CODESIGN_FLAGS[@]}" "$component"
    fi
done

codesign --verify --deep --strict "$APP_BUNDLE"
echo "Done! Built: $APP_BUNDLE (v$VERSION)"
