import Foundation
import AppKit
import Combine
import CryptoKit
import ImageIO

@MainActor
public final class ClipboardStore: ObservableObject {
    @Published public private(set) var items: [ClipboardItem] = []

    public let storageDirectory: URL
    public let imagesDirectory: URL
    private let historyFileURL: URL
    private let settings: AppSettings
    private let fileManager = FileManager.default
    /// Downsampled thumbnails only (never full-resolution images); NSCache evicts under memory pressure.
    private let thumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 120
        return cache
    }()
    /// Longest edge of list thumbnails in pixels (rows draw at most 260pt wide, so 2x for Retina).
    private static let thumbnailMaxPixelSize = 520

    /// History is written off the main thread, debounced so bursts of copies cause a single write.
    private let writeQueue = DispatchQueue(label: "MacClip.history-writer", qos: .utility)
    private var pendingSave: DispatchWorkItem?
    private static let saveDebounce: TimeInterval = 0.3

    public init(storageDirectory: URL? = nil, settings: AppSettings? = nil) {
        self.settings = settings ?? .shared
        if let customDir = storageDirectory {
            self.storageDirectory = customDir
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.storageDirectory = appSupport.appendingPathComponent("MacClip", isDirectory: true)
        }
        self.imagesDirectory = self.storageDirectory.appendingPathComponent("images", isDirectory: true)
        self.historyFileURL = self.storageDirectory.appendingPathComponent("history.json", isDirectory: false)

        ensureDirectoriesExist()
        hardenStorage()
        load()
    }

    private static let directoryPermissions: Int = 0o700
    private static let filePermissions: Int = 0o600

    private func ensureDirectoriesExist() {
        let attrs: [FileAttributeKey: Any] = [.posixPermissions: Self.directoryPermissions]
        try? fileManager.createDirectory(at: storageDirectory, withIntermediateDirectories: true, attributes: attrs)
        try? fileManager.createDirectory(at: imagesDirectory, withIntermediateDirectories: true, attributes: attrs)
    }

    /// Restricts clipboard history to the current user and keeps it out of Time Machine backups,
    /// so expired items don't survive in backups. Also tightens files written by older versions.
    private func hardenStorage() {
        for dir in [storageDirectory, imagesDirectory] {
            try? fileManager.setAttributes([.posixPermissions: Self.directoryPermissions], ofItemAtPath: dir.path)
        }
        var existingFiles = [historyFileURL]
        if let images = try? fileManager.contentsOfDirectory(at: imagesDirectory, includingPropertiesForKeys: nil) {
            existingFiles.append(contentsOf: images)
        }
        for file in existingFiles where fileManager.fileExists(atPath: file.path) {
            try? fileManager.setAttributes([.posixPermissions: Self.filePermissions], ofItemAtPath: file.path)
        }

        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var dir = storageDirectory
        try? dir.setResourceValues(values)
    }

    private func writeProtected(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try? fileManager.setAttributes([.posixPermissions: Self.filePermissions], ofItemAtPath: url.path)
    }

    public func filteredItems(filter: ClipboardFilter, query: String) -> [ClipboardItem] {
        items.filter { item in
            let matchesFilter: Bool
            switch filter {
            case .all:
                matchesFilter = true
            case .pinned:
                matchesFilter = item.isPinned
            case .text:
                matchesFilter = item.kind == .text
            case .images:
                matchesFilter = item.kind == .image
            }
            return matchesFilter && item.matches(query: query)
        }
    }

    public var pinnedCount: Int {
        items.filter(\.isPinned).count
    }

    public var unpinnedCount: Int {
        items.filter { !$0.isPinned }.count
    }

    @discardableResult
    public func addText(
        _ text: String,
        rtfData: Data? = nil,
        sourceAppName: String? = nil,
        sourceBundleID: String? = nil,
        now: Date = Date()
    ) -> ClipboardItem? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let hash = Self.sha256Hex(Data(("text:" + text).utf8))
        if let idx = items.firstIndex(where: { $0.contentHash == hash }) {
            var existing = items.remove(at: idx)
            existing.lastCopiedAt = now
            if rtfData != nil {
                existing.rtfData = rtfData
            }
            if let app = sourceAppName { existing.sourceAppName = app }
            if let bid = sourceBundleID { existing.sourceBundleID = bid }
            items.insert(existing, at: 0)
            save()
            return existing
        }

        let item = ClipboardItem(
            kind: .text,
            text: text,
            rtfData: rtfData,
            contentHash: hash,
            sourceAppName: sourceAppName,
            sourceBundleID: sourceBundleID,
            createdAt: now,
            lastCopiedAt: now,
            isPinned: false
        )
        items.insert(item, at: 0)
        trimToLimit()
        save()
        return item
    }

    @discardableResult
    public func addImage(
        pngData: Data,
        width: Int,
        height: Int,
        sourceAppName: String? = nil,
        sourceBundleID: String? = nil,
        now: Date = Date()
    ) -> ClipboardItem? {
        guard !pngData.isEmpty else { return nil }
        let hash = Self.sha256Hex(pngData)

        if let idx = items.firstIndex(where: { $0.contentHash == hash }) {
            var existing = items.remove(at: idx)
            existing.lastCopiedAt = now
            if let app = sourceAppName { existing.sourceAppName = app }
            if let bid = sourceBundleID { existing.sourceBundleID = bid }
            items.insert(existing, at: 0)
            save()
            return existing
        }

        let id = UUID()
        let fileName = "\(id.uuidString).png"
        let fileURL = imagesDirectory.appendingPathComponent(fileName)
        do {
            ensureDirectoriesExist()
            try writeProtected(pngData, to: fileURL)
        } catch {
            return nil
        }

        let item = ClipboardItem(
            id: id,
            kind: .image,
            imageFileName: fileName,
            imageWidth: width,
            imageHeight: height,
            contentHash: hash,
            sourceAppName: sourceAppName,
            sourceBundleID: sourceBundleID,
            createdAt: now,
            lastCopiedAt: now,
            isPinned: false
        )
        items.insert(item, at: 0)
        trimToLimit()
        save()
        return item
    }

    @discardableResult
    public func addFiles(
        _ paths: [String],
        sourceAppName: String? = nil,
        sourceBundleID: String? = nil,
        now: Date = Date()
    ) -> ClipboardItem? {
        let cleaned = paths.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }
        let joined = cleaned.joined(separator: "\n")
        let hash = Self.sha256Hex(Data(("files:" + joined).utf8))

        if let idx = items.firstIndex(where: { $0.contentHash == hash }) {
            var existing = items.remove(at: idx)
            existing.lastCopiedAt = now
            if let app = sourceAppName { existing.sourceAppName = app }
            if let bid = sourceBundleID { existing.sourceBundleID = bid }
            items.insert(existing, at: 0)
            save()
            return existing
        }

        let item = ClipboardItem(
            kind: .files,
            filePaths: cleaned,
            contentHash: hash,
            sourceAppName: sourceAppName,
            sourceBundleID: sourceBundleID,
            createdAt: now,
            lastCopiedAt: now,
            isPinned: false
        )
        items.insert(item, at: 0)
        trimToLimit()
        save()
        return item
    }

    public func togglePin(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].isPinned.toggle()
        save()
    }

    public func delete(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        let removed = items.remove(at: idx)
        removeImageFileIfUnused(removed)
        save()
    }

    /// Clears all unpinned items while keeping pinned items intact (matches Windows Clipboard).
    public func clearUnpinned() {
        let removed = items.filter { !$0.isPinned }
        items.removeAll { !$0.isPinned }
        for item in removed {
            removeImageFileIfUnused(item)
        }
        save()
    }

    public func clearAllIncludingPinned() {
        let removed = items
        items.removeAll()
        for item in removed {
            removeImageFileIfUnused(item)
        }
        save()
    }

    public func bumpToTop(id: UUID, now: Date = Date()) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items.remove(at: idx)
        item.lastCopiedAt = now
        items.insert(item, at: 0)
        save()
    }

    /// Image files are always named `<UUID>.png` by `addImage`. Anything else in `history.json`
    /// (e.g. `../../Documents/x.pdf` from a tampered file) is rejected so it can't be read or deleted.
    public static func isSafeImageFileName(_ name: String) -> Bool {
        guard name.hasSuffix(".png") else { return false }
        return UUID(uuidString: String(name.dropLast(4))) != nil
    }

    public func imageURL(for item: ClipboardItem) -> URL? {
        guard let fileName = item.imageFileName, Self.isSafeImageFileName(fileName) else { return nil }
        return imagesDirectory.appendingPathComponent(fileName)
    }

    /// Returns a downsampled thumbnail for list display.
    public func image(for item: ClipboardItem) -> NSImage? {
        guard let fileName = item.imageFileName else { return nil }
        if let cached = thumbnailCache.object(forKey: fileName as NSString) {
            return cached
        }
        guard let url = imageURL(for: item),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.thumbnailMaxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let img = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        thumbnailCache.setObject(img, forKey: fileName as NSString)
        return img
    }

    /// Removes unpinned items older than the configured retention duration (defaults to 1 hour).
    @discardableResult
    public func pruneExpired(now: Date = Date()) -> Int {
        guard let maxAge = settings.retentionDuration.timeInterval else { return 0 }

        var kept: [ClipboardItem] = []
        var expired: [ClipboardItem] = []

        for item in items {
            if item.isPinned || now.timeIntervalSince(item.lastCopiedAt) < maxAge {
                kept.append(item)
            } else {
                expired.append(item)
            }
        }

        guard !expired.isEmpty else { return 0 }
        items = kept
        for item in expired {
            removeImageFileIfUnused(item)
        }
        save()
        return expired.count
    }

    public func trimToLimit() {
        let limit = max(10, settings.maxHistoryCount)
        var unpinnedSeen = 0
        var kept: [ClipboardItem] = []
        var removed: [ClipboardItem] = []

        for item in items {
            if item.isPinned {
                kept.append(item)
            } else {
                unpinnedSeen += 1
                if unpinnedSeen <= limit {
                    kept.append(item)
                } else {
                    removed.append(item)
                }
            }
        }

        if !removed.isEmpty {
            items = kept
            for item in removed {
                removeImageFileIfUnused(item)
            }
        }
    }

    private func removeImageFileIfUnused(_ item: ClipboardItem) {
        guard let fileName = item.imageFileName else { return }
        let stillReferenced = items.contains { $0.imageFileName == fileName }
        guard !stillReferenced else { return }
        thumbnailCache.removeObject(forKey: fileName as NSString)
        guard let url = imageURL(for: item) else { return }
        try? fileManager.removeItem(at: url)
    }

    /// Schedules a debounced background write of the history. Use `flush()` when the data must be
    /// on disk before continuing (app quit, tests).
    public func save() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.writeSnapshot(synchronously: false)
            }
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.saveDebounce, execute: work)
    }

    /// Writes the current history immediately and waits for any in-flight background write.
    public func flush() {
        writeSnapshot(synchronously: true)
    }

    private func writeSnapshot(synchronously: Bool) {
        pendingSave?.cancel()
        pendingSave = nil
        ensureDirectoriesExist()
        let snapshot = items
        let url = historyFileURL
        let permissions = Self.filePermissions
        let job: @Sendable () -> Void = {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        }
        if synchronously {
            writeQueue.sync(execute: job)
        } else {
            writeQueue.async(execute: job)
        }
    }

    public func load() {
        guard let data = try? Data(contentsOf: historyFileURL) else {
            items = []
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([ClipboardItem].self, from: data) {
            // Drop image entries whose file name isn't one we would have generated.
            items = decoded.filter { item in
                guard item.kind == .image else { return true }
                return item.imageFileName.map(Self.isSafeImageFileName) ?? false
            }
            _ = pruneExpired()
            pruneOrphanImages()
        } else {
            // Keep the unreadable file instead of overwriting it (and every pinned item) on the next save.
            quarantineCorruptHistory()
            items = []
        }
    }

    private func quarantineCorruptHistory() {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let backupURL = storageDirectory.appendingPathComponent(
            "history.corrupt-\(formatter.string(from: Date())).json",
            isDirectory: false
        )
        try? fileManager.moveItem(at: historyFileURL, to: backupURL)
    }

    private func pruneOrphanImages() {
        let activeFiles = Set(items.compactMap(\.imageFileName))
        guard let contents = try? fileManager.contentsOfDirectory(atPath: imagesDirectory.path) else {
            return
        }
        for file in contents where !activeFiles.contains(file) {
            try? fileManager.removeItem(at: imagesDirectory.appendingPathComponent(file))
        }
    }

    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
