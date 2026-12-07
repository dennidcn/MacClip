import Foundation
import Carbon
import Combine

public struct HotkeyConfig: Codable, Equatable, Sendable {
    public var keyCode: UInt32
    public var modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// Defaults to Shift + Command + C (⇧⌘C), which doesn't clash with common editing shortcuts.
    public static let defaultClipboard = HotkeyConfig(
        keyCode: UInt32(kVK_ANSI_C),
        modifiers: UInt32(cmdKey | shiftKey)
    )

    /// Control + V (⌃V). With Control and Command swapped in macOS Keyboard settings, this is pressed as
    /// physical Command (next to Space) + V, just like Win + V on Windows. Not the default because, without
    /// the swap, it steals Control + V from terminals, vim and Emacs-style text fields.
    public static let windowsStyle = HotkeyConfig(
        keyCode: UInt32(kVK_ANSI_V),
        modifiers: UInt32(controlKey)
    )

    /// Shortcuts that would hijack core system or editing commands in every app if registered globally.
    private static let reservedCommandKeys: Set<Int> = [
        kVK_ANSI_A, kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_Z, kVK_ANSI_Q, kVK_ANSI_W,
        kVK_ANSI_H, kVK_ANSI_M, kVK_ANSI_S, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_T,
        kVK_ANSI_F, kVK_Tab, kVK_Space
    ]

    /// Returns a user-facing reason this shortcut can't be used, or nil if it's acceptable.
    public var validationMessage: String? {
        let primaryModifiers = UInt32(cmdKey | controlKey | optionKey)
        guard modifiers & primaryModifiers != 0 else {
            return "Include ⌘, ⌃ or ⌥ — a shortcut without them would block normal typing."
        }
        let key = Int(keyCode)
        let display = HotkeyFormatter.displayString(for: self)
        let isReserved =
            (modifiers == UInt32(cmdKey) && Self.reservedCommandKeys.contains(key)) ||
            (modifiers == UInt32(cmdKey | shiftKey) && key == kVK_ANSI_Z) ||
            (modifiers == UInt32(controlKey) && key == kVK_Space)
        if isReserved {
            return "\(display) is a system shortcut. Choose a different combination."
        }
        return nil
    }
}

public enum PopupPosition: String, Codable, CaseIterable, Identifiable, Sendable {
    case rememberLast = "Remember last position"
    case nearCursor = "Near mouse cursor"
    case screenCenter = "Center of active screen"

    public var id: String { rawValue }
}

public enum RetentionDuration: Int, Codable, CaseIterable, Identifiable, Sendable {
    case thirtyMinutes = 1800
    case oneHour = 3600
    case eightHours = 28800
    case twentyFourHours = 86400
    case never = 0

    public var id: Int { rawValue }

    public var timeInterval: TimeInterval? {
        rawValue > 0 ? TimeInterval(rawValue) : nil
    }

    public var label: String {
        switch self {
        case .thirtyMinutes: return "30 minutes"
        case .oneHour: return "1 hour"
        case .eightHours: return "8 hours"
        case .twentyFourHours: return "24 hours"
        case .never: return "Never"
        }
    }
}

@MainActor
public final class AppSettings: ObservableObject {
    public static let shared = AppSettings()

    private let defaults: UserDefaults

    private enum Keys {
        static let hotkey = "macclip.hotkey"
        static let autoPaste = "macclip.autoPaste"
        static let maxHistoryCount = "macclip.maxHistoryCount"
        static let retentionDuration = "macclip.retentionDuration"
        static let ignoreConcealed = "macclip.ignoreConcealed"
        static let popupPosition = "macclip.popupPosition"
        static let savedPopupOriginX = "macclip.savedPopupOriginX"
        static let savedPopupOriginY = "macclip.savedPopupOriginY"
        static let plainTextByDefault = "macclip.plainTextByDefault"
        static let hideFromScreenCapture = "macclip.hideFromScreenCapture"
        static let ignoredBundleIDs = "macclip.ignoredBundleIDs"
        static let memoryOnlyUnpinned = "macclip.memoryOnlyUnpinned"
        static let autoLockOnSleep = "macclip.autoLockOnSleep"
        static let protectTerminalAutoPaste = "macclip.protectTerminalAutoPaste"
    }

    public static let minHistoryCount = 10
    public static let maxHistoryCountLimit = 1000

    @Published public var hotkey: HotkeyConfig {
        didSet { saveHotkey() }
    }

    @Published public var autoPaste: Bool {
        didSet { defaults.set(autoPaste, forKey: Keys.autoPaste) }
    }

    @Published public var maxHistoryCount: Int {
        didSet { defaults.set(maxHistoryCount, forKey: Keys.maxHistoryCount) }
    }

    @Published public var retentionDuration: RetentionDuration {
        didSet { defaults.set(retentionDuration.rawValue, forKey: Keys.retentionDuration) }
    }

    @Published public var ignoreConcealed: Bool {
        didSet { defaults.set(ignoreConcealed, forKey: Keys.ignoreConcealed) }
    }

    @Published public var popupPosition: PopupPosition {
        didSet { defaults.set(popupPosition.rawValue, forKey: Keys.popupPosition) }
    }

