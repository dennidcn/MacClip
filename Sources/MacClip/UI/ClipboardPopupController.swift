import AppKit
import SwiftUI
import Carbon
import Combine

public struct RowRGBColor: Equatable, Sendable {
    public let r: Double
    public let g: Double
    public let b: Double
}

/// Precomputed per-row presentation fields so SwiftUI row rendering stays O(1) during hover,
/// scrolling, and keyboard navigation — even for multi-megabyte text clips.
public struct RowDisplayMetrics: Equatable, Sendable {
    public let previewText: String
    public let isURL: Bool
    public let hexColor: RowRGBColor?
    public let characterCount: Int
    public let lineCount: Int
    public let hasTrailingNewline: Bool
    public let abbreviatedFirstPath: String?

    init(item: ClipboardItem) {
        self.previewText = item.previewText
        if item.kind == .text {
            if let rgb = item.detectedHexColor {
                self.hexColor = RowRGBColor(r: rgb.r, g: rgb.g, b: rgb.b)
                self.isURL = false
            } else {
                self.hexColor = nil
                self.isURL = item.isURL
            }
            self.characterCount = item.characterCount
            self.lineCount = item.lineCount
            self.hasTrailingNewline = item.hasTrailingNewline
            self.abbreviatedFirstPath = nil
        } else if item.kind == .files {
            self.hexColor = nil
            self.isURL = false
            self.characterCount = 0
            self.lineCount = 0
            self.hasTrailingNewline = false
            self.abbreviatedFirstPath = item.filePaths?.first.map { ($0 as NSString).abbreviatingWithTildeInPath }
        } else {
            self.hexColor = nil
            self.isURL = false
            self.characterCount = 0
            self.lineCount = 0
            self.hasTrailingNewline = false
            self.abbreviatedFirstPath = nil
        }
    }
}

@MainActor
public final class ClipboardPopupViewModel: ObservableObject {
    @Published public var searchText: String = "" {
        didSet {
            guard !isBatchUpdating, oldValue != searchText else { return }
            recomputeVisibleItems(from: latestItems)
        }
    }
    @Published public var selectedFilter: ClipboardFilter = .all {
        didSet {
            guard !isBatchUpdating, oldValue != selectedFilter else { return }
            recomputeVisibleItems(from: latestItems)
        }
    }
    @Published public var selectedIndex: Int = 0
    @Published public var hoveredID: UUID?
    @Published public var accessibilityTrusted: Bool = PasteService.isAccessibilityTrusted()
    @Published public var statusBanner: String?
    /// Bumped on every open so the view can re-focus the search field (onAppear only fires once
    /// because the panel is reused).
    @Published public var focusRequest = 0
    /// Cached filtered items recomputed only when store items, filter, or search text change.
    @Published public private(set) var visibleItems: [ClipboardItem] = []
    @Published public private(set) var totalItemCount: Int = 0
    @Published public private(set) var pinnedCount: Int = 0
    @Published public private(set) var unpinnedCount: Int = 0
    /// Snapshot timestamp captured when opening/updating the popup so rows don't call `Date()` per row.
    @Published public private(set) var referenceDate: Date = Date()
    /// Bumped whenever an off-main-thread thumbnail decode finishes so image rows refresh cleanly.
    @Published public private(set) var thumbnailRevision: Int = 0
    @Published public private(set) var isVaultLocked: Bool = false
    @Published public var unlockError: String?
    @Published public var unlockPassphrase: String = ""
    @Published public var confirmingVaultReset: Bool = false
    public var isPanelVisible = false

    /// Whether the latest selection change came from the keyboard. Only keyboard moves scroll the list;
    /// scrolling on hover would move a different row under the cursor and cause a feedback loop.
    public var selectionFromKeyboard = true
    /// Keyboard scrolling moves rows under a stationary cursor; ignore the resulting hover events briefly
    /// so they don't yank the selection back to the mouse.
    public private(set) var lastKeyboardMove = Date.distantPast

