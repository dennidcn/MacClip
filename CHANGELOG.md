# Changelog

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
