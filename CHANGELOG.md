# Changelog

## 1.2.0

### Updates & Release Pipeline
- **Automatic Updates (Sparkle 2)**: Integrated Sparkle 2 with EdDSA-signed GitHub Releases updates (`appcast.xml`).
- **Menu Bar & Settings Controls**: Added **Check for Updates…** to the menu bar menu and an **Updates** section in Settings with an **Automatically check for updates** toggle and version indicator.
- **Release Packaging**: Updated `scripts/build_app.sh` to embed and inside-out sign `Sparkle.framework`, and added `scripts/release.sh` to build universal DMGs, generate EdDSA-signed `appcast.xml` feeds, and publish GitHub Releases.

## 1.1.0

### Security & Privacy
- **Optional Encrypted Vault (AES-256-GCM)**: Encrypt saved `history.json` and `images/*.png` on disk with a passphrase derived via PBKDF2-HMAC-SHA256 (600,000 iterations, domain-separated AAD), with inline unlock UI, menu-bar Lock/Unlock, and optional auto-lock on system sleep.
- **Optional Memory-Only Mode**: Keep unpinned text, files, and screenshots strictly in RAM (never written to disk) while still persisting pinned items.
- **Terminal Auto-Paste Guard**: Multi-line and trailing-newline clips targeting terminal emulators (`Terminal`, `iTerm2`, `Warp`, `Ghostty`, `Alacritty`, `kitty`, `WezTerm`, `Hyper`, `Prompt`, `Tabby`, `Rio`) copy to the clipboard instead of sending `⌘V`, preventing accidental command execution. Text clips ending in a newline show a `· ↵` indicator.
- **Screen-Sharing Privacy**: Hides the clipboard popup from screen sharing and screenshots by default (`NSWindow.SharingType.none`), configurable in Settings.
- **App Exclusions & Deeper Concealed Filtering**: Automatically ignores 16 common password managers by bundle ID when concealed-copy protection is enabled, adds a Settings UI to exclude custom apps, and inspects all `pasteboardItems` for concealed markers.
- **Hardened Storage, Paste & Packaging**:
  - Verifies `pasteboard.changeCount` right before synthesizing `⌘V` to close clipboard race conditions.
  - Prevents deduplication from overwriting `rtfData` on pinned items.
  - Flushes `delete`, `clearUnpinned`, and `clearAllIncludingPinned` immediately, sweeps orphan images and `history.corrupt-*` backups, prevents async TIFF resurrection after clears, and revokes `LazyImageTIFFProvider` on item deletion.
  - Enforces symlink-safe file reads (`O_NOFOLLOW`), strict PNG/TIFF container validation (`CGImageSourceGetType`), Finder file-path count limits, NUL-separated file-list hashing, and allowlist validation + `plutil -lint` in build scripts.

## 1.0.0

### Highlights
- **Windows-style Clipboard History (`⇧⌘C` default, optional `⌃V` preset)**: Draggable floating popup with live search, filter tabs (`All`, `Pinned`, `Text`, `Images`), `⌘1`–`⌘9` quick-paste, `⇧↵` plain-text paste, and `⌘P` pinning.
- **Rich Content & Privacy**: Captures plain/rich text, URLs, `#hex` color swatches, PNG/TIFF images, and Finder files; respects `org.nspasteboard.ConcealedType` / transient markers; auto-wipes unpinned items after 1 hour (configurable) and on wake/quit.
- **Easy macOS Installer**: Packaged as a compressed drag-to-Applications `.dmg` with SHA-256 verification.

### Performance & Reliability
- **268× faster live search**: Added precompiled search queries and a single-pass ASCII case-insensitive scanner with automatic Unicode diacritic-insensitive fallback.
- **Zero-jank scrolling & hover**: Cached filtered items, counts, and per-row display metrics; moved thumbnail decoding off the main thread with a 32 MB memory-bounded `NSCache` and async cache pre-warming.
- **57× faster image pasting**: Promises `.tiff` lazily via `NSPasteboardItemDataProvider` while writing `.png` eagerly, eliminating main-thread uncompressed TIFF stalls on large screenshots.
- **Reliable auto-paste**: Replaced polling with cancellable `NSWorkspace` activation observers and isolated synthetic `⌘V` events (`.privateState`) so held modifier keys cannot leak into pastes.
- **Lower idle energy & hardened storage**: Added timer coalescing tolerance, off-main-thread TIFF-to-PNG encoding, zero-copy incremental SHA-256 hashing, coalesced background saves, atomic `0600` file writes, and Settings hotkey-recorder cleanup on window close/resign.