    public var hoverSelectionAllowed: Bool {
        Date().timeIntervalSince(lastKeyboardMove) > 0.35
    }

    public let store: ClipboardStore
    private var latestItems: [ClipboardItem] = []
    private var isBatchUpdating = false
    private var cancellables = Set<AnyCancellable>()

    private struct MetricsCacheKey: Hashable {
        let id: UUID
        let contentHash: String
    }
    private var metricsCache: [MetricsCacheKey: RowDisplayMetrics] = [:]
    private var failedThumbnails = Set<String>()
    private var requestedThumbnails = Set<String>()

    public init(store: ClipboardStore) {
        self.store = store
        // Seed initial state synchronously from the store before subscribing.
        self.isVaultLocked = store.isVaultLocked
        handleItemsUpdated(store.items)
        // Consume the new array delivered by `$items` directly; `@Published` emits during `willSet`,
        // so reading `store.items` inside `.sink` would observe the stale pre-mutation array.
        store.$items
            .dropFirst()
            .sink { [weak self] newItems in
                self?.handleItemsUpdated(newItems)
            }
            .store(in: &cancellables)
        store.$isVaultLocked
            .dropFirst()
            .sink { [weak self] locked in
                self?.isVaultLocked = locked
                if !locked {
                    self?.unlockError = nil
                }
            }
            .store(in: &cancellables)
    }

    public func unlockVault(passphrase: String) -> Bool {
        do {
            try store.unlockVault(passphrase: passphrase)
            unlockError = nil
            return true
        } catch VaultError.wrongPassphrase {
            unlockError = "Incorrect passphrase. Please try again."
            return false
        } catch {
            unlockError = "Unable to unlock vault. It may be corrupted."
            return false
        }
    }

    public var selectedItem: ClipboardItem? {
        guard visibleItems.indices.contains(selectedIndex) else { return nil }
        return visibleItems[selectedIndex]
    }

    public func displayMetrics(for item: ClipboardItem) -> RowDisplayMetrics {
        let key = MetricsCacheKey(id: item.id, contentHash: item.contentHash)
        if let cached = metricsCache[key] {
            return cached
        }
        let computed = RowDisplayMetrics(item: item)
        metricsCache[key] = computed
        return computed
    }

    public func cachedThumbnail(for item: ClipboardItem) -> NSImage? {
        store.cachedImage(for: item)
    }

    public func isThumbnailUnavailable(for item: ClipboardItem) -> Bool {
        guard let fileName = item.imageFileName else { return true }
        return failedThumbnails.contains(fileName)
    }

    public func requestThumbnailIfNeeded(for item: ClipboardItem) {
        guard item.kind == .image, let fileName = item.imageFileName else { return }
        if store.cachedImage(for: item) != nil || failedThumbnails.contains(fileName) {
            return
        }
        guard requestedThumbnails.insert(fileName).inserted else { return }
        store.loadThumbnail(for: item) { [weak self] image in
            guard let self else { return }
            self.requestedThumbnails.remove(fileName)
            if image == nil {
                self.failedThumbnails.insert(fileName)
            }
            self.thumbnailRevision &+= 1
        }
    }

    public func resetForOpen() {
        isBatchUpdating = true
        searchText = ""
        selectedFilter = .all
        selectedIndex = 0
        hoveredID = nil
        statusBanner = nil
        unlockError = nil
        unlockPassphrase = ""
        confirmingVaultReset = false
        referenceDate = Date()
        accessibilityTrusted = PasteService.isAccessibilityTrusted()
        focusRequest += 1
        isBatchUpdating = false
        recomputeVisibleItems(from: latestItems)
    }

    public func refreshAccessibilityStatus() {
        accessibilityTrusted = PasteService.isAccessibilityTrusted()
    }

    public func setHover(hovering: Bool, itemID: UUID, index: Int) {
        let nextHovered: UUID? = hovering ? itemID : (hoveredID == itemID ? nil : hoveredID)
        if hoveredID != nextHovered {
            hoveredID = nextHovered
        }
        if hovering && selectedIndex != index && hoverSelectionAllowed {
            selectionFromKeyboard = false
            selectedIndex = index
        }
    }

