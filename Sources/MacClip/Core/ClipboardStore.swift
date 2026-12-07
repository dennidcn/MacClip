import Foundation
import AppKit
import Combine
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import os

@MainActor
public final class ClipboardStore: ObservableObject {
    @Published public private(set) var items: [ClipboardItem] = []
    @Published public private(set) var isEncryptionEnabled: Bool = false
    @Published public private(set) var isVaultLocked: Bool = false

    /// Incremented on every destructive deletion/clear so in-flight async captures (e.g. TIFF conversion)
    /// started before the clear cannot resurrect cleared items.
    public private(set) var clearGeneration: UInt64 = 0

    public let storageDirectory: URL
    public let imagesDirectory: URL
    private let historyFileURL: URL
    private let vaultFileURL: URL
    private let settings: AppSettings
    private let fileManager = FileManager.default

    /// Active encryption key held in memory only while the vault is unlocked.
    private var vaultKey: SymmetricKey?
    /// Raw PNG bytes for unpinned images kept strictly in RAM when `settings.memoryOnlyUnpinned` is enabled.
    private var inMemoryImageData: [String: Data] = [:]

    /// Downsampled thumbnails only (never full-resolution images); NSCache evicts by count and byte cost.
    private let thumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 120
        cache.totalCostLimit = 32 * 1024 * 1024 // 32 MB decoded pixel budget
        return cache
    }()
    /// Serial background queue for off-main-thread thumbnail decoding so scrolling never stalls UI.
    private let thumbnailQueue = DispatchQueue(label: "MacClip.thumbnails", qos: .userInitiated)
    /// Deduplicates concurrent async thumbnail requests for the same image filename.
    private var inFlightThumbnailCompletions: [String: [@MainActor (NSImage?) -> Void]] = [:]

    /// Longest edge of list thumbnails in pixels (rows draw at most 260pt wide, so 2x for Retina).
    private static let thumbnailMaxPixelSize = 520

    /// History and bulk cleanup are written off the main thread, debounced so bursts cause a single write.
    private let writeQueue = DispatchQueue(label: "MacClip.history-writer", qos: .utility)
    private var pendingSave: DispatchWorkItem?
    private var isDirty = false
    /// Monotonically increasing write generation so superseded queued writes skip redundant encoding.
    private let latestWriteGeneration = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private static let saveDebounce: TimeInterval = 0.3

    private nonisolated static let directoryPermissions: Int = 0o700
    private nonisolated static let filePermissions: Int = 0o600
    public nonisolated static let maxHistoryFileBytes: Int = 128 * 1024 * 1024

    private nonisolated static func isSymlink(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    /// Reads a regular file without following symlinks and enforces an upper byte limit before allocation.
    public nonisolated static func readFileNoFollow(at url: URL, maxBytes: Int) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= Int64(maxBytes) else {
            return nil
        }

        let expectedSize = Int(st.st_size)
        if expectedSize == 0 {
            return Data()
        }

        var result = Data()
        result.reserveCapacity(expectedSize)
        var buffer = [UInt8](repeating: 0, count: min(expectedSize, 64 * 1024))
        var totalRead = 0

        while true {
            let n = buffer.withUnsafeMutableBytes { rawBuf -> ssize_t in
                guard let base = rawBuf.baseAddress else { return 0 }
                return read(fd, base, rawBuf.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 {
                break
            }
            totalRead += n
            guard totalRead <= maxBytes else { return nil }
            result.append(buffer, count: n)
        }
        return result
    }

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
        self.vaultFileURL = self.storageDirectory.appendingPathComponent("vault.json", isDirectory: false)

        ensureDirectoriesExist()
        hardenDirectoriesSync()
        if fileManager.fileExists(atPath: vaultFileURL.path) && !Self.isSymlink(atPath: vaultFileURL.path) {
            self.isEncryptionEnabled = true
            self.isVaultLocked = true
            self.items = []
        } else {
            self.isEncryptionEnabled = false
            self.isVaultLocked = false
            load()
        }
        hardenExistingFilesAsync()
    }

    private func ensureDirectoriesExist() {
        Self.ensureDirectories(storage: storageDirectory, images: imagesDirectory, fileManager: fileManager)
    }

    private nonisolated static func ensureDirectories(storage: URL, images: URL, fileManager: FileManager) {
        let attrs: [FileAttributeKey: Any] = [.posixPermissions: directoryPermissions]
        if !fileManager.fileExists(atPath: storage.path) {
            try? fileManager.createDirectory(at: storage, withIntermediateDirectories: true, attributes: attrs)
        }
        if !fileManager.fileExists(atPath: images.path) {
            try? fileManager.createDirectory(at: images, withIntermediateDirectories: true, attributes: attrs)
        }
    }

    /// Ensures the directories themselves are private (0700) and excluded from Time Machine synchronously.
    private func hardenDirectoriesSync() {
        for dir in [storageDirectory, imagesDirectory] {
            guard !Self.isSymlink(atPath: dir.path) else { continue }
            let current = (try? fileManager.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int)
            if current != Self.directoryPermissions {
                try? fileManager.setAttributes([.posixPermissions: Self.directoryPermissions], ofItemAtPath: dir.path)
            }
        }

        if !Self.isSymlink(atPath: storageDirectory.path) {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var dir = storageDirectory
            try? dir.setResourceValues(values)
        }
    }

    /// Tightens permissions on existing files written by older versions off the main thread.
    private func hardenExistingFilesAsync() {
        let storageDir = storageDirectory
        let historyURL = historyFileURL
        let vaultURL = vaultFileURL
        let imagesDir = imagesDirectory
        let targetPermissions = Self.filePermissions
        writeQueue.async {
            let fm = FileManager.default
            var existingFiles = [historyURL, vaultURL]
            if let rootEntries = try? fm.contentsOfDirectory(at: storageDir, includingPropertiesForKeys: nil) {
                for entry in rootEntries where entry.lastPathComponent.hasPrefix("history.corrupt-") {
                    existingFiles.append(entry)
                }
            }
            if let images = try? fm.contentsOfDirectory(at: imagesDir, includingPropertiesForKeys: nil) {
                existingFiles.append(contentsOf: images)
            }
            for file in existingFiles where fm.fileExists(atPath: file.path) {
                guard !Self.isSymlink(atPath: file.path) else { continue }
                let current = (try? fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
                if current != targetPermissions {
                    try? fm.setAttributes([.posixPermissions: targetPermissions], ofItemAtPath: file.path)
                }
            }
        }
    }

    /// Atomically writes `data` to `url` with `0o600` permissions from creation (no world-readable window).
    private nonisolated static func writeFileAtomically(_ data: Data, to url: URL, permissions: Int = filePermissions) throws {
        let dir = url.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)", isDirectory: false)
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(permissions))
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        _ = fchmod(fd, mode_t(permissions))

        var writeError: Error?
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = write(fd, baseAddress.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    writeError = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    break
                }
                remaining -= written
                offset += written
            }
        }

        let closeResult = close(fd)
        if let writeError {
            unlink(tempURL.path)
            throw writeError
        }
        if closeResult != 0 {
            let err = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            unlink(tempURL.path)
            throw err
        }

        if rename(tempURL.path, url.path) != 0 {
            let err = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            unlink(tempURL.path)
            throw err
        }
    }

    private func writeProtected(_ data: Data, to url: URL) throws {
        do {
            try Self.writeFileAtomically(data, to: url, permissions: Self.filePermissions)
        } catch {
            ensureDirectoriesExist()
            try Self.writeFileAtomically(data, to: url, permissions: Self.filePermissions)
        }
    }

    private func writeImageFile(_ pngData: Data, fileName: String) throws {
        let fileURL = imagesDirectory.appendingPathComponent(fileName)
        let diskBytes: Data
        if let key = vaultKey {
            diskBytes = try VaultCrypto.seal(pngData, using: key, authenticating: VaultCrypto.imageAAD(for: fileName))
        } else {
            diskBytes = pngData
        }
        try writeProtected(diskBytes, to: fileURL)
    }

    // MARK: - Encrypted Vault & Memory-Only Policy

    /// Enables passphrase-protected AES-256-GCM encryption for `history.json` and persisted `images/*.png`.
    public func enableEncryption(
        passphrase: String,
        iterations: UInt32 = VaultCrypto.defaultPBKDF2Iterations
    ) throws {
        guard !isEncryptionEnabled else { throw VaultError.alreadyEnabled }
        flush()

        let (metadata, key) = try VaultCrypto.createMetadata(passphrase: passphrase, iterations: iterations)
        let metaData = try JSONEncoder().encode(metadata)

        // Encrypt all persisted image files currently on disk.
        let persistedImageNames = Set(items.compactMap { item -> String? in
            guard item.kind == .image, let f = item.imageFileName, inMemoryImageData[f] == nil else { return nil }
            return f
        })
        for fileName in persistedImageNames {
            let url = imagesDirectory.appendingPathComponent(fileName)
            guard let plaintext = Self.readFileNoFollow(at: url, maxBytes: ClipboardMonitor.maxImageBytes) else {
                continue
            }
            let sealed = try VaultCrypto.seal(plaintext, using: key, authenticating: VaultCrypto.imageAAD(for: fileName))
            try writeProtected(sealed, to: url)
        }

        try writeProtected(metaData, to: vaultFileURL)
        self.vaultKey = key
        self.isEncryptionEnabled = true
        self.isVaultLocked = false

        // Remove any leftover plaintext corrupt-history backups so no unencrypted history remains on disk.
        let storageDir = storageDirectory
        writeQueue.sync {
            let fm = FileManager.default
            if let entries = try? fm.contentsOfDirectory(at: storageDir, includingPropertiesForKeys: nil) {
                for url in entries where url.lastPathComponent.hasPrefix("history.corrupt-") {
                    try? fm.removeItem(at: url)
                }
            }
        }
        writeSnapshot(synchronously: true)
    }

    /// Unlocks an encrypted vault using the user's passphrase and loads persisted history into memory.
    public func unlockVault(passphrase: String) throws {
        guard isEncryptionEnabled else { throw VaultError.notEnabled }
        guard isVaultLocked else { return }
        guard let metaBytes = Self.readFileNoFollow(at: vaultFileURL, maxBytes: 64 * 1024),
              let metadata = try? JSONDecoder().decode(VaultMetadata.self, from: metaBytes) else {
            throw VaultError.corruptVaultMetadata
        }
        let key = try VaultCrypto.unlock(passphrase: passphrase, metadata: metadata)
        self.vaultKey = key
        self.isVaultLocked = false
        load()
    }

    /// Locks the vault immediately: flushes encrypted history, zeroes the in-memory key reference,
    /// and clears all items, thumbnails, and in-memory images from RAM.
    public func lockVault() {
        guard isEncryptionEnabled, !isVaultLocked else { return }
        _ = pruneExpired()
        flush()
        clearGeneration &+= 1
        vaultKey = nil
        isVaultLocked = true
        inMemoryImageData.removeAll()
        thumbnailCache.removeAllObjects()
        items = []
    }

    /// Disables encryption after verifying the current passphrase and rewrites persisted files as plaintext.
    public func disableEncryption(passphrase: String) throws {
        guard isEncryptionEnabled else { throw VaultError.notEnabled }
        if isVaultLocked {
            try unlockVault(passphrase: passphrase)
        } else {
            guard let metaBytes = Self.readFileNoFollow(at: vaultFileURL, maxBytes: 64 * 1024),
                  let metadata = try? JSONDecoder().decode(VaultMetadata.self, from: metaBytes) else {
                throw VaultError.corruptVaultMetadata
            }
            _ = try VaultCrypto.unlock(passphrase: passphrase, metadata: metadata)
        }
        flush()

        let persistedImageNames = Set(items.compactMap { item -> String? in
            guard item.kind == .image, let f = item.imageFileName, inMemoryImageData[f] == nil else { return nil }
            return f
        })
        if let key = vaultKey {
            for fileName in persistedImageNames {
                let url = imagesDirectory.appendingPathComponent(fileName)
                guard let raw = Self.readFileNoFollow(at: url, maxBytes: ClipboardMonitor.maxImageBytes + 1024) else {
                    continue
                }
                let plaintext: Data
                if VaultCrypto.isEncryptedEnvelope(raw) {
                    plaintext = try VaultCrypto.open(raw, using: key, authenticating: VaultCrypto.imageAAD(for: fileName))
                } else {
                    plaintext = raw
                }
                try writeProtected(plaintext, to: url)
            }
        }

        vaultKey = nil
        isEncryptionEnabled = false
        isVaultLocked = false
        try? fileManager.removeItem(at: vaultFileURL)
        writeSnapshot(synchronously: true)
    }

    /// Permanently wipes an encrypted vault (e.g. if the passphrase was forgotten) and resets to unencrypted empty state.
    public func resetEncryptedVaultAndWipeAll() {
        vaultKey = nil
        isEncryptionEnabled = false
        isVaultLocked = false
        try? fileManager.removeItem(at: vaultFileURL)
        clearAllIncludingPinned()
    }

    /// Migrates unpinned items between disk and RAM immediately when `settings.memoryOnlyUnpinned` changes.
    public func applyMemoryOnlyPolicy() {
        guard !isVaultLocked else { return }
        if settings.memoryOnlyUnpinned {
            for item in items where item.kind == .image && !item.isPinned {
                guard let fileName = item.imageFileName else { continue }
                if inMemoryImageData[fileName] == nil, let data = imageData(for: item) {
                    inMemoryImageData[fileName] = data
                }
                if let url = imageURL(for: item) {
                    try? fileManager.removeItem(at: url)
                }
            }
            writeSnapshot(synchronously: true)
        } else {
            for item in items where item.kind == .image {
                guard let fileName = item.imageFileName, let data = inMemoryImageData[fileName] else { continue }
                if (try? writeImageFile(data, fileName: fileName)) != nil {
                    inMemoryImageData.removeValue(forKey: fileName)
                }
            }
            writeSnapshot(synchronously: false)
        }
    }

    public func filteredItems(filter: ClipboardFilter, query: String) -> [ClipboardItem] {
        Self.filterItems(items, filter: filter, query: query)
    }

    static func filterItems(_ source: [ClipboardItem], filter: ClipboardFilter, query: String) -> [ClipboardItem] {
        let compiled = ClipboardItem.SearchQuery(query)
        if filter == .all && compiled.isEmpty {
            return source
        }
        return source.filter { item in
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
            return matchesFilter && item.matches(compiled: compiled)
        }
    }

    public var pinnedCount: Int {
        items.reduce(0) { $0 + ($1.isPinned ? 1 : 0) }
    }

    public var unpinnedCount: Int {
        items.reduce(0) { $0 + ($1.isPinned ? 0 : 1) }
    }

    /// Returns the index at which an item with `timestamp` should be inserted to preserve recency order.
    private func insertionIndex(for timestamp: Date) -> Int {
        guard let first = items.first, timestamp < first.lastCopiedAt else {
            return 0
        }
        return items.firstIndex(where: { $0.lastCopiedAt <= timestamp }) ?? items.endIndex
    }

    @discardableResult
    public func addText(
        _ text: String,
        rtfData: Data? = nil,
        sourceAppName: String? = nil,
        sourceBundleID: String? = nil,
        now: Date = Date()
    ) -> ClipboardItem? {
        guard !isVaultLocked else { return nil }
        guard ClipboardItem.hasNonWhitespace(text) else {
            return nil
        }

        let hash = Self.sha256Hex(prefix: "text:", string: text)
        if let idx = items.firstIndex(where: { $0.contentHash == hash }) {
            var existing = items.remove(at: idx)
            existing.lastCopiedAt = max(existing.lastCopiedAt, now)
            // Never overwrite RTF payload on pinned items during deduplication so untrusted copies
            // with matching plain text cannot poison a pinned snippet's rich-text payload.
            if !existing.isPinned {
                existing.rtfData = rtfData
            }
            if let app = sourceAppName { existing.sourceAppName = app }
            if let bid = sourceBundleID { existing.sourceBundleID = bid }
            items.insert(existing, at: insertionIndex(for: existing.lastCopiedAt))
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
        items.insert(item, at: insertionIndex(for: now))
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
        guard !isVaultLocked else { return nil }
        guard !pngData.isEmpty else { return nil }
        let hash = Self.sha256Hex(pngData)

        if let idx = items.firstIndex(where: { $0.contentHash == hash }) {
            var existing = items.remove(at: idx)
            existing.lastCopiedAt = max(existing.lastCopiedAt, now)
            if let app = sourceAppName { existing.sourceAppName = app }
            if let bid = sourceBundleID { existing.sourceBundleID = bid }
            items.insert(existing, at: insertionIndex(for: existing.lastCopiedAt))
            save()
            return existing
        }

        let id = UUID()
        let fileName = "\(id.uuidString).png"
        if settings.memoryOnlyUnpinned {
            inMemoryImageData[fileName] = pngData
        } else {
            do {
                try writeImageFile(pngData, fileName: fileName)
            } catch {
                return nil
            }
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
        items.insert(item, at: insertionIndex(for: now))
        trimToLimit()
        save()
        warmThumbnailCache(pngData: pngData, fileName: fileName)
        return item
    }

    @discardableResult
    public func addFiles(
        _ paths: [String],
        sourceAppName: String? = nil,
        sourceBundleID: String? = nil,
        now: Date = Date()
    ) -> ClipboardItem? {
        guard !isVaultLocked else { return nil }
        let cleaned = paths.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }
        let hash = Self.sha256Hex(files: cleaned)

        if let idx = items.firstIndex(where: { $0.contentHash == hash }) {
            var existing = items.remove(at: idx)
            existing.lastCopiedAt = max(existing.lastCopiedAt, now)
            if let app = sourceAppName { existing.sourceAppName = app }
            if let bid = sourceBundleID { existing.sourceBundleID = bid }
            items.insert(existing, at: insertionIndex(for: existing.lastCopiedAt))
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
        items.insert(item, at: insertionIndex(for: now))
        trimToLimit()
        save()
        return item
    }

    public func togglePin(id: UUID) {
        guard !isVaultLocked else { return }
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].isPinned.toggle()
        let item = items[idx]
        if settings.memoryOnlyUnpinned, item.kind == .image, let fileName = item.imageFileName {
            if item.isPinned {
                if let memData = inMemoryImageData[fileName], (try? writeImageFile(memData, fileName: fileName)) != nil {
                    inMemoryImageData.removeValue(forKey: fileName)
                }
            } else {
                if inMemoryImageData[fileName] == nil, let diskData = imageData(for: item) {
                    inMemoryImageData[fileName] = diskData
                }
                if let url = imageURL(for: item) {
                    try? fileManager.removeItem(at: url)
                }
            }
        }
        save()
    }

    public func delete(id: UUID) {
        guard !isVaultLocked else { return }
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        clearGeneration &+= 1
        let removed = items.remove(at: idx)
        removeImageFileSynchronouslyIfUnused(removed)
        writeSnapshot(synchronously: false)
    }

    /// Clears all unpinned items while keeping pinned items intact (matches Windows Clipboard).
    public func clearUnpinned() {
        guard !isVaultLocked else { return }
        clearGeneration &+= 1
        let removed = items.filter { !$0.isPinned }
        guard !removed.isEmpty else { return }
        items.removeAll { !$0.isPinned }
        removeImageFilesInBackgroundIfUnused(removed)
        writeSnapshot(synchronously: false)
    }

    /// Wipes all items (including pinned), all image files on disk, and any quarantined corrupt history files immediately.
    public func clearAllIncludingPinned() {
        guard !isVaultLocked else { return }
        clearGeneration &+= 1
        items.removeAll()
        inMemoryImageData.removeAll()
        thumbnailCache.removeAllObjects()

        let storageDir = storageDirectory
        let imagesDir = imagesDirectory
        writeQueue.sync {
            let fm = FileManager.default
            if let imageFiles = try? fm.contentsOfDirectory(at: imagesDir, includingPropertiesForKeys: nil) {
                for url in imageFiles {
                    try? fm.removeItem(at: url)
                }
            }
            if let rootFiles = try? fm.contentsOfDirectory(at: storageDir, includingPropertiesForKeys: nil) {
                for url in rootFiles where url.lastPathComponent.hasPrefix("history.corrupt-") {
                    try? fm.removeItem(at: url)
                }
            }
        }
        writeSnapshot(synchronously: true)
    }

    public func bumpToTop(id: UUID, now: Date = Date()) {
        guard !isVaultLocked else { return }
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        if idx == 0 {
            items[0].lastCopiedAt = now
        } else {
            var item = items.remove(at: idx)
            item.lastCopiedAt = now
            items.insert(item, at: 0)
        }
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

    /// Returns the decrypted, symlink-safe PNG bytes for an image item (from RAM in memory-only mode, or from disk).
    public func imageData(for item: ClipboardItem) -> Data? {
        guard !isVaultLocked,
              let fileName = item.imageFileName,
              Self.isSafeImageFileName(fileName) else {
            return nil
        }
        if let mem = inMemoryImageData[fileName] {
            return mem
        }
        guard let url = imageURL(for: item) else { return nil }
        return Self.readImageData(fromURL: url, fileName: fileName, vaultKey: vaultKey)
    }

    private nonisolated static func readImageData(fromURL url: URL, fileName: String, vaultKey: SymmetricKey?) -> Data? {
        let maxOnDisk = ClipboardMonitor.maxImageBytes + (vaultKey != nil ? 1024 : 0)
        guard let raw = readFileNoFollow(at: url, maxBytes: maxOnDisk) else {
            return nil
        }
        if let key = vaultKey {
            guard VaultCrypto.isEncryptedEnvelope(raw),
                  let decrypted = try? VaultCrypto.open(raw, using: key, authenticating: VaultCrypto.imageAAD(for: fileName)),
                  decrypted.count <= ClipboardMonitor.maxImageBytes else {
                return nil
            }
            return decrypted
        } else {
            guard !VaultCrypto.isEncryptedEnvelope(raw) else { return nil }
            return raw
        }
    }

    /// O(1) memory-only thumbnail lookup that never performs disk I/O or decoding on the main thread.
    public func cachedImage(for item: ClipboardItem) -> NSImage? {
        guard let fileName = item.imageFileName else { return nil }
        return thumbnailCache.object(forKey: fileName as NSString)
    }

    /// Decodes a downsampled thumbnail off the main thread (deduplicating concurrent requests for the same file)
    /// and delivers the result on `@MainActor`.
    public func loadThumbnail(for item: ClipboardItem, completion: @escaping @MainActor (NSImage?) -> Void) {
        guard !isVaultLocked, let fileName = item.imageFileName else {
            completion(nil)
            return
        }
        if let cached = thumbnailCache.object(forKey: fileName as NSString) {
            completion(cached)
            return
        }
        guard let url = imageURL(for: item) else {
            completion(nil)
            return
        }

        if inFlightThumbnailCompletions[fileName] != nil {
            inFlightThumbnailCompletions[fileName]?.append(completion)
            return
        }
        inFlightThumbnailCompletions[fileName] = [completion]

        let maxPixelSize = Self.thumbnailMaxPixelSize
        let memData = inMemoryImageData[fileName]
        let key = vaultKey
        let gen = clearGeneration
        thumbnailQueue.async { [weak self] in
            let decoded: (CGImage, Int)?
            if let memData {
                if ClipboardMonitor.acceptableImageSize(memData, expectedType: .png) != nil {
                    decoded = Self.decodeThumbnail(fromData: memData, maxPixelSize: maxPixelSize)
                } else {
                    decoded = nil
                }
            } else {
                decoded = Self.decodeThumbnail(fromURL: url, fileName: fileName, vaultKey: key, maxPixelSize: maxPixelSize)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let image: NSImage?
                if !self.isVaultLocked, self.clearGeneration == gen, let (cgImage, cost) = decoded {
                    let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                    self.thumbnailCache.setObject(nsImage, forKey: fileName as NSString, cost: cost)
                    image = nsImage
                } else {
                    image = nil
                }
                let callbacks = self.inFlightThumbnailCompletions.removeValue(forKey: fileName) ?? []
                for cb in callbacks {
                    cb(image)
                }
            }
        }
    }

    /// Returns a downsampled thumbnail synchronously (cache hit fast path, synchronous decode on miss).
    /// UI rows should prefer `cachedImage(for:)` + `loadThumbnail(for:completion:)` to avoid main-thread stalls.
    public func image(for item: ClipboardItem) -> NSImage? {
        guard !isVaultLocked, let fileName = item.imageFileName else { return nil }
        if let cached = thumbnailCache.object(forKey: fileName as NSString) {
            return cached
        }
        let decoded: (CGImage, Int)?
        if let memData = inMemoryImageData[fileName] {
            decoded = ClipboardMonitor.acceptableImageSize(memData, expectedType: .png) != nil
                ? Self.decodeThumbnail(fromData: memData, maxPixelSize: Self.thumbnailMaxPixelSize)
                : nil
        } else if let url = imageURL(for: item) {
            decoded = Self.decodeThumbnail(fromURL: url, fileName: fileName, vaultKey: vaultKey, maxPixelSize: Self.thumbnailMaxPixelSize)
        } else {
            decoded = nil
        }
        guard let (cgImage, cost) = decoded else {
            return nil
        }
        let img = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        thumbnailCache.setObject(img, forKey: fileName as NSString, cost: cost)
        return img
    }

    private func warmThumbnailCache(pngData: Data, fileName: String) {
        let maxPixelSize = Self.thumbnailMaxPixelSize
        let gen = clearGeneration
        thumbnailQueue.async { [weak self] in
            guard let (cgImage, cost) = Self.decodeThumbnail(fromData: pngData, maxPixelSize: maxPixelSize) else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self, !self.isVaultLocked, self.clearGeneration == gen else { return }
                guard self.items.contains(where: { $0.imageFileName == fileName }) else { return }
                let img = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                self.thumbnailCache.setObject(img, forKey: fileName as NSString, cost: cost)
            }
        }
    }

    private nonisolated static func decodeThumbnail(
        fromURL url: URL,
        fileName: String,
        vaultKey: SymmetricKey?,
        maxPixelSize: Int
    ) -> (CGImage, Int)? {
        guard let data = readImageData(fromURL: url, fileName: fileName, vaultKey: vaultKey),
              ClipboardMonitor.acceptableImageSize(data, expectedType: .png) != nil else {
            return nil
        }
        return decodeThumbnail(fromData: data, maxPixelSize: maxPixelSize)
    }

    private nonisolated static func decodeThumbnail(fromData data: Data, maxPixelSize: Int) -> (CGImage, Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return decodeThumbnail(from: source, maxPixelSize: maxPixelSize)
    }

    private nonisolated static func decodeThumbnail(from source: CGImageSource, maxPixelSize: Int) -> (CGImage, Int)? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let cost = max(1, cgImage.bytesPerRow * cgImage.height)
        return (cgImage, cost)
    }

    /// Removes unpinned items older than the configured retention duration (defaults to 1 hour).
    @discardableResult
    public func pruneExpired(now: Date = Date()) -> Int {
        guard !isVaultLocked else { return 0 }
        guard let maxAge = settings.retentionDuration.timeInterval else { return 0 }
        guard !items.isEmpty else { return 0 }

        var kept: [ClipboardItem] = []
        kept.reserveCapacity(items.count)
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
        removeImageFilesInBackgroundIfUnused(expired)
        save()
        return expired.count
    }

    public func trimToLimit() {
        let limit = min(max(AppSettings.minHistoryCount, settings.maxHistoryCount), AppSettings.maxHistoryCountLimit)
        var unpinnedSeen = 0
        var kept: [ClipboardItem] = []
        kept.reserveCapacity(items.count)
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
            removeImageFilesInBackgroundIfUnused(removed)
        }
    }

    private func removeImageFileSynchronouslyIfUnused(_ item: ClipboardItem) {
        guard let fileName = item.imageFileName else { return }
        let stillReferenced = items.contains { $0.imageFileName == fileName }
        guard !stillReferenced else { return }
        inMemoryImageData.removeValue(forKey: fileName)
        thumbnailCache.removeObject(forKey: fileName as NSString)
        guard let url = imageURL(for: item) else { return }
        try? fileManager.removeItem(at: url)
    }

    private func removeImageFilesInBackgroundIfUnused(_ removed: [ClipboardItem]) {
        let activeFiles = Set(items.compactMap(\.imageFileName))
        var urlsToDelete: [URL] = []
        var seen = Set<String>()
        for item in removed {
            guard let fileName = item.imageFileName,
                  !activeFiles.contains(fileName),
                  seen.insert(fileName).inserted else {
                continue
            }
            inMemoryImageData.removeValue(forKey: fileName)
            thumbnailCache.removeObject(forKey: fileName as NSString)
            if let url = imageURL(for: item) {
                urlsToDelete.append(url)
            }
        }
        guard !urlsToDelete.isEmpty else { return }
        let urls = urlsToDelete
        writeQueue.async {
            let fm = FileManager.default
            for url in urls {
                try? fm.removeItem(at: url)
            }
        }
    }

    /// Schedules a debounced background write of the history. Use `flush()` when the data must be
    /// on disk before continuing (app quit, tests).
    public func save() {
        guard !isVaultLocked else { return }
        isDirty = true
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.writeSnapshot(synchronously: false)
            }
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.saveDebounce, execute: work)
    }

    /// Writes any pending history changes immediately and waits for any in-flight background writes/cleanups.
    public func flush() {
        if !isVaultLocked && (isDirty || pendingSave != nil) {
            writeSnapshot(synchronously: true)
        } else {
            writeQueue.sync {}
        }
    }

    private func writeSnapshot(synchronously: Bool) {
        guard !isVaultLocked else { return }
        pendingSave?.cancel()
        pendingSave = nil
        isDirty = false

        let generation = latestWriteGeneration.withLock { state -> UInt64 in
            state &+= 1
            return state
        }
        let snapshot = settings.memoryOnlyUnpinned ? items.filter(\.isPinned) : items
        let key = vaultKey
        let url = historyFileURL
        let storageDir = storageDirectory
        let imagesDir = imagesDirectory
        let permissions = Self.filePermissions
        let genLock = latestWriteGeneration

        let job: @Sendable () -> Void = {
            // Skip superseded snapshots if a newer save was scheduled while this job waited in writeQueue.
            let currentGen = genLock.withLock { $0 }
            guard currentGen == generation else { return }

            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let json = try? encoder.encode(snapshot) else { return }
            let payload: Data
            if let key {
                guard let sealed = try? VaultCrypto.seal(json, using: key, authenticating: VaultCrypto.historyAAD) else {
                    return
                }
                payload = sealed
            } else {
                payload = json
            }
            do {
                try Self.writeFileAtomically(payload, to: url, permissions: permissions)
            } catch {
                Self.ensureDirectories(storage: storageDir, images: imagesDir, fileManager: FileManager.default)
                try? Self.writeFileAtomically(payload, to: url, permissions: permissions)
            }
        }
        if synchronously {
            writeQueue.sync(execute: job)
        } else {
            writeQueue.async(execute: job)
        }
    }

    public func load() {
        guard !isVaultLocked else {
            items = []
            return
        }
        guard !Self.isSymlink(atPath: historyFileURL.path) else {
            items = []
            return
        }
        guard fileManager.fileExists(atPath: historyFileURL.path) else {
            items = []
            return
        }
        guard let rawData = Self.readFileNoFollow(at: historyFileURL, maxBytes: Self.maxHistoryFileBytes) else {
            items = []
            return
        }

        let data: Data
        if let key = vaultKey {
            if VaultCrypto.isEncryptedEnvelope(rawData) {
                guard let decrypted = try? VaultCrypto.open(rawData, using: key, authenticating: VaultCrypto.historyAAD) else {
                    quarantineCorruptHistory()
                    items = []
                    return
                }
                data = decrypted
            } else {
                quarantineCorruptHistory()
                items = []
                return
            }
        } else {
            if VaultCrypto.isEncryptedEnvelope(rawData) {
                quarantineCorruptHistory()
                items = []
                return
            }
            data = rawData
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([ClipboardItem].self, from: data) {
            // Drop image entries whose file name isn't one we would have generated.
            let sanitized = decoded.filter { item in
                guard item.kind == .image else { return true }
                return item.imageFileName.map(Self.isSafeImageFileName) ?? false
            }
            items = sanitized
            if sanitized.count != decoded.count {
                save()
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
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let suffix = UUID().uuidString.prefix(8)
        let backupURL = storageDirectory.appendingPathComponent(
            "history.corrupt-\(formatter.string(from: Date()))-\(suffix).json",
            isDirectory: false
        )
        try? fileManager.moveItem(at: historyFileURL, to: backupURL)
        if !Self.isSymlink(atPath: backupURL.path) {
            try? fileManager.setAttributes([.posixPermissions: Self.filePermissions], ofItemAtPath: backupURL.path)
        }
    }

    private func pruneOrphanImages() {
        let activeFiles = Set(items.compactMap { item -> String? in
            guard let f = item.imageFileName, inMemoryImageData[f] == nil else { return nil }
            return f
        })
        guard let contents = try? fileManager.contentsOfDirectory(atPath: imagesDirectory.path) else {
            return
        }
        // Snapshot the exact orphan URLs before returning so newly added images can never be deleted asynchronously.
        let orphanURLs = contents.compactMap { file -> URL? in
            guard !activeFiles.contains(file) else { return nil }
            return imagesDirectory.appendingPathComponent(file)
        }
        guard !orphanURLs.isEmpty else { return }
        writeQueue.async {
            let fm = FileManager.default
            for url in orphanURLs {
                try? fm.removeItem(at: url)
            }
        }
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func hexString(from digest: SHA256.Digest) -> String {
        var bytes = [UInt8](repeating: 0, count: 64)
        var i = 0
        for byte in digest {
            bytes[i] = hexDigits[Int(byte >> 4)]
            bytes[i + 1] = hexDigits[Int(byte & 0x0F)]
            i += 2
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func hashStringUTF8(_ string: String, into hasher: inout SHA256) {
        let hashed = string.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
            return true
        } ?? false
        if !hashed {
            hasher.update(data: Data(string.utf8))
        }
    }

    private static func sha256Hex(prefix: StaticString, string: String) -> String {
        var hasher = SHA256()
        prefix.withUTF8Buffer { buf in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
        }
        hashStringUTF8(string, into: &hasher)
        return hexString(from: hasher.finalize())
    }

    private static func sha256Hex(files: [String]) -> String {
        var hasher = SHA256()
        let prefix: StaticString = "files:"
        prefix.withUTF8Buffer { buf in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
        }
        let nul: UInt8 = 0x00
        for (index, path) in files.enumerated() {
            if index > 0 {
                withUnsafeBytes(of: nul) { hasher.update(bufferPointer: $0) }
            }
            hashStringUTF8(path, into: &hasher)
        }
        return hexString(from: hasher.finalize())
    }

    public static func sha256Hex(_ data: Data) -> String {
        hexString(from: SHA256.hash(data: data))
    }
}
