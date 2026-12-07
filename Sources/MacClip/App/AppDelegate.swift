import AppKit
import SwiftUI

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var lockMenuItem: NSMenuItem?
    private let settings = AppSettings.shared
    private lazy var store = ClipboardStore(settings: settings)
    private lazy var monitor = ClipboardMonitor(store: store, settings: settings)
    private lazy var pasteService = PasteService(store: store, monitor: monitor, settings: settings)
    private lazy var updater = UpdaterManager()
    private var popupController: ClipboardPopupController?
    private var settingsWindow: NSWindow?
    private var settingsWindowObservers: [NSObjectProtocol] = []
    private let settingsViewModel = SettingsViewModel()
    private var expirationTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenuBar()
        setupPopupController()
        _ = updater
        // Older versions allowed shortcuts that block typing or system commands; reset those.
        if settings.hotkey.validationMessage != nil {
            settings.hotkey = .defaultClipboard
        }
        registerGlobalHotkey(settings.hotkey)
        monitor.start()
        startExpirationTimer()
        observeSystemWake()
    }

    public func applicationWillTerminate(_ notification: Notification) {
        expirationTimer?.invalidate()
        expirationTimer = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
        for observer in settingsWindowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        settingsWindowObservers.removeAll()
        settingsViewModel.stopRecording()
        pasteService.cancelPendingPaste()
        monitor.stop()
        GlobalHotkeyManager.shared.unregister()
        // Drop expired items before quitting so they don't sit on disk until the next launch.
        store.pruneExpired()
        store.flush()
    }

    private func startExpirationTimer() {
        expirationTimer?.invalidate()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.store.pruneExpired()
            }
        }
        // Coalesce wakeups with other system timers to minimize idle energy impact.
        timer.tolerance = 5.0
        RunLoop.main.add(timer, forMode: .common)
        expirationTimer = timer
    }

    private func observeSystemWake() {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.store.pruneExpired()
            }
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.settings.autoLockOnSleep, self.store.isEncryptionEnabled, !self.store.isVaultLocked else {
                    return
                }
                self.popupController?.hide(restoreFocus: false)
                self.store.lockVault()
            }
        }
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
        menu.delegate = self
        let openItem = NSMenuItem(
            title: "Open Clipboard History (\(HotkeyFormatter.displayString(for: settings.hotkey)))",
            action: #selector(togglePopup),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        let lockItem = NSMenuItem(
            title: "Lock Encrypted Vault",
            action: #selector(toggleVaultLock),
            keyEquivalent: ""
        )
        lockItem.target = self
        lockItem.isHidden = !store.isEncryptionEnabled
        menu.addItem(lockItem)
        self.lockMenuItem = lockItem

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

        let updateItem = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(checkForUpdates),
            keyEquivalent: ""
        )
        updateItem.target = self
        menu.addItem(updateItem)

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
    private func registerGlobalHotkey(_ config: HotkeyConfig, updateLabel: Bool = true) -> Bool {
        let ok = GlobalHotkeyManager.shared.register(config: config) { [weak self] in
            self?.popupController?.toggle()
        }
        if updateLabel {
            refreshMenuShortcutLabel(registered: ok)
        }
        return ok
    }

    /// Tries `config`; saves it only if the system accepted it, otherwise restores the previous shortcut.
    private func changeGlobalHotkey(to config: HotkeyConfig) -> Bool {
        let previous = settings.hotkey
        if registerGlobalHotkey(config, updateLabel: false) {
            settings.hotkey = config
            refreshMenuShortcutLabel(registered: true)
            return true
        }
        registerGlobalHotkey(previous, updateLabel: true)
        return false
    }

    public func menuWillOpen(_ menu: NSMenu) {
        if let lockMenuItem {
            lockMenuItem.isHidden = !store.isEncryptionEnabled
            lockMenuItem.title = store.isVaultLocked ? "Unlock Encrypted Vault…" : "Lock Encrypted Vault"
        }
    }

    @objc private func toggleVaultLock() {
        guard store.isEncryptionEnabled else { return }
        if store.isVaultLocked {
            popupController?.show()
        } else {
            popupController?.hide(restoreFocus: false)
            store.lockVault()
        }
    }

    @objc private func togglePopup() {
        popupController?.toggle()
    }

    @objc private func clearUnpinnedHistory() {
        store.clearUnpinned()
    }

    @objc private func checkForUpdates() {
        popupController?.hide(restoreFocus: false)
        updater.checkForUpdates()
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
            updater: updater,
            onHotkeyChanged: { [weak self] newConfig in
                self?.changeGlobalHotkey(to: newConfig) ?? false
            }
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 580),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Clipboard History Settings"
        window.isReleasedWhenClosed = false
        window.center()
        window.contentView = NSHostingView(rootView: view)
        self.settingsWindow = window

        // Ensure hotkey recording is always cancelled if the Settings window is closed or loses focus
        // (SwiftUI's onDisappear does not reliably fire for reusable NSWindows with isReleasedWhenClosed = false).
        let center = NotificationCenter.default
        let stopHandler: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.settingsViewModel.stopRecording()
            }
        }
        settingsWindowObservers = [
            center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main, using: stopHandler),
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main, using: stopHandler)
        ]

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