    public func moveSelection(delta: Int) {
        let count = visibleItems.count
        guard count > 0 else {
            if selectedIndex != 0 { selectedIndex = 0 }
            return
        }
        selectionFromKeyboard = true
        lastKeyboardMove = Date()
        let next = max(0, min(count - 1, selectedIndex + delta))
        if selectedIndex != next {
            selectedIndex = next
        }
    }

    public func clampSelection() {
        let count = visibleItems.count
        if count == 0 {
            if selectedIndex != 0 { selectedIndex = 0 }
        } else if selectedIndex >= count {
            selectedIndex = count - 1
        }
    }

    private func handleItemsUpdated(_ newItems: [ClipboardItem]) {
        latestItems = newItems
        var pinned = 0
        var activeKeys = Set<MetricsCacheKey>()
        activeKeys.reserveCapacity(newItems.count)
        for item in newItems {
            if item.isPinned { pinned += 1 }
            activeKeys.insert(MetricsCacheKey(id: item.id, contentHash: item.contentHash))
        }
        totalItemCount = newItems.count
        pinnedCount = pinned
        unpinnedCount = newItems.count - pinned
        if !metricsCache.isEmpty {
            metricsCache = metricsCache.filter { activeKeys.contains($0.key) }
        }
        if !failedThumbnails.isEmpty {
            let activeImages = Set(newItems.compactMap(\.imageFileName))
            failedThumbnails.formIntersection(activeImages)
        }
        recomputeVisibleItems(from: newItems)
    }

    private func recomputeVisibleItems(from source: [ClipboardItem]) {
        visibleItems = ClipboardStore.filterItems(source, filter: selectedFilter, query: searchText)
        clampSelection()
    }
}

private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
public final class ClipboardPopupController: NSObject, NSWindowDelegate {
    private let store: ClipboardStore
    private let pasteService: PasteService
    private let settings: AppSettings
    private let onOpenSettings: () -> Void

    public let viewModel: ClipboardPopupViewModel
    private var panel: KeyablePanel?
    private var previousApp: NSRunningApplication?
    private var localKeyMonitor: Any?
    private var isPositioningProgrammatically = false
    private var pendingOriginSave: DispatchWorkItem?
    private var pendingOriginValue: CGPoint?
    private var cancellables = Set<AnyCancellable>()

    private let panelSize = NSSize(width: 392, height: 520)

    private static let numberKeys: [Int: Int] = [
        kVK_ANSI_1: 0, kVK_ANSI_2: 1, kVK_ANSI_3: 2,
        kVK_ANSI_4: 3, kVK_ANSI_5: 4, kVK_ANSI_6: 5,
        kVK_ANSI_7: 6, kVK_ANSI_8: 7, kVK_ANSI_9: 8
    ]

    public init(
        store: ClipboardStore,
        pasteService: PasteService,
        settings: AppSettings? = nil,
        onOpenSettings: @escaping () -> Void
    ) {
        self.store = store
        self.pasteService = pasteService
        self.settings = settings ?? .shared
        self.onOpenSettings = onOpenSettings
        self.viewModel = ClipboardPopupViewModel(store: store)
        super.init()

        self.settings.$hideFromScreenCapture
            .sink { [weak self] hide in
                self?.panel?.sharingType = hide ? .none : .readOnly
            }
            .store(in: &cancellables)
    }

    public var isVisible: Bool {
        panel?.isVisible ?? false
    }

    public func toggle() {
        if isVisible {
            hide(restoreFocus: true)
        } else {
            show()
        }
    }

    public func show() {
        pasteService.cancelPendingPaste()

        // Only remember a target when another app is in front. If our own Settings window is in front,
        // there's no app to paste into, and a remembered app from an earlier session would be stale.
        let frontApp = NSWorkspace.shared.frontmostApplication
        if frontApp?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = frontApp
        } else {
            previousApp = nil
        }

