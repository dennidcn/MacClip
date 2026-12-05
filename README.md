# MacClip — Windows-Style Clipboard History for macOS

A lightweight, native macOS (Swift + AppKit + SwiftUI + Carbon) menu-bar clipboard manager inspired by Windows `Win + V`.

## Features
- **Global Shortcut (default `⇧⌘C`)**:
  - Opens a draggable floating popup near your cursor. Change it with the Shortcut Recorder in Settings; shortcuts that would block typing or override system commands (like `⌘C`/`⌘V`) are rejected.
  - **Windows-style `Win + V`**: swap Control and Command in *System Settings → Keyboard → Keyboard Shortcuts → Modifier Keys*, then pick the **Windows-style (`⌃V`)** preset. Your physical Command (next to Space) + V then opens the history. (Without the swap, `⌃V` would take over Control+V in terminals and editors, so it isn't the default.)
- **Auto-Paste into Active App**:
  - Clicking an item or pressing `Return` restores it and immediately pastes into your previously focused app (requires one-time Accessibility permission; gracefully falls back to copying if not granted). The paste is only sent once that app is confirmed to be in front; otherwise the item is just left on your clipboard.
  - Press **`Shift + Return`** to paste any text clip as **Plain Text** (stripping formatting).
  - Quick-paste your top 9 items with **`⌘1`–`⌘9`**.
- **Auto-Wipe After 1 Hour**:
  - Unpinned items automatically expire and wipe after **1 hour** (configurable in Settings: 30m, 1h, 8h, 24h, or Never).
  - **Pinned items** (`⌘P`) stay saved until you unpin or delete them.
- **Rich Content & Privacy**:
  - Captures text, rich text, URLs, `#hex` color swatches, images/screenshots (with thumbnails), and copied Finder files. Very large copies are skipped (text over 5 MB, images over 30 MB or 40 megapixels).
  - Skips copies that the source app marks as concealed or transient using the [nspasteboard.org](http://nspasteboard.org) convention (e.g. 1Password). Password managers that don't set these markers will still be captured.
  - Live search bar + filter tabs (**All**, **Pinned**, **Text**, **Images**).

## Build & Run
From the repository root:
```bash
chmod +x scripts/build_app.sh
./scripts/build_app.sh
open "build/Clipboard History.app"
```

To install permanently into Applications (also enables *Launch at Login*):
```bash
cp -R "build/Clipboard History.app" /Applications/
```

> **One-time permission for auto-paste**: Open *System Settings → Privacy & Security → Accessibility* and enable **Clipboard History** (or click **Enable** in the popup banner). Without it, selecting an item still copies it cleanly to your clipboard.

The script signs the app ad-hoc with hardened runtime. To sign for distribution, pass your identity and bundle ID (then notarize with `xcrun notarytool`):
```bash
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" BUNDLE_ID="io.github.yourname.macclip" ./scripts/build_app.sh
```

Running the tests (`swift test`) requires a full Xcode install; the Command Line Tools alone don't include the swift-testing macros.

## Privacy & Storage
- History is stored locally in `~/Library/Application Support/MacClip/` (`history.json` plus an `images/` folder). Nothing is sent over the network.
- The folder is readable only by your user account and is excluded from Time Machine backups.
- Files are **not encrypted**. Unpinned items are removed once they expire (and expired items are pruned when the app quits), but pinned items and items kept under the "Never" retention setting stay on disk until you delete them.
- The app isn't sandboxed, because auto-paste needs the Accessibility permission to send ⌘V to other apps.
