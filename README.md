# MacClip — Windows-Style Clipboard History for macOS

A lightweight, native macOS (Swift + AppKit + SwiftUI + Carbon) menu-bar clipboard manager inspired by Windows `Win + V`.

<p align="center">
  <img src="assets/hero.png" alt="MacClip floating clipboard history popup in macOS Dark Mode and Light Mode showing text, #hex color swatches, image thumbnails, URLs, and Finder files" width="840" />
</p>
<p align="center">
  <em>Native frosted-glass popup in Dark &amp; Light Mode — with pinned items, <code>#hex</code> color swatches, image thumbnails, URLs, Finder files, and <code>⌘1</code>–<code>⌘9</code> quick-paste.</em>
</p>

## Download & Install (macOS 14+)

1. Download **`Clipboard-History-1.2.0.dmg`** from the [latest GitHub Release](https://github.com/dennidcn/MacClip/releases/latest).
2. Double-click the `.dmg` and drag **Clipboard History.app** into **Applications**.
3. Open **Clipboard History** from Applications (it lives in your menu bar — no Dock icon).
4. *(Optional, one-time for instant auto-paste)*: Open **System Settings → Privacy & Security → Accessibility** and enable **Clipboard History** (or click **Enable** in the popup banner). Without Accessibility permission, selecting an item still copies it cleanly to your clipboard.

> **Verify download (optional):**
> ```bash
> shasum -a 256 -c Clipboard-History-1.2.0.dmg.sha256
> ```
>
> **“Apple could not verify ‘Clipboard History’ is free of malware…”?**
> Public builds are ad-hoc signed without Apple notarization. After dragging **Clipboard History.app** into **Applications**, clear the macOS quarantine attribute in Terminal:
> ```bash
> xattr -dr com.apple.quarantine "/Applications/Clipboard History.app"
> ```
> Alternatively, open **System Settings → Privacy & Security** and click **Open Anyway**. Future updates delivered via Sparkle are cryptographically verified against MacClip's EdDSA release key.

## Features
- **Global Shortcut (default `⇧⌘C`)**:
  - Opens a draggable floating popup near your cursor or remembered position. Change it with the Shortcut Recorder in Settings; shortcuts that would block typing or override system commands (like `⌘C`/`⌘V`) are rejected.
  - **Windows-style `Win + V`**: swap Control and Command in *System Settings → Keyboard → Keyboard Shortcuts → Modifier Keys*, then pick the **Windows-style (`⌃V`)** preset. Your physical Command (next to Space) + V then opens the history. (Without the swap, `⌃V` would take over Control+V in terminals and editors, so it isn't the default.)
- **Fast Auto-Paste into Active App**:
  - Clicking an item or pressing `Return` restores it and pastes into your previously focused app using event-driven activation detection (gracefully falls back to copying if Accessibility permission is not granted).
  - Press **`Shift + Return`** to paste any text clip as **Plain Text** (stripping formatting).
  - Quick-paste your top 9 items with **`⌘1`–`⌘9`** (or **`⇧⌘1`–`⇧⌘9`** for plain text).
- **Auto-Wipe After 1 Hour**:
  - Unpinned items automatically expire and wipe after **1 hour** (configurable in Settings: 30m, 1h, 8h, 24h, or Never), including immediately on wake from sleep and on app quit.
  - **Pinned items** (`⌘P`) stay saved until you unpin or delete them.
- **Rich Content, Speed & Privacy**:
  - Captures text, rich text, URLs, `#hex` color swatches, images/screenshots (with async thumbnails and lazy TIFF pasteboard promises), and copied Finder files. Very large copies are skipped (text over 5 MB, images over 30 MB or 40 megapixels).
  - Skips copies that the source app marks as concealed or transient using the [nspasteboard.org](http://nspasteboard.org) convention (e.g. 1Password). Password managers that don't set these markers will still be captured.
  - Instant live search bar + filter tabs (**All**, **Pinned**, **Text**, **Images**).
- **Automatic Updates (Sparkle 2)**:
  - EdDSA-signed updates delivered directly from GitHub Releases (`appcast.xml`). Check manually anytime via **Check for Updates…** in the menu bar or **Settings → Updates**, or toggle automatic background checks.

### Instant Search & Filter Tabs

<p align="center">
  <img src="assets/search-and-filters.png" alt="MacClip live search filtering across code, URLs, and files alongside the Images filter tab showing screenshot and graphic thumbnails" width="840" />
</p>
<p align="center">
  <em>Filter your clipboard history in real time by keyword, source app, or content type (All, Pinned, Text, Images).</em>
</p>

### Settings, Shortcut Recorder & Auto-Wipe

<p align="center">
  <img src="assets/settings.png" alt="MacClip Settings window showing the global shortcut recorder, Windows-style preset, auto-paste behavior, Accessibility status, and 1-hour auto-wipe retention" width="660" />
</p>
<p align="center">
  <em>Configure your global shortcut (including the Windows-style <code>⌃V</code> preset), auto-paste behavior, retention duration, and privacy options.</em>
</p>

## Build from Source & Package a Release DMG

Build the `.app` bundle:
```bash
./scripts/build_app.sh
open "build/Clipboard History.app"
```

Build the drag-to-Applications `.dmg` installer and `.sha256` checksum:
```bash
VERSION=1.2.0 BUILD_NUMBER=3 ./scripts/build_dmg.sh
```
This outputs:
- `build/Clipboard History.app`
- `build/Clipboard-History-1.2.0.dmg`
- `build/Clipboard-History-1.2.0.dmg.sha256`

### Releasing with Sparkle 2 Updates

The release public key (`SUPublicEDKey`) is configured in `scripts/build_app.sh` (matching the private key in your macOS Keychain under the `macclip` account, generated via `.build/artifacts/sparkle/Sparkle/bin/generate_keys --account macclip`).

To build a universal (Apple Silicon + Intel) DMG, sign the Sparkle `appcast.xml`, and publish a GitHub Release:
```bash
./scripts/release.sh --version 1.2.0 --build 3 --publish
```

To build a universal signed & notarized release DMG with an Apple Developer ID certificate:
```bash
VERSION=1.2.0 \
BUILD_NUMBER=3 \
UNIVERSAL=1 \
BUNDLE_ID="io.github.yourname.macclip" \
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="your-notarytool-profile" \
./scripts/build_dmg.sh
```

Running `swift test` requires a full Xcode install; the Command Line Tools alone don't include the `swift-testing` macros.

## Privacy & Storage
- Clipboard history is stored locally in `~/Library/Application Support/MacClip/` (`history.json` plus an `images/` folder) and is never sent over the network. The only network request MacClip makes is an optional Sparkle 2 update check against GitHub Releases (`appcast.xml`), which can be disabled in **Settings → Updates**.
- The folder (`0700`) and files (`0600`, written atomically without following symlinks) are readable only by your user account and excluded from Time Machine backups.
- **Optional Encrypted Vault (AES-256-GCM)**: Enable passphrase-protected encryption in Settings to encrypt `history.json` and saved images on disk (PBKDF2-HMAC-SHA256, 600,000 iterations, with optional auto-lock on sleep). Without encryption enabled, saved files are stored in plaintext.
- **Optional Memory-Only Mode**: Enable *Keep unpinned history in memory only* in Settings so transient unpinned clips and screenshots stay strictly in RAM and never touch disk (only pinned items are saved).
- **Screen-Sharing & Terminal Safeguards**: The popup is hidden from screen sharing and screenshots by default (`NSWindow.SharingType.none`), major password managers are excluded by bundle ID alongside concealed pasteboard types (plus custom excluded apps in Settings), and multi-line/newline clips targeting terminals copy to the clipboard instead of auto-pasting `⌘V`.
- The app isn't sandboxed, because auto-paste needs the Accessibility permission to send ⌘V to other apps.