    public var savedPopupOrigin: CGPoint? {
        get {
            guard defaults.object(forKey: Keys.savedPopupOriginX) != nil,
                  defaults.object(forKey: Keys.savedPopupOriginY) != nil else {
                return nil
            }
            return CGPoint(
                x: defaults.double(forKey: Keys.savedPopupOriginX),
                y: defaults.double(forKey: Keys.savedPopupOriginY)
            )
        }
        set {
            if let point = newValue {
                defaults.set(Double(point.x), forKey: Keys.savedPopupOriginX)
                defaults.set(Double(point.y), forKey: Keys.savedPopupOriginY)
            } else {
                defaults.removeObject(forKey: Keys.savedPopupOriginX)
                defaults.removeObject(forKey: Keys.savedPopupOriginY)
            }
        }
    }

    @Published public var plainTextByDefault: Bool {
        didSet { defaults.set(plainTextByDefault, forKey: Keys.plainTextByDefault) }
    }

    @Published public var hideFromScreenCapture: Bool {
        didSet { defaults.set(hideFromScreenCapture, forKey: Keys.hideFromScreenCapture) }
    }

    /// Additional user-configured bundle IDs to exclude from clipboard capture.
    @Published public var ignoredBundleIDs: [String] {
        didSet { defaults.set(ignoredBundleIDs, forKey: Keys.ignoredBundleIDs) }
    }

    /// When enabled, unpinned items stay strictly in RAM and are never written to disk; only pinned items persist.
    @Published public var memoryOnlyUnpinned: Bool {
        didSet { defaults.set(memoryOnlyUnpinned, forKey: Keys.memoryOnlyUnpinned) }
    }

    /// When encrypted vault is enabled, automatically locks the vault when the Mac goes to sleep.
    @Published public var autoLockOnSleep: Bool {
        didSet { defaults.set(autoLockOnSleep, forKey: Keys.autoLockOnSleep) }
    }

    /// Prevents synthetic ⌘V when pasting multi-line/newline text into terminal apps (copies to clipboard instead).
    @Published public var protectTerminalAutoPaste: Bool {
        didSet { defaults.set(protectTerminalAutoPaste, forKey: Keys.protectTerminalAutoPaste) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if let data = defaults.data(forKey: Keys.hotkey),
           let decoded = try? JSONDecoder().decode(HotkeyConfig.self, from: data) {
            self.hotkey = decoded
        } else {
            self.hotkey = .defaultClipboard
        }

        if defaults.object(forKey: Keys.autoPaste) != nil {
            self.autoPaste = defaults.bool(forKey: Keys.autoPaste)
        } else {
            self.autoPaste = true
        }

        let storedMax = defaults.integer(forKey: Keys.maxHistoryCount)
        if storedMax > 0 {
            self.maxHistoryCount = min(max(storedMax, Self.minHistoryCount), Self.maxHistoryCountLimit)
        } else {
            self.maxHistoryCount = 200
        }

        if defaults.object(forKey: Keys.retentionDuration) != nil,
           let parsed = RetentionDuration(rawValue: defaults.integer(forKey: Keys.retentionDuration)) {
            self.retentionDuration = parsed
        } else {
            self.retentionDuration = .oneHour
        }

        if defaults.object(forKey: Keys.ignoreConcealed) != nil {
            self.ignoreConcealed = defaults.bool(forKey: Keys.ignoreConcealed)
        } else {
            self.ignoreConcealed = true
        }

        if let rawPos = defaults.string(forKey: Keys.popupPosition),
           let pos = PopupPosition(rawValue: rawPos) {
            self.popupPosition = pos
        } else {
            self.popupPosition = .rememberLast
        }

        if defaults.object(forKey: Keys.plainTextByDefault) != nil {
            self.plainTextByDefault = defaults.bool(forKey: Keys.plainTextByDefault)
        } else {
            self.plainTextByDefault = false
        }

        if defaults.object(forKey: Keys.hideFromScreenCapture) != nil {
            self.hideFromScreenCapture = defaults.bool(forKey: Keys.hideFromScreenCapture)
        } else {
            self.hideFromScreenCapture = true
        }

        if let storedIgnored = defaults.stringArray(forKey: Keys.ignoredBundleIDs) {
            self.ignoredBundleIDs = storedIgnored
        } else {
            self.ignoredBundleIDs = []
        }

        if defaults.object(forKey: Keys.memoryOnlyUnpinned) != nil {
            self.memoryOnlyUnpinned = defaults.bool(forKey: Keys.memoryOnlyUnpinned)
        } else {
            self.memoryOnlyUnpinned = false
        }

        if defaults.object(forKey: Keys.autoLockOnSleep) != nil {
            self.autoLockOnSleep = defaults.bool(forKey: Keys.autoLockOnSleep)
        } else {
            self.autoLockOnSleep = true
        }

        if defaults.object(forKey: Keys.protectTerminalAutoPaste) != nil {
            self.protectTerminalAutoPaste = defaults.bool(forKey: Keys.protectTerminalAutoPaste)
        } else {
            self.protectTerminalAutoPaste = true
        }
    }

    private func saveHotkey() {
        if let data = try? JSONEncoder().encode(hotkey) {
            defaults.set(data, forKey: Keys.hotkey)
        }
    }
}