        store.pruneExpired()
        viewModel.isPanelVisible = true
        viewModel.resetForOpen()
        ensurePanel()

        guard let panel else { return }
        panel.sharingType = settings.hideFromScreenCapture ? .none : .readOnly
        positionPanel(panel)
        installKeyMonitor()

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    public func hide(restoreFocus: Bool) {
        flushPendingOriginSave()
        viewModel.isPanelVisible = false
        viewModel.unlockPassphrase = ""
        viewModel.confirmingVaultReset = false
        removeKeyMonitor()
        panel?.orderOut(nil)
        if restoreFocus, let previousApp, !previousApp.isTerminated,
           previousApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            NSApp.yieldActivation(to: previousApp)
            previousApp.activate(options: [])
        }
        previousApp = nil
    }

    public func pasteItem(_ item: ClipboardItem, forcePlainText: Bool = false, copyOnly: Bool = false) {
        let target = previousApp
        let outcome = pasteService.selectAndPaste(
            item: item,
            targetApp: target,
            forcePlainText: forcePlainText,
            copyOnly: copyOnly,
            onBeforePaste: { [weak self] in
                self?.flushPendingOriginSave()
                self?.viewModel.isPanelVisible = false
                self?.removeKeyMonitor()
                self?.panel?.orderOut(nil)
            }
        )

        switch outcome {
        case .copiedNeedsAccessibility:
            viewModel.refreshAccessibilityStatus()
            previousApp = nil
        case .itemUnavailable:
            // The panel stays open and the clipboard is untouched.
            viewModel.statusBanner = item.kind == .image
                ? "This image is no longer available."
                : "These files no longer exist."
        case .pasted, .copiedOnly, .copiedTerminalGuard:
            previousApp = nil
        }
    }

    private func ensurePanel() {
        if panel != nil { return }

        let p = KeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .popUpMenu
        p.isMovable = true
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.sharingType = settings.hideFromScreenCapture ? .none : .readOnly
        p.hidesOnDeactivate = false
        p.delegate = self

        let rootView = ClipboardPopupView(
            viewModel: viewModel,
            settings: settings,
            onSelectItem: { [weak self] item, plainText, copyOnly in
                self?.pasteItem(item, forcePlainText: plainText, copyOnly: copyOnly)
            },
            onOpenSettings: { [weak self] in
                self?.hide(restoreFocus: false)
                self?.onOpenSettings()
            },
            onClose: { [weak self] in
                self?.hide(restoreFocus: true)
            }
        )

        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(origin: .zero, size: panelSize)
        p.contentView = hosting
        self.panel = p
    }

    private func positionPanel(_ panel: NSPanel) {
        let mouseLocation = NSEvent.mouseLocation
        let margin: CGFloat = 12
        var origin: NSPoint
        let targetScreen: NSScreen?

        switch settings.popupPosition {
        case .rememberLast:
            if let saved = settings.savedPopupOrigin {
                let savedCenter = NSPoint(x: saved.x + panelSize.width / 2, y: saved.y + panelSize.height / 2)
                targetScreen = NSScreen.screens.first(where: { NSMouseInRect(savedCenter, $0.frame, false) })
                    ?? NSScreen.screens.first(where: { NSMouseInRect(saved, $0.frame, false) })
                    ?? NSScreen.main
                    ?? NSScreen.screens.first
                origin = saved
            } else {
                targetScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
                    ?? NSScreen.main
                    ?? NSScreen.screens.first
                if let visibleFrame = targetScreen?.visibleFrame {
                    origin = NSPoint(
                        x: visibleFrame.midX - panelSize.width / 2,
                        y: visibleFrame.midY - panelSize.height / 2
                    )
                } else {
                    return
                }
            }

        case .nearCursor:
            targetScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
                ?? NSScreen.main
                ?? NSScreen.screens.first
            guard let visibleFrame = targetScreen?.visibleFrame else { return }
            origin = NSPoint(
                x: mouseLocation.x - panelSize.width * 0.25,
                y: mouseLocation.y - panelSize.height - 16
            )
            if origin.y < visibleFrame.minY + margin {
                origin.y = mouseLocation.y + 18
            }

        case .screenCenter:
            targetScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
                ?? NSScreen.main
                ?? NSScreen.screens.first
            guard let visibleFrame = targetScreen?.visibleFrame else { return }
            origin = NSPoint(
                x: visibleFrame.midX - panelSize.width / 2,
                y: visibleFrame.midY - panelSize.height / 2
            )
        }

        guard let visibleFrame = targetScreen?.visibleFrame else { return }
        origin.x = max(visibleFrame.minX + margin, min(origin.x, visibleFrame.maxX - panelSize.width - margin))
        origin.y = max(visibleFrame.minY + margin, min(origin.y, visibleFrame.maxY - panelSize.height - margin))

        isPositioningProgrammatically = true
        panel.setFrame(NSRect(origin: origin, size: panelSize), display: true)
        isPositioningProgrammatically = false
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isVisible else { return event }
            return self.handleKeyDown(event)
        }
    }

    private func removeKeyMonitor() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        // When the encrypted vault is locked, let the passphrase SecureField handle typing and Return;
        // only Escape closes the popup.
        if store.isVaultLocked {
            if Int(event.keyCode) == kVK_Escape {
                hide(restoreFocus: true)
                return nil
            }
            return event
        }

        // While an input method (Japanese, Chinese, etc.) is composing in the search field, Return,
        // Escape and the arrows belong to the IME, not to the list.
        if let editor = panel?.firstResponder as? NSTextView, editor.hasMarkedText() {
            return event
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let keyCode = Int(event.keyCode)

        switch keyCode {
        case kVK_Escape:
            hide(restoreFocus: true)
            return nil

        case kVK_DownArrow:
            viewModel.moveSelection(delta: 1)
            return nil

        case kVK_UpArrow:
            viewModel.moveSelection(delta: -1)
            return nil

        case kVK_Return, kVK_ANSI_KeypadEnter:
            if let item = viewModel.selectedItem {
                let plainText = flags.contains(.shift)
                pasteItem(item, forcePlainText: plainText, copyOnly: false)
            }
            return nil

        case kVK_ANSI_P where flags == .command:
            if let item = viewModel.selectedItem {
                store.togglePin(id: item.id)
            }
            return nil

        // With text in the search field, ⌘⌫ keeps its normal meaning (delete to start of line).
        case kVK_Delete where flags == .command && viewModel.searchText.isEmpty,
             kVK_ForwardDelete where flags == .command && viewModel.searchText.isEmpty:
            if let item = viewModel.selectedItem {
                store.delete(id: item.id)
            }
            return nil

        default:
            break
        }

        // Quick-paste Cmd + 1 ... Cmd + 9
        if flags == .command || flags == [.command, .shift] {
            if let idx = Self.numberKeys[keyCode] {
                let items = viewModel.visibleItems
                if items.indices.contains(idx) {
                    pasteItem(items[idx], forcePlainText: flags.contains(.shift), copyOnly: false)
                    return nil
                }
            }
        }

        return event
    }

    public func windowDidMove(_ notification: Notification) {
        guard !isPositioningProgrammatically, let panel, panel.isVisible else { return }
        // Debounce UserDefaults writes while dragging so moving the popup doesn't spam cfprefsd 120x/sec.
        pendingOriginValue = panel.frame.origin
        pendingOriginSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.flushPendingOriginSave()
            }
        }
        pendingOriginSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func flushPendingOriginSave() {
        pendingOriginSave?.cancel()
        pendingOriginSave = nil
        if let origin = pendingOriginValue {
            pendingOriginValue = nil
            settings.savedPopupOrigin = origin
        }
    }

    public func windowDidResignKey(_ notification: Notification) {
        if isVisible {
            hide(restoreFocus: false)
        }
    }
}
