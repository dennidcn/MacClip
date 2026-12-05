import Foundation
import AppKit

public enum ClipboardItemKind: String, Codable, CaseIterable, Sendable {
    case text
    case image
    case files
}

public enum ClipboardFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case pinned = "Pinned"
    case text = "Text"
    case images = "Images"

    public var id: String { rawValue }
}

public struct ClipboardItem: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let kind: ClipboardItemKind
    public var text: String?
    public var rtfData: Data?
    public var imageFileName: String?
    public var imageWidth: Int?
    public var imageHeight: Int?
    public var filePaths: [String]?
    public var contentHash: String
    public var sourceAppName: String?
    public var sourceBundleID: String?
    public var createdAt: Date
    public var lastCopiedAt: Date
    public var isPinned: Bool

    public init(
        id: UUID = UUID(),
        kind: ClipboardItemKind,
        text: String? = nil,
        rtfData: Data? = nil,
        imageFileName: String? = nil,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil,
        filePaths: [String]? = nil,
        contentHash: String,
        sourceAppName: String? = nil,
        sourceBundleID: String? = nil,
        createdAt: Date = Date(),
        lastCopiedAt: Date = Date(),
        isPinned: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.rtfData = rtfData
        self.imageFileName = imageFileName
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.filePaths = filePaths
        self.contentHash = contentHash
        self.sourceAppName = sourceAppName
        self.sourceBundleID = sourceBundleID
        self.createdAt = createdAt
        self.lastCopiedAt = lastCopiedAt
        self.isPinned = isPinned
    }

    /// Clean preview text for list rows (collapses leading/trailing whitespace, keeps line breaks tidy).
    public var previewText: String {
        switch kind {
        case .text:
            let raw = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.count > 400 {
                return String(raw.prefix(400)) + "…"
            }
            return raw
        case .image:
            if let w = imageWidth, let h = imageHeight {
                return "Image (\(w) × \(h))"
            }
            return "Copied Image"
        case .files:
            let names = (filePaths ?? []).map { URL(fileURLWithPath: $0).lastPathComponent }
            if names.isEmpty { return "Copied File" }
            if names.count == 1 { return names[0] }
            return "\(names[0]) + \(names.count - 1) more"
        }
    }

    public var isURL: Bool {
        guard kind == .text, let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        guard !raw.contains("\n"), !raw.contains(" ") else { return false }
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "http" || scheme == "https") && url.host != nil
    }

    /// Parses `#RRGGBB` or `#RGB` hex colors if the copied text is solely a color code.
    public var detectedHexColor: (r: Double, g: Double, b: Double)? {
        guard kind == .text, let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        let cleaned = raw.hasPrefix("#") ? String(raw.dropFirst()) : ""
        guard cleaned.count == 6 || cleaned.count == 3 else { return nil }
        let expanded: String
        if cleaned.count == 3 {
            expanded = cleaned.map { "\($0)\($0)" }.joined()
        } else {
            expanded = cleaned
        }
        guard let value = UInt64(expanded, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return (r, g, b)
    }

    public var characterCount: Int {
        text?.count ?? 0
    }

    public var lineCount: Int {
        guard let text, !text.isEmpty else { return 0 }
        return text.components(separatedBy: .newlines).count
    }

    public func matches(query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let needle = trimmed.lowercased()
        // Case-insensitive search without lowercasing (copying) potentially large clip text on every keystroke.
        func has(_ haystack: String) -> Bool {
            haystack.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        if let text, has(text) { return true }
        if let app = sourceAppName, has(app) { return true }
        if let paths = filePaths, paths.contains(where: has) { return true }
        if kind == .image && ("image".contains(needle) || "png".contains(needle) || "screenshot".contains(needle)) {
            return true
        }
        return false
    }
}
