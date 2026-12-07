import Testing
import Foundation
import Carbon
import AppKit
import UniformTypeIdentifiers
@testable import MacClipCore

@MainActor
struct MacClipTests {
    private func makeFixture() -> (dir: URL, suite: String, settings: AppSettings, store: ClipboardStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacClipTests-\(UUID().uuidString)", isDirectory: true)
        let suite = "MacClipTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = AppSettings(defaults: defaults)
        let store = ClipboardStore(storageDirectory: dir, settings: settings)
        return (dir, suite, settings, store)
    }

    private func cleanup(_ dir: URL, _ suite: String) {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    @Test func defaultHotkeyIsShiftCommandC() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        #expect(f.settings.hotkey == .defaultClipboard)
        #expect(HotkeyFormatter.displayString(for: f.settings.hotkey) == "⇧⌘C")
        #expect(HotkeyFormatter.displayString(for: .windowsStyle) == "⌃V")
        #expect(HotkeyConfig.defaultClipboard.validationMessage == nil)
        #expect(HotkeyConfig.windowsStyle.validationMessage == nil)
    }

    @Test func hotkeyValidationRejectsTypingAndSystemShortcuts() {
        // Shift-only would block typing a capital letter everywhere.
        #expect(HotkeyConfig(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(shiftKey)).validationMessage != nil)
        // ⌘C / ⌘V / ⌘Q would hijack copy, paste and quit in every app.
        #expect(HotkeyConfig(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey)).validationMessage != nil)
        #expect(HotkeyConfig(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey)).validationMessage != nil)
        #expect(HotkeyConfig(keyCode: UInt32(kVK_ANSI_Q), modifiers: UInt32(cmdKey)).validationMessage != nil)
        #expect(HotkeyConfig(keyCode: UInt32(kVK_ANSI_Z), modifiers: UInt32(cmdKey | shiftKey)).validationMessage != nil)
        // Ordinary combinations are fine.
        #expect(HotkeyConfig(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey | optionKey)).validationMessage == nil)
    }

