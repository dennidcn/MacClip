import Foundation
import AppKit
import Carbon
import ApplicationServices

public enum PasteOutcome: Equatable, Sendable {
    case pasted
    case copiedOnly
    case copiedNeedsAccessibility
    /// The item's underlying data (an image file, or every copied file) no longer exists; nothing was written.
    case itemUnavailable
}

@MainActor
public final class PasteService {
    private let pasteboard: NSPasteboard
    private let store: ClipboardStore
    private let monitor: ClipboardMonitor
    private let settings: AppSettings

    /// How long to wait for the target app to become frontmost before giving up on auto-paste.
    private static let activationTimeout: TimeInterval = 0.6
    private static let activationPollInterval: TimeInterval = 0.03
    /// Extra settle time after the target is frontmost, so its key window can take keyboard focus.
    private static let focusSettleDelay: TimeInterval = 0.05

    public init(
        pasteboard: NSPasteboard = .general,
        store: ClipboardStore,
        monitor: ClipboardMonitor,
        settings: AppSettings? = nil
    ) {
        self.pasteboard = pasteboard
        self.store = store
        self.monitor = monitor
        self.settings = settings ?? .shared
    }

    public static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    public static func requestAccessibilityPermission() {
        // Literal value of kAXTrustedCheckOptionPrompt (the C global isn't concurrency-safe to reference in Swift 6).
        let key = "AXTrustedCheckOptionPrompt"
        let options: CFDictionary = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Writes `item` to the general pasteboard, marks our monitor to ignore the write,
    /// and optionally reactivates `targetApp` and synthesizes logical Command+V once it is frontmost.
    @discardableResult
    public func selectAndPaste(
        item: ClipboardItem,
        targetApp: NSRunningApplication?,
        forcePlainText: Bool = false,
        copyOnly: Bool = false,
        onBeforePaste: (() -> Void)? = nil
    ) -> PasteOutcome {
        guard writeItemToPasteboard(item, asPlainText: forcePlainText || settings.plainTextByDefault) else {
            return .itemUnavailable
        }
        store.bumpToTop(id: item.id)

        onBeforePaste?()

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let validTarget = targetApp.flatMap { app in
            (!app.isTerminated && app.processIdentifier != ownPID) ? app : nil
        }
        if let validTarget {
            NSApp.yieldActivation(to: validTarget)
            validTarget.activate(options: [])
        }

        guard !copyOnly, settings.autoPaste else {
            return .copiedOnly
        }

        // Without a known target we can't tell where a synthetic ⌘V would land, so just leave it copied.
        guard let validTarget else {
            return .copiedOnly
        }

        guard Self.isAccessibilityTrusted() else {
            return .copiedNeedsAccessibility
        }

        Self.pasteWhenFrontmost(
            pid: validTarget.processIdentifier,
            deadline: Date().addingTimeInterval(Self.activationTimeout)
        )
        return .pasted
    }

    /// Posts ⌘V only after `pid` is confirmed frontmost; if it never becomes frontmost, the item simply
    /// stays on the clipboard rather than being pasted into whichever app happens to be in front.
    private static func pasteWhenFrontmost(pid: pid_t, deadline: Date) {
        DispatchQueue.main.asyncAfter(deadline: .now() + activationPollInterval) {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                DispatchQueue.main.asyncAfter(deadline: .now() + focusSettleDelay) {
                    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                    synthesizeCommandV()
                }
            } else if Date() < deadline {
                pasteWhenFrontmost(pid: pid, deadline: deadline)
            }
        }
    }

    /// Writes the item to the pasteboard. Returns false (leaving the pasteboard untouched) when the
    /// item's data is gone, so the user's current clipboard isn't wiped by a failed paste.
    @discardableResult
    public func writeItemToPasteboard(_ item: ClipboardItem, asPlainText: Bool) -> Bool {
        switch item.kind {
        case .text:
            let text = item.text ?? ""
            pasteboard.clearContents()
            if !asPlainText, let rtfData = item.rtfData {
                pasteboard.declareTypes([.rtf, .string], owner: nil)
                pasteboard.setData(rtfData, forType: .rtf)
                pasteboard.setString(text, forType: .string)
            } else {
                pasteboard.setString(text, forType: .string)
            }

        case .image:
            guard let url = store.imageURL(for: item),
                  let pngData = try? Data(contentsOf: url) else {
                return false
            }
            var types: [NSPasteboard.PasteboardType] = [.png]
            let tiffData = NSImage(data: pngData)?.tiffRepresentation
            if tiffData != nil {
                types.append(.tiff)
            }
            pasteboard.clearContents()
            pasteboard.declareTypes(types, owner: nil)
            pasteboard.setData(pngData, forType: .png)
            if let tiffData {
                pasteboard.setData(tiffData, forType: .tiff)
            }

        case .files:
            let urls = (item.filePaths ?? [])
                .filter { FileManager.default.fileExists(atPath: $0) }
                .map { URL(fileURLWithPath: $0) as NSURL }
            guard !urls.isEmpty else { return false }
            pasteboard.clearContents()
            pasteboard.writeObjects(urls)
        }

        monitor.markInternalWrite()
        return true
    }

    /// Posts a logical Command + V keystroke directly at the session event tap.
    /// Note: CGEvent flags use logical macOS modifiers, so `.maskCommand` triggers Paste in apps
    /// regardless of whether Control and Command are physically swapped in System Settings.
    private static func synthesizeCommandV() {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }
        let vKeyCode = CGKeyCode(kVK_ANSI_V)

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false) else {
            return
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cgSessionEventTap)
        keyUp.post(tap: .cgSessionEventTap)
    }
}
