import Foundation
import AppKit
import Carbon
import Combine
import ApplicationServices
import ImageIO
import UniformTypeIdentifiers
import os

public enum PasteOutcome: Equatable, Sendable {
    case pasted
    case copiedOnly
    case copiedNeedsAccessibility
    /// Multi-line/newline text targeted at a terminal app was copied only (no synthetic ⌘V) to prevent unintended execution.
    case copiedTerminalGuard
    /// The item's underlying data (an image file, or every copied file) no longer exists; nothing was written.
    case itemUnavailable
}

/// Provides `.tiff` on demand only when a receiving app explicitly requests it, avoiding decoding and
/// transferring tens of megabytes of uncompressed TIFF on every PNG image paste.
private final class LazyImageTIFFProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    let itemID: UUID
    private let pngDataLock: OSAllocatedUnfairLock<Data?>
    private let onFinished: () -> Void

    init(itemID: UUID, pngData: Data, onFinished: @escaping () -> Void) {
        self.itemID = itemID
        self.pngDataLock = OSAllocatedUnfairLock(initialState: pngData)
        self.onFinished = onFinished
    }

    /// Drops retained image bytes immediately (e.g. when the item is deleted or history is cleared)
    /// while keeping the provider object alive until AppKit finishes with it.
    func revoke() {
        pngDataLock.withLock { $0 = nil }
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .tiff else { return }
        guard let pngData = pngDataLock.withLock({ $0 }) else { return }
        if let tiffData = Self.convertPNGToTIFF(pngData) {
            item.setData(tiffData, forType: .tiff)
        }
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        revoke()
        onFinished()
    }

    private static func convertPNGToTIFF(_ pngData: Data) -> Data? {
        guard ClipboardMonitor.acceptableImageSize(pngData, expectedType: .png) != nil else {
            return nil
        }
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
    /// Known terminal emulator bundle IDs (lowercased) protected against accidental multi-line auto-paste execution.
    public static let terminalBundleIDs: Set<String> = [
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "dev.warp.warp-stable",
        "com.mitchellh.ghostty",
        "org.alacritty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "com.panic.prompt3",
        "org.tabby",
        "com.raphaelamorim.rio"
    ]

    public static func shouldGuardTerminalAutoPaste(
        item: ClipboardItem,
        targetBundleID: String?,
        protectTerminals: Bool
    ) -> Bool {
        guard protectTerminals,
              item.kind == .text,
              item.containsNewline,
              let bid = targetBundleID, !bid.isEmpty else {
            return false
        }
        return terminalBundleIDs.contains(bid.lowercased())
    }

    private let pasteboard: NSPasteboard
    private let store: ClipboardStore
    private let monitor: ClipboardMonitor
    private let settings: AppSettings

    /// Retains the active lazy image provider while our image remains on the pasteboard.
    private var activeImageProvider: LazyImageTIFFProvider?
    private var activeImageProviderID: UInt64 = 0
    private var activeImageChangeCount: Int?
    private var cancellables = Set<AnyCancellable>()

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

        store.$items
            .dropFirst()
            .sink { [weak self] newItems in
                guard let self, let provider = self.activeImageProvider else { return }
                if !newItems.contains(where: { $0.id == provider.itemID }) {
                    provider.revoke()
                    if let expectedCount = self.activeImageChangeCount,
                       self.pasteboard.changeCount == expectedCount {
                        self.pasteboard.clearContents()
                        self.monitor.markInternalWrite()
                    }
                    self.activeImageChangeCount = nil
                }
            }
            .store(in: &cancellables)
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
        let expectedChangeCount = pasteboard.changeCount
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

        if Self.shouldGuardTerminalAutoPaste(
            item: item,
            targetBundleID: validTarget.bundleIdentifier,
            protectTerminals: settings.protectTerminalAutoPaste
        ) {
            return .copiedTerminalGuard
        }

        guard Self.isAccessibilityTrusted() else {
            return .copiedNeedsAccessibility
        }

        schedulePasteWhenFrontmost(pid: validTarget.processIdentifier, expectedChangeCount: expectedChangeCount)
        return .pasted
    }

    /// Confirms both the target app is frontmost and the pasteboard still holds our exact write
    /// before injecting synthetic ⌘V.
    public static func shouldSynthesizePaste(
        frontmostPID: pid_t?,
        targetPID: pid_t,
        currentChangeCount: Int,
        expectedChangeCount: Int
    ) -> Bool {
        frontmostPID == targetPID && currentChangeCount == expectedChangeCount
    }

    /// Posts ⌘V only after `pid` is confirmed frontmost, using NSWorkspace activation notifications
    /// rather than continuous polling so latency is minimal and stale attempts are cleanly cancelled.
    private func schedulePasteWhenFrontmost(pid: pid_t, expectedChangeCount: Int) {
        let attemptID = pasteAttemptID

        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            scheduleSettleAndPaste(pid: pid, attemptID: attemptID, expectedChangeCount: expectedChangeCount)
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
                    self.scheduleSettleAndPaste(pid: pid, attemptID: attemptID, expectedChangeCount: expectedChangeCount)
                }
            }
        }

        // Safety fallback in case the target app finished activating just before our observer was added.
        let fallback = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pasteAttemptID == attemptID else { return }
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                    self.clearActivationWaiters()
                    self.scheduleSettleAndPaste(pid: pid, attemptID: attemptID, expectedChangeCount: expectedChangeCount)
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

    private func scheduleSettleAndPaste(pid: pid_t, attemptID: UInt64, expectedChangeCount: Int) {
        settleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pasteAttemptID == attemptID else { return }
                self.settleWork = nil
                guard Self.shouldSynthesizePaste(
                    frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                    targetPID: pid,
                    currentChangeCount: self.pasteboard.changeCount,
                    expectedChangeCount: expectedChangeCount
                ) else { return }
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
            activeImageProvider?.revoke()
            activeImageProvider = nil
            activeImageChangeCount = nil
            pasteboard.clearContents()
            pasteboard.writeObjects([pbItem])

        case .image:
            guard let pngData = store.imageData(for: item),
                  ClipboardMonitor.acceptableImageSize(pngData, expectedType: .png) != nil else {
                return false
            }
            let pbItem = NSPasteboardItem()
            pbItem.setData(pngData, forType: .png)
            activeImageProviderID &+= 1
            let providerID = activeImageProviderID
            let provider = LazyImageTIFFProvider(itemID: item.id, pngData: pngData) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.activeImageProviderID == providerID else { return }
                    self.activeImageProvider = nil
                    self.activeImageChangeCount = nil
                }
            }
            pbItem.setDataProvider(provider, forTypes: [.tiff])
            activeImageProvider?.revoke()
            activeImageProvider = provider
            pasteboard.clearContents()
            pasteboard.writeObjects([pbItem])
            activeImageChangeCount = pasteboard.changeCount

        case .files:
            let urls = (item.filePaths ?? [])
                .filter { FileManager.default.fileExists(atPath: $0) }
                .map { URL(fileURLWithPath: $0) as NSURL }
            guard !urls.isEmpty else { return false }
            activeImageProvider?.revoke()
            activeImageProvider = nil
            activeImageChangeCount = nil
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
