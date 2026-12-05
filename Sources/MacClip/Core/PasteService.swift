import Foundation
import AppKit
import Carbon
import ApplicationServices
import ImageIO
import UniformTypeIdentifiers

public enum PasteOutcome: Equatable, Sendable {
    case pasted
    case copiedOnly
    case copiedNeedsAccessibility
    /// The item's underlying data (an image file, or every copied file) no longer exists; nothing was written.
    case itemUnavailable
}

/// Provides `.tiff` on demand only when a receiving app explicitly requests it, avoiding decoding and
/// transferring tens of megabytes of uncompressed TIFF on every PNG image paste.
private final class LazyImageTIFFProvider: NSObject, NSPasteboardItemDataProvider {
    private let pngData: Data
    private let onFinished: () -> Void

    init(pngData: Data, onFinished: @escaping () -> Void) {
        self.pngData = pngData
        self.onFinished = onFinished
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .tiff else { return }
        if let tiffData = Self.convertPNGToTIFF(pngData) {
            item.setData(tiffData, forType: .tiff)
        }
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        onFinished()
    }

    private static func convertPNGToTIFF(_ pngData: Data) -> Data? {
        if let source = CGImageSourceCreateWithData(pngData as CFData, nil),
           let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            let out = NSMutableData()
            if let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.tiff.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, cgImage, nil)
                if CGImageDestinationFinalize(dest) {
                    return out as Data
                }
            }
        }
        return NSImage(data: pngData)?.tiffRepresentation
    }
}

@MainActor
public final class PasteService {
    private let pasteboard: NSPasteboard
    private let store: ClipboardStore
    private let monitor: ClipboardMonitor
    private let settings: AppSettings

    /// Retains the active lazy image provider while our image remains on the pasteboard.
    private var activeImageProvider: LazyImageTIFFProvider?
    private var activeImageProviderID: UInt64 = 0

    /// State for cancelling any in-flight auto-paste if the popup reopens or another paste starts.
    private var pasteAttemptID: UInt64 = 0
    private var activationObserver: NSObjectProtocol?
    private var activationTimeoutWork: DispatchWorkItem?
    private var activationFallbackWork: DispatchWorkItem?
    private var settleWork: DispatchWorkItem?

    /// How long to wait for the target app to become frontmost before giving up on auto-paste.
    private static let activationTimeout: TimeInterval = 0.6
    private static let activationFallbackDelay: TimeInterval = 0.04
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

    /// Cancels any pending auto-paste sequence (activation wait or delayed ⌘V keystroke).
    public func cancelPendingPaste() {
        pasteAttemptID &+= 1
        if let observer = activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            activationObserver = nil
        }
        activationTimeoutWork?.cancel()
        activationTimeoutWork = nil
        activationFallbackWork?.cancel()
        activationFallbackWork = nil
        settleWork?.cancel()
        settleWork = nil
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
        cancelPendingPaste()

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

        schedulePasteWhenFrontmost(pid: validTarget.processIdentifier)
        return .pasted
    }

    /// Posts ⌘V only after `pid` is confirmed frontmost, using NSWorkspace activation notifications
    /// rather than continuous polling so latency is minimal and stale attempts are cleanly cancelled.
    private func schedulePasteWhenFrontmost(pid: pid_t) {
        let attemptID = pasteAttemptID

        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            scheduleSettleAndPaste(pid: pid, attemptID: attemptID)
            return
        }

        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let activatedApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let activatedPID = activatedApp?.processIdentifier
            MainActor.assumeIsolated {
                guard let self, self.pasteAttemptID == attemptID else { return }
                if activatedPID == pid || NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                    self.clearActivationWaiters()
                    self.scheduleSettleAndPaste(pid: pid, attemptID: attemptID)
                }
            }
        }

        // Safety fallback in case the target app finished activating just before our observer was added.
        let fallback = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pasteAttemptID == attemptID else { return }
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                    self.clearActivationWaiters()
                    self.scheduleSettleAndPaste(pid: pid, attemptID: attemptID)
                }
            }
        }
        activationFallbackWork = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.activationFallbackDelay, execute: fallback)

        // Monotonic timeout: if the target app never activates, leave the item copied on the clipboard.
        let timeout = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pasteAttemptID == attemptID else { return }
                self.cancelPendingPaste()
            }
        }
        activationTimeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.activationTimeout, execute: timeout)
    }

    private func clearActivationWaiters() {
        if let observer = activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            activationObserver = nil
        }
        activationTimeoutWork?.cancel()
        activationTimeoutWork = nil
        activationFallbackWork?.cancel()
        activationFallbackWork = nil
    }

    private func scheduleSettleAndPaste(pid: pid_t, attemptID: UInt64) {
        settleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pasteAttemptID == attemptID else { return }
                self.settleWork = nil
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                Self.synthesizeCommandV()
            }
        }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.focusSettleDelay, execute: work)
    }

    /// Writes the item to the pasteboard. Returns false (leaving the pasteboard untouched) when the
    /// item's data is gone, so the user's current clipboard isn't wiped by a failed paste.
    @discardableResult
    public func writeItemToPasteboard(_ item: ClipboardItem, asPlainText: Bool) -> Bool {
        switch item.kind {
        case .text:
            let text = item.text ?? ""
            let pbItem = NSPasteboardItem()
            if !asPlainText, let rtfData = item.rtfData {
                pbItem.setData(rtfData, forType: .rtf)
            }
            pbItem.setString(text, forType: .string)
            activeImageProvider = nil
            pasteboard.clearContents()
            pasteboard.writeObjects([pbItem])

        case .image:
            guard let url = store.imageURL(for: item),
                  let pngData = try? Data(contentsOf: url) else {
                return false
            }
            let pbItem = NSPasteboardItem()
            pbItem.setData(pngData, forType: .png)
            activeImageProviderID &+= 1
            let providerID = activeImageProviderID
            let provider = LazyImageTIFFProvider(pngData: pngData) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.activeImageProviderID == providerID else { return }
                    self.activeImageProvider = nil
                }
            }
            pbItem.setDataProvider(provider, forTypes: [.tiff])
            activeImageProvider = provider
            pasteboard.clearContents()
            pasteboard.writeObjects([pbItem])

        case .files:
            let urls = (item.filePaths ?? [])
                .filter { FileManager.default.fileExists(atPath: $0) }
                .map { URL(fileURLWithPath: $0) as NSURL }
            guard !urls.isEmpty else { return false }
            activeImageProvider = nil
            pasteboard.clearContents()
            pasteboard.writeObjects(urls)
        }

        monitor.markInternalWrite()
        return true
    }

    /// Posts a logical Command + V keystroke directly at the session event tap using `.privateState`
    /// so physically held modifiers (e.g. Shift from ⇧↵ or Control from ⌃V) cannot bleed into ⌘V.
    private static func synthesizeCommandV() {
        guard let source = CGEventSource(stateID: .privateState) else { return }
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