    @Test func defaultRetentionIsOneHour() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        #expect(f.settings.retentionDuration == .oneHour)
        #expect(f.settings.retentionDuration.timeInterval == 3600)
    }

    @Test func defaultPopupPositionRemembersLastLocation() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        #expect(f.settings.popupPosition == .rememberLast)
        #expect(f.settings.savedPopupOrigin == nil)

        f.settings.savedPopupOrigin = CGPoint(x: 420.5, y: 280.0)
        #expect(f.settings.savedPopupOrigin == CGPoint(x: 420.5, y: 280.0))

        // Reload from same UserDefaults suite to verify persistence
        let defaults = UserDefaults(suiteName: f.suite)!
        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.savedPopupOrigin == CGPoint(x: 420.5, y: 280.0))
    }

    @Test func deduplicationMovesItemToTopAndPreservesPin() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        let t0 = Date(timeIntervalSince1970: 1_000)
        let t1 = Date(timeIntervalSince1970: 1_100)
        let t2 = Date(timeIntervalSince1970: 1_200)

        let first = f.store.addText("alpha", sourceAppName: "Notes", now: t0)!
        f.store.togglePin(id: first.id)
        _ = f.store.addText("beta", sourceAppName: "Safari", now: t1)
        let deduped = f.store.addText("alpha", sourceAppName: "Terminal", now: t2)!

        #expect(f.store.items.count == 2)
        #expect(f.store.items[0].id == first.id)
        #expect(f.store.items[0].isPinned)
        #expect(deduped.sourceAppName == "Terminal")
        #expect(deduped.lastCopiedAt == t2)
    }

    @Test func autoWipeExpiresUnpinnedItemsAfterOneHourButKeepsPinned() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        let base = Date(timeIntervalSince1970: 10_000)
        let oldUnpinned = f.store.addText("expired snippet", now: base)!
        let oldPinned = f.store.addText("pinned snippet", now: base)!
        f.store.togglePin(id: oldPinned.id)

        let recentUnpinned = f.store.addText("fresh snippet", now: base.addingTimeInterval(3500))!

        // Check at +3601s (just over 1 hour after base)
        let removedCount = f.store.pruneExpired(now: base.addingTimeInterval(3601))

        #expect(removedCount == 1)
        #expect(!f.store.items.contains(where: { $0.id == oldUnpinned.id }))
        #expect(f.store.items.contains(where: { $0.id == oldPinned.id }))
        #expect(f.store.items.contains(where: { $0.id == recentUnpinned.id }))
    }

    @Test func clearUnpinnedKeepsPinnedItems() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        let kept = f.store.addText("keep me")!
        f.store.togglePin(id: kept.id)
        _ = f.store.addText("clear me 1")
        _ = f.store.addText("clear me 2")

        f.store.clearUnpinned()

        #expect(f.store.items.count == 1)
        #expect(f.store.items[0].text == "keep me")
    }

    @Test func maxLimitEvictsOldestUnpinnedOnly() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        f.settings.maxHistoryCount = 10
        let pinned = f.store.addText("pinned oldest")!
        f.store.togglePin(id: pinned.id)

        for i in 1...15 {
            _ = f.store.addText("item \(i)")
        }

        #expect(f.store.unpinnedCount == 10)
        #expect(f.store.pinnedCount == 1)
        #expect(f.store.items.contains(where: { $0.id == pinned.id }))
    }

    @Test func persistenceRoundTripAndImageCleanup() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        let imgItem = f.store.addImage(pngData: fakePNG, width: 100, height: 50, sourceAppName: "Preview")!
        let imgURL = f.store.imageURL(for: imgItem)!
        #expect(FileManager.default.fileExists(atPath: imgURL.path))

        // Saves are debounced onto a background queue; force the write before reloading.
        f.store.flush()

        // History is private to the user.
        let attrs = try? FileManager.default.attributesOfItem(atPath: f.dir.appendingPathComponent("history.json").path)
        #expect((attrs?[.posixPermissions] as? Int) == 0o600)

        // Reload store from disk
        let reloaded = ClipboardStore(storageDirectory: f.dir, settings: f.settings)
        #expect(reloaded.items.count == 1)
        #expect(reloaded.items[0].kind == .image)
        #expect(reloaded.items[0].imageWidth == 100)

        // Deleting removes image file on disk
        reloaded.delete(id: imgItem.id)
        #expect(!FileManager.default.fileExists(atPath: imgURL.path))
    }

    @Test func urlAndHexColorDetectionAndSearch() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        let urlItem = f.store.addText("https://apple.com/macos", sourceAppName: "Safari")!
        let hexItem = f.store.addText("#1a73e8", sourceAppName: "Figma")!

        #expect(urlItem.isURL)
        #expect(urlItem.detectedHexColor == nil)
        #expect(!hexItem.isURL)
        #expect(hexItem.detectedHexColor != nil)

        #expect(f.store.filteredItems(filter: .all, query: "figma").count == 1)
        #expect(f.store.filteredItems(filter: .text, query: "apple").count == 1)
        #expect(f.store.filteredItems(filter: .images, query: "").isEmpty)
    }

    @Test func unsafeImageFileNamesAreRejected() {
        #expect(ClipboardStore.isSafeImageFileName("\(UUID().uuidString).png"))
        #expect(!ClipboardStore.isSafeImageFileName("../../Documents/important.pdf"))
        #expect(!ClipboardStore.isSafeImageFileName("../\(UUID().uuidString).png"))
        #expect(!ClipboardStore.isSafeImageFileName("notes.png"))
    }

    @Test func tamperedImagePathIsDroppedOnLoadAndNeverDeleted() throws {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        // A file outside the images folder that a tampered history.json points at.
        let victim = f.dir.appendingPathComponent("victim.txt")
        try Data("keep".utf8).write(to: victim)

        let json = """
        [{"id":"\(UUID().uuidString)","kind":"image","imageFileName":"../victim.txt","contentHash":"x",
          "createdAt":"2000-01-01T00:00:00Z","lastCopiedAt":"2000-01-01T00:00:00Z","isPinned":false}]
        """
        try Data(json.utf8).write(to: f.dir.appendingPathComponent("history.json"))

        let reloaded = ClipboardStore(storageDirectory: f.dir, settings: f.settings)
        #expect(reloaded.items.isEmpty)
        #expect(FileManager.default.fileExists(atPath: victim.path))
    }

    @Test func corruptHistoryIsKeptAsideInsteadOfOverwritten() throws {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        try Data("not json".utf8).write(to: f.dir.appendingPathComponent("history.json"))
        let reloaded = ClipboardStore(storageDirectory: f.dir, settings: f.settings)
        #expect(reloaded.items.isEmpty)

        let names = try FileManager.default.contentsOfDirectory(atPath: f.dir.path)
        #expect(names.contains(where: { $0.hasPrefix("history.corrupt-") }))
    }

    @Test func concealedPasteboardTypeDetection() {
        let concealed: [NSPasteboard.PasteboardType] = [
            .string,
            NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        ]
        #expect(ClipboardMonitor.containsConcealedType(concealed))
        #expect(!ClipboardMonitor.containsConcealedType([.string, .rtf]))
    }

    @Test func viewModelClampsSelectionAndTracksCountsOnStoreMutations() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        let a = f.store.addText("alpha")!
        let b = f.store.addText("beta")!
        let c = f.store.addText("gamma")!

        let vm = ClipboardPopupViewModel(store: f.store)
        #expect(vm.visibleItems.count == 3)
        #expect(vm.totalItemCount == 3)
        #expect(vm.pinnedCount == 0)
        #expect(vm.unpinnedCount == 3)

        // Select the last item and delete it; selectedIndex must clamp immediately (not observe stale willSet array).
        vm.selectedIndex = 2
        f.store.delete(id: a.id)
        #expect(vm.visibleItems.count == 2)
        #expect(vm.selectedIndex == 1)
        #expect(vm.selectedItem?.id == b.id)

        // Pinning must update counts and visibleItems immediately without changing selectedIndex.
        f.store.togglePin(id: c.id)
        #expect(vm.pinnedCount == 1)
        #expect(vm.unpinnedCount == 1)
        #expect(vm.visibleItems.first?.isPinned == true)
    }

    @Test func asciiFastPathAndUnicodeDiacriticSearchMatchEquivalently() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        let cafe = f.store.addText("Best café in town", sourceAppName: "Notes")!
        let plain = f.store.addText("Plain cafe latte", sourceAppName: "Safari")!
        let ligature = f.store.addText("Open ﬁle now", sourceAppName: "Preview")!

        #expect(cafe.matches(query: "cafe"))
        #expect(cafe.matches(query: "CAFÉ"))
        #expect(plain.matches(query: "café"))
        #expect(plain.matches(query: "SAFARI"))
        #expect(ligature.matches(query: "file"))
        #expect(!plain.matches(query: "nonexistent"))
    }

    @Test func lineCountPreviewHexAndURLDetectionEdgeCases() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        let crlf = f.store.addText("line1\r\nline2\r\nline3")!
        #expect(crlf.lineCount == 3)

        let longText = "   " + String(repeating: "a", count: 450) + "   "
        let longItem = f.store.addText(longText)!
        #expect(longItem.previewText.count == 401)
        #expect(longItem.previewText.hasSuffix("…"))

        let shortHex = f.store.addText("  #0f8  ")!
        #expect(shortHex.detectedHexColor != nil)
        #expect(!shortHex.isURL)

        let upperURL = f.store.addText("  HTTPS://EXAMPLE.COM/path  ")!
        #expect(upperURL.isURL)
        #expect(upperURL.detectedHexColor == nil)
    }

    @Test func lazyImagePasteboardProvidesPNGAndOnDemandTIFF() throws {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        // Minimal valid 1x1 PNG created via CoreGraphics
        let ctx = CGContext(
            data: nil,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let cgImage = ctx.makeImage()!
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let pngData = rep.representation(using: .png, properties: [:])!

        let imgItem = f.store.addImage(pngData: pngData, width: 4, height: 4, sourceAppName: "Preview")!
        let pb = NSPasteboard(name: NSPasteboard.Name("MacClipTests-\(UUID().uuidString)"))
        let monitor = ClipboardMonitor(pasteboard: pb, store: f.store, settings: f.settings)
        let pasteService = PasteService(pasteboard: pb, store: f.store, monitor: monitor, settings: f.settings)

        #expect(pasteService.writeItemToPasteboard(imgItem, asPlainText: false))
        #expect(pb.data(forType: .png) == pngData)
        let tiffData = pb.data(forType: .tiff)
        #expect(tiffData != nil && !(tiffData?.isEmpty ?? true))
    }

    @Test func chronologicalInsertionPreservesRecencyOrder() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)
        let t3 = Date(timeIntervalSince1970: 3_000)

        let newest = f.store.addText("newest", now: t3)!
        let middle = f.store.addText("middle", now: t2)!
        let oldest = f.store.addText("oldest", now: t1)!

        #expect(f.store.items.map(\.id) == [newest.id, middle.id, oldest.id])
    }

    // MARK: - Security Hardening Regression Tests

    @Test func ignoredAppBundleIDMatching() {
        #expect(ClipboardMonitor.shouldIgnoreApp(bundleID: "com.apple.Passwords", ignoreConcealed: true))
        #expect(ClipboardMonitor.shouldIgnoreApp(bundleID: "com.apple.keychainaccess", ignoreConcealed: true))
        #expect(ClipboardMonitor.shouldIgnoreApp(bundleID: "com.bitwarden.desktop", ignoreConcealed: true))
        #expect(ClipboardMonitor.shouldIgnoreApp(bundleID: "org.keepassxc.keepassxc", ignoreConcealed: true))
        #expect(!ClipboardMonitor.shouldIgnoreApp(bundleID: "com.apple.Notes", ignoreConcealed: true))
        // Default password-manager exclusion follows ignoreConcealed; custom exclusions always apply.
        #expect(!ClipboardMonitor.shouldIgnoreApp(bundleID: "com.bitwarden.desktop", ignoreConcealed: false))
        #expect(ClipboardMonitor.shouldIgnoreApp(
            bundleID: "com.example.SecretApp",
            ignoreConcealed: false,
            customIgnoredBundleIDs: ["com.example.secretapp"]
        ))
    }

    @Test func multiItemPasteboardConcealedTypeDetection() {
        let pb = NSPasteboard(name: NSPasteboard.Name("MacClipTests-\(UUID().uuidString)"))
        pb.clearContents()

        let normalItem = NSPasteboardItem()
        normalItem.setString("benign", forType: .string)

        let concealedItem = NSPasteboardItem()
        concealedItem.setString("s3cr3t", forType: .string)
        concealedItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))

        pb.writeObjects([normalItem, concealedItem])
        #expect(ClipboardMonitor.pasteboardContainsConcealedType(pb))
    }

    @Test func pinnedItemRTFCannotBePoisonedByDeduplication() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        let pinned = f.store.addText("safe command", rtfData: nil)!
        f.store.togglePin(id: pinned.id)

        let maliciousRTF = Data("{\\rtf1 evil payload}".utf8)
        let afterDedupe = f.store.addText("safe command", rtfData: maliciousRTF)!
        #expect(afterDedupe.id == pinned.id)
        #expect(afterDedupe.isPinned)
        #expect(afterDedupe.rtfData == nil)

        // Unpinned items still update their RTF payload to match the latest copy.
        let unpinned = f.store.addText("ordinary note", rtfData: nil)!
        let updated = f.store.addText("ordinary note", rtfData: maliciousRTF)!
        #expect(updated.id == unpinned.id)
        #expect(updated.rtfData == maliciousRTF)
    }

    @Test func pasteGuardRejectsStalePasteboardChangeCount() {
        #expect(PasteService.shouldSynthesizePaste(
            frontmostPID: 42,
            targetPID: 42,
            currentChangeCount: 10,
            expectedChangeCount: 10
        ))
        #expect(!PasteService.shouldSynthesizePaste(
            frontmostPID: 42,
            targetPID: 42,
            currentChangeCount: 11,
            expectedChangeCount: 10
        ))
        #expect(!PasteService.shouldSynthesizePaste(
            frontmostPID: 99,
            targetPID: 42,
            currentChangeCount: 10,
            expectedChangeCount: 10
        ))
    }

    @Test func clearAllWipesCorruptHistoryAndOrphanImagesImmediately() throws {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        let orphanImg = f.store.imagesDirectory.appendingPathComponent("\(UUID().uuidString).png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: orphanImg)
        let corruptHistory = f.dir.appendingPathComponent("history.corrupt-20260101-000000-deadbeef.json")
        try Data("secret".utf8).write(to: corruptHistory)

        let genBefore = f.store.clearGeneration
        // Even when `items` is empty, Clear Everything must sweep orphan images & corrupt backups immediately.
        f.store.clearAllIncludingPinned()

        #expect(f.store.clearGeneration > genBefore)
        #expect(!FileManager.default.fileExists(atPath: orphanImg.path))
        #expect(!FileManager.default.fileExists(atPath: corruptHistory.path))
    }

    @Test func lazyImageProviderRevokesOnItemDelete() throws {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        let ctx = CGContext(
            data: nil,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
        let pngData = rep.representation(using: .png, properties: [:])!

        let imgItem = f.store.addImage(pngData: pngData, width: 4, height: 4)!
        let pb = NSPasteboard(name: NSPasteboard.Name("MacClipTests-\(UUID().uuidString)"))
        let monitor = ClipboardMonitor(pasteboard: pb, store: f.store, settings: f.settings)
        let pasteService = PasteService(pasteboard: pb, store: f.store, monitor: monitor, settings: f.settings)

        #expect(pasteService.writeItemToPasteboard(imgItem, asPlainText: false))
        #expect(pb.data(forType: .png) == pngData)
        // Deleting the item must revoke the lazy provider so it stops serving TIFF data.
        f.store.delete(id: imgItem.id)
        let tiffData = pb.data(forType: .tiff)
        #expect(tiffData == nil || tiffData?.isEmpty == true)
    }

    @Test func imageFormatValidationRejectsMismatchedContainer() {
        let ctx = CGContext(
            data: nil,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
        let pngData = rep.representation(using: .png, properties: [:])!
        let tiffData = rep.tiffRepresentation!

        #expect(ClipboardMonitor.acceptableImageSize(pngData, expectedType: .png) != nil)
        #expect(ClipboardMonitor.acceptableImageSize(tiffData, expectedType: .tiff) != nil)
        #expect(ClipboardMonitor.acceptableImageSize(tiffData, expectedType: .png) == nil)
        #expect(ClipboardMonitor.acceptableImageSize(pngData, expectedType: .tiff) == nil)
    }

    @Test func symlinkHistoryAndImageFilesAreNotFollowed() throws {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        // Create a valid PNG outside storageDirectory and symlink it inside images/.
        let ctx = CGContext(
            data: nil,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
        let pngData = rep.representation(using: .png, properties: [:])!

        let outsidePNG = FileManager.default.temporaryDirectory
            .appendingPathComponent("macclip-outside-\(UUID().uuidString).png")
        try pngData.write(to: outsidePNG)
        defer { try? FileManager.default.removeItem(at: outsidePNG) }

        let symlinkName = "\(UUID().uuidString).png"
        let symlinkURL = f.store.imagesDirectory.appendingPathComponent(symlinkName)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsidePNG)

        #expect(ClipboardStore.readFileNoFollow(at: symlinkURL, maxBytes: ClipboardMonitor.maxImageBytes) == nil)

        // Symlinked history.json must not be read on load.
        let outsideHistory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macclip-history-\(UUID().uuidString).json")
        let validJSON = """
        [{"id":"\(UUID().uuidString)","kind":"text","text":"leaked","contentHash":"abc",
          "createdAt":"2026-01-01T00:00:00Z","lastCopiedAt":"2026-01-01T00:00:00Z","isPinned":false}]
        """
        try Data(validJSON.utf8).write(to: outsideHistory)
        defer { try? FileManager.default.removeItem(at: outsideHistory) }

        let historyLink = f.dir.appendingPathComponent("history.json")
        try? FileManager.default.removeItem(at: historyLink)
        try FileManager.default.createSymbolicLink(at: historyLink, withDestinationURL: outsideHistory)

        let reloaded = ClipboardStore(storageDirectory: f.dir, settings: f.settings)
        #expect(reloaded.items.isEmpty)
    }

    @Test func fileListHashDistinguishesNewlineInFilename() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        let singleWithNewline = f.store.addFiles(["/tmp/a\n/tmp/b"])!
        let twoFiles = f.store.addFiles(["/tmp/a", "/tmp/b"])!

        #expect(f.store.items.count == 2)
        #expect(singleWithNewline.contentHash != twoFiles.contentHash)
    }

    @Test func screenCaptureProtectionDefaultsEnabledAndHistoryCountClamped() {
        let f = makeFixture()
        defer { cleanup(f.dir, f.suite) }

        #expect(f.settings.hideFromScreenCapture)

        let defaults = UserDefaults(suiteName: f.suite)!
        defaults.set(999_999, forKey: "macclip.maxHistoryCount")
        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.maxHistoryCount == AppSettings.maxHistoryCountLimit)
    }
}
