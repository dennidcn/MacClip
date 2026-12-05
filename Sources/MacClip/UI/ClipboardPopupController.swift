import AppKit
import SwiftUI
import Carbon
import Combine

@MainActor
public final class ClipboardPopupViewModel: ObservableObject {
    @Published public var searchText: String = "" {
        didSet { clampSelection() }
    }
    @Published public var selectedFilter: ClipboardFilter = .all {
        didSet { clampSelection() }
    }
    @Published public var selectedIndex: Int = 0
    @Published public var hoveredID: UUID?
    @Published public var accessibilityTrusted: Bool = PasteService.isAccessibilityTrusted()
    @Published public var statusBanner: String?
    /// Bumped on every open so the view can re-focus the search field (onAppear only fires once
    /// because the panel is reused).
    @Published public var focusRequest = 0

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
    private var cancellables = Set<AnyCancellable>()

    public init(store: ClipboardStore) {
        self.store = store
        store.$items
            .sink { [weak self] _ in
                self?.clampSelection()
            }
            .store(in: &cancellables)
    }

    public var visibleItems: [ClipboardItem] {
        store.filteredItems(filter: selectedFilter, query: searchText)
    }

    public var selectedItem: ClipboardItem? {
        let list = visibleItems
        guard list.indices.contains(selectedIndex) else { return nil }
        return list[selectedIndex]
    }

    public func resetForOpen() {
        searchText = ""
        selectedFilter = .all
        selectedIndex = 0
        statusBanner = nil
        accessibilityTrusted = PasteService.isAccessibilityTrusted()
        focusRequest += 1
    }

    public func refreshAccessibilityStatus() {
        accessibilityTrusted = PasteService.isAccessibilityTrusted()
    }

    public func moveSelection(delta: Int) {
        let count = visibleItems.count
        guard count > 0 else {
            selectedIndex = 0
            return
        }
        selectionFromKeyboard = true
        lastKeyboardMove = Date()
        selectedIndex = max(0, min(count - 1, selectedIndex + delta))
    }

    public func clampSelection() {
        let count = visibleItems.count
        if count == 0 {
            selectedIndex = 0
        } else if selectedIndex >= count {
            selectedIndex = count - 1
        }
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

    private let panelSize = NSSize(width: 392, height: 520)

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
        // Only remember a target when another app is in front. If our own Settings window is in front,
        // there's no app to paste into, and a remembered app from an earlier session would be stale.
        let frontApp = NSWorkspace.shared.frontmostApplication
        if frontApp?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = frontApp
        } else {
            previousApp = nil
        }

        store.pruneExpired()
        viewModel.resetForOpen()
        ensurePanel()

        guard let panel else { return }
        positionPanel(panel)
        installKeyMonitor()

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    public func hide(restoreFocus: Bool) {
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
        case .pasted, .copiedOnly:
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
            let numberKeys: [Int: Int] = [
                kVK_ANSI_1: 0, kVK_ANSI_2: 1, kVK_ANSI_3: 2,
                kVK_ANSI_4: 3, kVK_ANSI_5: 4, kVK_ANSI_6: 5,
                kVK_ANSI_7: 6, kVK_ANSI_8: 7, kVK_ANSI_9: 8
            ]
            if let idx = numberKeys[keyCode] {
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
        settings.savedPopupOrigin = panel.frame.origin
    }

    public func windowDidResignKey(_ notification: Notification) {
        if isVisible {
            hide(restoreFocus: false)
        }
    }
}
