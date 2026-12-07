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

    /// Returns true if `string` contains at least one non-whitespace/newline scalar without copying.
    static func hasNonWhitespace(_ string: String) -> Bool {
        let scalars = string.unicodeScalars
        let ws = CharacterSet.whitespacesAndNewlines
        for scalar in scalars {
            if !ws.contains(scalar) {
                return true
            }
        }
        return false
    }

    /// Returns a zero-copy `Substring` with leading and trailing whitespace/newlines trimmed.
    private static func trimmedSlice(_ string: String) -> Substring {
        let scalars = string.unicodeScalars
        let ws = CharacterSet.whitespacesAndNewlines
        var start = scalars.startIndex
        while start < scalars.endIndex && ws.contains(scalars[start]) {
            scalars.formIndex(after: &start)
        }
        guard start < scalars.endIndex else {
            return string[string.endIndex..<string.endIndex]
        }
        var end = scalars.endIndex
        while end > start {
            let prev = scalars.index(before: end)
            if !ws.contains(scalars[prev]) {
                break
            }
            end = prev
        }
        return string[start..<end]
    }

    /// Clean preview text for list rows (collapses leading/trailing whitespace, keeps line breaks tidy).
    /// Operates in O(400) without copying large strings.
    public var previewText: String {
        switch kind {
        case .text:
            guard let text else { return "" }
            let slice = Self.trimmedSlice(text)
            guard !slice.isEmpty else { return "" }
            if let limitIndex = slice.index(slice.startIndex, offsetBy: 400, limitedBy: slice.endIndex),
               limitIndex < slice.endIndex {
                return String(slice[..<limitIndex]) + "…"
            }
            return String(slice)
        case .image:
            if let w = imageWidth, let h = imageHeight {
                return "Image (\(w) × \(h))"
            }
            return "Copied Image"
        case .files:
            guard let paths = filePaths, !paths.isEmpty else { return "Copied File" }
            let firstName = URL(fileURLWithPath: paths[0]).lastPathComponent
            if paths.count == 1 { return firstName }
            return "\(firstName) + \(paths.count - 1) more"
        }
    }

    public var isURL: Bool {
        guard kind == .text, let text else { return false }
        let slice = Self.trimmedSlice(text)
        // Quick prefix check in O(1) rejects almost all non-URLs before scanning or allocating.
        let utf8 = slice.utf8
        guard utf8.count >= 8 else { return false }
        guard Self.hasHTTPPrefix(utf8) else { return false }
        for byte in utf8 {
            if byte == 0x0A || byte == 0x20 || byte == 0x0D { // \n, space, \r
                return false
            }
        }
        guard let url = URL(string: String(slice)), let scheme = url.scheme?.lowercased() else {
            return false
        }
        return (scheme == "http" || scheme == "https") && url.host != nil
    }

    private static func hasHTTPPrefix(_ utf8: Substring.UTF8View) -> Bool {
        var idx = utf8.startIndex
        func nextLower() -> UInt8? {
            guard idx < utf8.endIndex else { return nil }
            let b = utf8[idx]
            utf8.formIndex(after: &idx)
            return (b >= 65 && b <= 90) ? (b &+ 32) : b
        }
        guard nextLower() == UInt8(ascii: "h"),
              nextLower() == UInt8(ascii: "t"),
              nextLower() == UInt8(ascii: "t"),
              nextLower() == UInt8(ascii: "p") else {
            return false
        }
        guard let fifth = nextLower() else { return false }
        if fifth == UInt8(ascii: ":") {
            return nextLower() == UInt8(ascii: "/") && nextLower() == UInt8(ascii: "/")
        }
        if fifth == UInt8(ascii: "s") {
            return nextLower() == UInt8(ascii: ":")
                && nextLower() == UInt8(ascii: "/")
                && nextLower() == UInt8(ascii: "/")
        }
        return false
    }

    /// Parses `#RRGGBB` or `#RGB` hex colors if the copied text is solely a color code.
    /// Runs in O(1) with zero allocations.
    public var detectedHexColor: (r: Double, g: Double, b: Double)? {
        guard kind == .text, let text else { return nil }
        let slice = Self.trimmedSlice(text)
        let utf8 = slice.utf8
        let count = utf8.count
        guard count == 4 || count == 7 else { return nil }
        var idx = utf8.startIndex
        guard utf8[idx] == UInt8(ascii: "#") else { return nil }
        utf8.formIndex(after: &idx)

        func hexNibble(_ byte: UInt8) -> UInt32? {
            switch byte {
            case 48...57: return UInt32(byte - 48)       // '0'...'9'
            case 65...70: return UInt32(byte - 55)       // 'A'...'F'
            case 97...102: return UInt32(byte - 87)      // 'a'...'f'
            default: return nil
            }
        }

        var value: UInt32 = 0
        if count == 4 {
            while idx < utf8.endIndex {
                guard let nibble = hexNibble(utf8[idx]) else { return nil }
                value = (value << 8) | (nibble << 4) | nibble
                utf8.formIndex(after: &idx)
            }
        } else {
            while idx < utf8.endIndex {
                guard let nibble = hexNibble(utf8[idx]) else { return nil }
                value = (value << 4) | nibble
                utf8.formIndex(after: &idx)
            }
        }

        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return (r, g, b)
    }

    public var characterCount: Int {
        text?.count ?? 0
    }

    /// True when a text clip contains any line break (including a trailing newline that would execute in a terminal).
    public var containsNewline: Bool {
        guard kind == .text, let text, !text.isEmpty else { return false }
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0x0A || v == 0x0D || v == 0x0B || v == 0x0C || v == 0x85 || v == 0x2028 || v == 0x2029 {
                return true
            }
        }
        return false
    }

    /// True when the raw text ends with a newline scalar (e.g. `\n` or `\r`).
    public var hasTrailingNewline: Bool {
        guard kind == .text, let last = text?.unicodeScalars.last else { return false }
        let v = last.value
        return v == 0x0A || v == 0x0D || v == 0x85 || v == 0x2028 || v == 0x2029
    }

    /// Counts lines without allocating a temporary array of substrings.
    public var lineCount: Int {
        guard let text, !text.isEmpty else { return 0 }
        var breaks = 0
        var sawNonASCII = false

        let result: Int? = text.utf8.withContiguousStorageIfAvailable { buf -> Int? in
            let count = buf.count
            var i = 0
            while i < count {
                let b = buf[i]
                if b >= 0x80 {
                    sawNonASCII = true
                    return nil
                }
                if b == 0x0A { // \n
                    breaks += 1
                } else if b == 0x0D { // \r or \r\n
                    breaks += 1
                    if i + 1 < count && buf[i + 1] == 0x0A {
                        i += 1
                    }
                } else if b == 0x0B || b == 0x0C { // vertical tab / form feed
                    breaks += 1
                }
                i += 1
            }
            return breaks + 1
        } ?? nil
        if let result, !sawNonASCII {
            return result
        }

        // Unicode fallback handling U+0085 (NEL), U+2028 (Line Separator), U+2029 (Paragraph Separator), and CRLF.
        breaks = 0
        var prevWasCR = false
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0x0A {
                if !prevWasCR { breaks += 1 }
                prevWasCR = false
            } else if v == 0x0D {
                breaks += 1
                prevWasCR = true
            } else {
                prevWasCR = false
                if v == 0x0B || v == 0x0C || v == 0x85 || v == 0x2028 || v == 0x2029 {
                    breaks += 1
                }
            }
        }
        return breaks + 1
    }

    /// Precompiled search query hoisted outside per-item loops so filtering doesn't
    /// re-trim, re-lowercase, or re-evaluate image keywords on every item.
    struct SearchQuery: Sendable {
        let trimmed: String
        /// Lowercased ASCII bytes if the trimmed query is pure 7-bit ASCII; nil otherwise.
        let asciiNeedle: [UInt8]?
        let matchesImageKeyword: Bool

        var isEmpty: Bool { trimmed.isEmpty }

        init(_ raw: String) {
            let trimmed = String(ClipboardItem.trimmedSlice(raw))
            self.trimmed = trimmed
            if trimmed.isEmpty {
                self.asciiNeedle = nil
                self.matchesImageKeyword = false
                return
            }

            var isASCII = true
            var loweredBytes: [UInt8] = []
            loweredBytes.reserveCapacity(trimmed.utf8.count)
            for b in trimmed.utf8 {
                if b >= 0x80 {
                    isASCII = false
                    break
                }
                loweredBytes.append((b >= 65 && b <= 90) ? (b &+ 32) : b)
            }
            self.asciiNeedle = isASCII ? loweredBytes : nil

            let needle = trimmed.lowercased()
            self.matchesImageKeyword =
                "image".contains(needle) || "png".contains(needle) || "screenshot".contains(needle)
        }
    }

    public func matches(query: String) -> Bool {
        matches(compiled: SearchQuery(query))
    }

    func matches(compiled: SearchQuery) -> Bool {
        guard !compiled.isEmpty else { return true }
        // Check O(1) / small fields before scanning potentially multi-megabyte text.
        if kind == .image && compiled.matchesImageKeyword {
            return true
        }
        if let app = sourceAppName, Self.containsMatch(in: app, query: compiled) {
            return true
        }
        if let paths = filePaths, paths.contains(where: { Self.containsMatch(in: $0, query: compiled) }) {
            return true
        }
        if let text, Self.containsMatch(in: text, query: compiled) {
            return true
        }
        return false
    }

    /// Case- and diacritic-insensitive substring check with a zero-allocation single-pass ASCII fast path.
    /// If either the query or haystack contains any non-ASCII byte (>= 0x80), automatically falls back to
    /// Foundation's Unicode-aware `[.caseInsensitive, .diacriticInsensitive]` search.
    private static func containsMatch(in haystack: String, query: SearchQuery) -> Bool {
        if let needle = query.asciiNeedle {
            let needleCount = needle.count
            if needleCount == 0 { return true }
            let foundResult: Bool? = haystack.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
                let hayCount = buf.count
                if hayCount < needleCount {
                    // Still verify no non-ASCII byte could decompose into a longer match (e.g. ligature 'ﬁ' matching "fi").
                    for i in 0..<hayCount where buf[i] >= 0x80 {
                        return nil
                    }
                    return false
                }
                let firstLower = needle[0]
                let firstUpper: UInt8 = (firstLower >= 97 && firstLower <= 122) ? (firstLower &- 32) : firstLower
                let lastStart = hayCount - needleCount
                var i = 0
                while i <= lastStart {
                    let b = buf[i]
                    if b >= 0x80 {
                        // Encountered non-ASCII: defer to full Unicode diacritic-insensitive search.
                        return nil
                    }
                    if b == firstLower || b == firstUpper {
                        var j = 1
                        while j < needleCount {
                            let hb = buf[i + j]
                            if hb >= 0x80 {
                                return nil
                            }
                            let folded = (hb >= 65 && hb <= 90) ? (hb &+ 32) : hb
                            if folded != needle[j] {
                                break
                            }
                            j += 1
                        }
                        if j == needleCount {
                            return true
                        }
                    }
                    i += 1
                }
                // Check remaining tail bytes for non-ASCII in case of ligatures/diacritics.
                while i < hayCount {
                    if buf[i] >= 0x80 {
                        return nil
                    }
                    i += 1
                }
                return false
            } ?? nil
            if let foundResult {
                return foundResult
            }
        }
        return haystack.range(of: query.trimmed, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}
