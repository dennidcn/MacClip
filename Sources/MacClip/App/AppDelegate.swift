import AppKit
import SwiftUI

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private let settings = AppSettings.shared
    private lazy var store = ClipboardStore(settings: settings)
    private lazy var monitor = ClipboardMonitor(store: store, settings: settings)
    private lazy var pasteService = PasteService(store: store, monitor: monitor, settings: settings)
    private var popupController: ClipboardPopupController?
    private var settingsWindow: NSWindow?
    private let settingsViewModel = SettingsViewModel()
    private var expirationTimer: Timer?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenuBar()
        setupPopupController()
        // Older versions allowed shortcuts that block typing or system commands; reset those.
        if settings.hotkey.validationMessage != nil {
            settings.hotkey = .defaultClipboard
        }
        registerGlobalHotkey(settings.hotkey)
        monitor.start()
        startExpirationTimer()
    }

    public func applicationWillTerminate(_ notification: Notification) {
        expirationTimer?.invalidate()
        expirationTimer = nil
        monitor.stop()
        GlobalHotkeyManager.shared.unregister()
        // Drop expired items before quitting so they don't sit on disk until the next launch.
        store.pruneExpired()
        store.flush()
    }

    private func startExpirationTimer() {
        expirationTimer?.invalidate()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.store.pruneExpired()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        expirationTimer = timer
    }

    private func setupPopupController() {
        popupController = ClipboardPopupController(
            store: store,
            pasteService: pasteService,
            settings: settings,
            onOpenSettings: { [weak self] in
                self?.openSettings()
            }
        )
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let icon = NSImage(systemSymbolName: "clipboard", accessibilityDescription: "Clipboard History")
            icon?.isTemplate = true
            button.image = icon
            button.toolTip = "Clipboard History (\(HotkeyFormatter.displayString(for: settings.hotkey)))"
        }

        let menu = NSMenu()
        let openItem = NSMenuItem(
            title: "Open Clipboard History (\(HotkeyFormatter.displayString(for: settings.hotkey)))",
            action: #selector(togglePopup),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        menu.addItem(NSMenuItem.separator())

        let clearItem = NSMenuItem(
            title: "Clear Unpinned History",
            action: #selector(clearUnpinnedHistory),
            keyEquivalent: ""
        )
        clearItem.target = self
        menu.addItem(clearItem)

        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(
            title: "Quit Clipboard History",
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    private func refreshMenuShortcutLabel(registered: Bool) {
        let shortcutText = HotkeyFormatter.displayString(for: settings.hotkey)
        let label = registered ? shortcutText : "\(shortcutText) unavailable — change it in Settings"
        statusItem?.button?.toolTip = "Clipboard History (\(label))"
        if let firstItem = statusItem?.menu?.items.first {
            firstItem.title = "Open Clipboard History (\(label))"
        }
    }

    @discardableResult
    private func registerGlobalHotkey(_ config: HotkeyConfig) -> Bool {
        let ok = GlobalHotkeyManager.shared.register(config: config) { [weak self] in
            self?.popupController?.toggle()
        }
        refreshMenuShortcutLabel(registered: ok)
        return ok
    }

    /// Tries `config`; saves it only if the system accepted it, otherwise restores the previous shortcut.
    private func changeGlobalHotkey(to config: HotkeyConfig) -> Bool {
        let previous = settings.hotkey
        if registerGlobalHotkey(config) {
            settings.hotkey = config
            refreshMenuShortcutLabel(registered: true)
            return true
        }
        registerGlobalHotkey(previous)
        return false
    }

    @objc private func togglePopup() {
        popupController?.toggle()
    }

    @objc private func clearUnpinnedHistory() {
        store.clearUnpinned()
    }

    @objc public func openSettings() {
        settingsViewModel.refreshStatus()
        if let window = settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let view = SettingsView(
            settings: settings,
            store: store,
            uiState: settingsViewModel,
            onHotkeyChanged: { [weak self] newConfig in
                self?.changeGlobalHotkey(to: newConfig) ?? false
            }
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 470),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Clipboard History Settings"
        window.isReleasedWhenClosed = false
        window.center()
        window.contentView = NSHostingView(rootView: view)
        self.settingsWindow = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
