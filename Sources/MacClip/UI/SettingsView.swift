import SwiftUI
import AppKit
import Carbon
import ServiceManagement
import UniformTypeIdentifiers

@MainActor
public final class SettingsViewModel: ObservableObject {
    public enum VaultSheetMode: Int, Identifiable, Sendable {
        case enable = 1
        case unlock = 2
        case disable = 3

        public var id: Int { rawValue }
    }

    @Published public var isRecordingHotkey = false
    @Published public var accessibilityTrusted = PasteService.isAccessibilityTrusted()
    @Published public var launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
    @Published public var launchAtLoginError: String?
    @Published public var hotkeyError: String?
    @Published public var vaultSheet: VaultSheetMode?
    @Published public var vaultPassphrase: String = ""
    @Published public var vaultPassphraseConfirm: String = ""
    @Published public var vaultSheetError: String?
    @Published public var customBundleIDInput: String = ""

    private var keyMonitor: Any?

    public init() {}

    public func clearVaultSheetFields() {
        vaultPassphrase = ""
        vaultPassphraseConfirm = ""
        vaultSheetError = nil
    }

    public func refreshStatus() {
        accessibilityTrusted = PasteService.isAccessibilityTrusted()
        refreshLaunchAtLoginStatus()
    }

    private func refreshLaunchAtLoginStatus() {
        let status = SMAppService.mainApp.status
        launchAtLoginEnabled = (status == .enabled)
        if status == .requiresApproval {
            launchAtLoginError = "Approve Clipboard History in System Settings → General → Login Items."
        }
    }

    /// Validates and applies a shortcut. `apply` registers it and returns false if the system refused it
    /// (usually because another app already owns that combination).
    public func applyHotkey(_ config: HotkeyConfig, apply: (HotkeyConfig) -> Bool) {
        if let message = config.validationMessage {
            hotkeyError = message
            return
        }
        if apply(config) {
            hotkeyError = nil
        } else {
            hotkeyError = "\(HotkeyFormatter.displayString(for: config)) is already in use by another app. Your previous shortcut was kept."
        }
    }

    public func toggleRecording(onCommit: @escaping (HotkeyConfig) -> Bool) {
        if isRecordingHotkey {
            stopRecording()
        } else {
            startRecording(onCommit: onCommit)
        }
    }

    public func startRecording(onCommit: @escaping (HotkeyConfig) -> Bool) {
        stopRecording()
        hotkeyError = nil
        isRecordingHotkey = true
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if Int(event.keyCode) == kVK_Escape {
                self.stopRecording()
                return nil
            }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let carbonMods = HotkeyFormatter.carbonModifiers(from: flags)
            guard carbonMods != 0 else { return nil }

            let newConfig = HotkeyConfig(keyCode: UInt32(event.keyCode), modifiers: carbonMods)
            self.stopRecording()
            self.applyHotkey(newConfig, apply: onCommit)
            return nil
        }
    }

    public func stopRecording() {
        isRecordingHotkey = false
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    public func updateLaunchAtLogin(enabled: Bool) {
        launchAtLoginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLoginError = "Move Clipboard History.app into /Applications to enable Launch at Login."
        }
        // Reflect the real state without triggering another register/unregister (the toggle uses a
        // custom binding, so assigning here has no side effects).
        let status = SMAppService.mainApp.status
        launchAtLoginEnabled = (status == .enabled)
        if status == .requiresApproval {
            launchAtLoginError = "Approve Clipboard History in System Settings → General → Login Items."
        }
    }
}

public struct SettingsView: View {
    @ObservedObject public var settings: AppSettings
    @ObservedObject public var store: ClipboardStore
    @ObservedObject public var uiState: SettingsViewModel
    @ObservedObject public var updater: UpdaterManager
    /// Registers the shortcut and saves it on success; returns false if the system refused it.
    public let onHotkeyChanged: (HotkeyConfig) -> Bool

    public init(
        settings: AppSettings,
        store: ClipboardStore,
        uiState: SettingsViewModel,
        updater: UpdaterManager,
        onHotkeyChanged: @escaping (HotkeyConfig) -> Bool
    ) {
        self.settings = settings
        self.store = store
        self.uiState = uiState
        self.updater = updater
        self.onHotkeyChanged = onHotkeyChanged
    }

    public var body: some View {
        Form {
            Section("Global Shortcut") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Open Clipboard History")
                        Text("Windows-style: swap Control & Command in Keyboard settings, then choose ⌃V to press physical ⌘V like Win + V.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        uiState.toggleRecording(onCommit: onHotkeyChanged)
                    } label: {
                        Text(uiState.isRecordingHotkey ? "Press shortcut…" : HotkeyFormatter.displayString(for: settings.hotkey))
                            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                            .frame(minWidth: 108)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                uiState.isRecordingHotkey ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(uiState.isRecordingHotkey ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)

                    Menu("Presets") {
                        Button("Default (\(HotkeyFormatter.displayString(for: .defaultClipboard)))") {
                            uiState.stopRecording()
                            uiState.applyHotkey(.defaultClipboard, apply: onHotkeyChanged)
                        }
                        Button("Windows-style (\(HotkeyFormatter.displayString(for: .windowsStyle)))") {
                            uiState.stopRecording()
                            uiState.applyHotkey(.windowsStyle, apply: onHotkeyChanged)
                        }
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
                if let error = uiState.hotkeyError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("Pasting & Behavior") {
                Toggle("Auto-paste directly into the active app", isOn: $settings.autoPaste)
                Toggle("Don't auto-paste multi-line text into terminals", isOn: $settings.protectTerminalAutoPaste)
                Toggle("Paste as plain text by default (strip formatting)", isOn: $settings.plainTextByDefault)

                Picker("Popup position", selection: $settings.popupPosition) {
                    ForEach(PopupPosition.allCases) { pos in
                        Text(pos.rawValue).tag(pos)
                    }
                }

                HStack {
                    Label(
                        uiState.accessibilityTrusted ? "Accessibility permission granted" : "Accessibility permission required for auto-paste",
                        systemImage: uiState.accessibilityTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(uiState.accessibilityTrusted ? .green : .orange)
                    .font(.callout)

                    Spacer()

                    if !uiState.accessibilityTrusted {
                        Button("Grant Access") {
                            PasteService.requestAccessibilityPermission()
                            PasteService.openAccessibilitySettings()
                        }
                    }

                    Button("Refresh") {
                        uiState.refreshStatus()
                    }
                    .controlSize(.small)
                }
            }

            Section("History & Privacy") {
                Picker("Auto-wipe unpinned items after", selection: $settings.retentionDuration) {
                    ForEach(RetentionDuration.allCases) { duration in
                        Text(duration.label).tag(duration)
                    }
                }
                .onChange(of: settings.retentionDuration) { _, _ in
                    store.pruneExpired()
                }

                Picker("Maximum unpinned items", selection: $settings.maxHistoryCount) {
                    Text("50 items").tag(50)
                    Text("100 items").tag(100)
                    Text("200 items").tag(200)
                    Text("500 items").tag(500)
                }
                .onChange(of: settings.maxHistoryCount) { _, _ in
                    store.trimToLimit()
                    store.save()
                }

                Toggle("Keep unpinned history in memory only (never write to disk)", isOn: $settings.memoryOnlyUnpinned)
                    .onChange(of: settings.memoryOnlyUnpinned) { _, _ in
                        store.applyMemoryOnlyPolicy()
                    }
                Toggle("Ignore password managers & concealed copies", isOn: $settings.ignoreConcealed)
                Toggle("Hide popup from screen sharing & screenshots", isOn: $settings.hideFromScreenCapture)

                HStack {
                    Text("Stored items: \(store.items.count) (\(store.pinnedCount) pinned)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear Unpinned") {
                        store.clearUnpinned()
                    }
                    .disabled(store.isVaultLocked)
                    Button("Clear Everything", role: .destructive) {
                        store.clearAllIncludingPinned()
                    }
                    .disabled(store.isVaultLocked)
                }
            }

            Section("Encrypted Vault (AES-256-GCM)") {
                HStack {
                    Label(
                        vaultStatusText,
                        systemImage: store.isEncryptionEnabled
                            ? (store.isVaultLocked ? "lock.fill" : "lock.open.fill")
                            : "lock.slash"
                    )
                    .foregroundStyle(
                        store.isEncryptionEnabled
                            ? (store.isVaultLocked ? .orange : .green)
                            : .secondary
                    )
                    .font(.callout)

                    Spacer()

                    if !store.isEncryptionEnabled {
                        Button("Enable Encryption…") {
                            openVaultSheet(.enable)
                        }
                    } else {
                        if store.isVaultLocked {
                            Button("Unlock…") {
                                openVaultSheet(.unlock)
                            }
                        } else {
                            Button("Lock Now") {
                                store.lockVault()
                            }
                        }
                        Button("Disable…", role: .destructive) {
                            openVaultSheet(.disable)
                        }
                    }
                }

                if store.isEncryptionEnabled {
                    Toggle("Auto-lock vault when Mac sleeps", isOn: $settings.autoLockOnSleep)
                } else {
                    Text("Encrypts history.json and saved images on disk with a passphrase derived via PBKDF2-HMAC-SHA256.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Excluded Apps") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Built-in exclusions cover major password managers when concealed-copy protection is on. Add any extra apps below to never record from them.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        TextField("Bundle ID (e.g. com.example.app)", text: $uiState.customBundleIDInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12))
                            .onSubmit { addCustomBundleID() }

                        Button("Add") {
                            addCustomBundleID()
                        }
                        .disabled(uiState.customBundleIDInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button("Choose App…") {
                            chooseAppToExclude()
                        }
                    }

                    if !settings.ignoredBundleIDs.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(settings.ignoredBundleIDs, id: \.self) { bid in
                                HStack {
                                    Text(displayName(forBundleID: bid))
                                        .font(.system(size: 12, weight: .medium))
                                    Text(bid)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button {
                                        settings.ignoredBundleIDs.removeAll { $0 == bid }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Remove \(bid)")
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }
            }

            Section("Startup") {
                // Custom binding: only a user click registers/unregisters. Refreshing the displayed
                // status must never change the login item as a side effect.
                Toggle("Launch Clipboard History at login", isOn: Binding(
                    get: { uiState.launchAtLoginEnabled },
                    set: { uiState.updateLaunchAtLogin(enabled: $0) }
                ))
                if let error = uiState.launchAtLoginError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("Updates") {
                if updater.isAvailable {
                    Toggle("Automatically check for updates", isOn: Binding(
                        get: { updater.automaticallyChecksForUpdates },
                        set: { updater.automaticallyChecksForUpdates = $0 }
                    ))
                }

                LabeledContent("Clipboard History \(appVersion)") {
                    Button("Check for Updates…") {
                        updater.checkForUpdates()
                    }
                    .controlSize(.small)
                    .disabled(updater.isAvailable && !updater.canCheckForUpdates)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 580)
        .onAppear {
            uiState.refreshStatus()
        }
        .onDisappear {
            uiState.stopRecording()
        }
        .sheet(item: $uiState.vaultSheet, onDismiss: uiState.clearVaultSheetFields) { mode in
            vaultSheetContent(for: mode)
        }
    }

    private var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.2.0"
    }

    private var vaultStatusText: String {
        if !store.isEncryptionEnabled {
            return "Encryption off (plaintext 0600 files)"
        }
        return store.isVaultLocked ? "Vault locked" : "Encrypted & unlocked"
    }

    private func openVaultSheet(_ mode: SettingsViewModel.VaultSheetMode) {
        uiState.clearVaultSheetFields()
        uiState.vaultSheet = mode
    }

    private func vaultSheetContent(for mode: SettingsViewModel.VaultSheetMode) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(vaultSheetTitle(for: mode))
                .font(.headline)

            Text(vaultSheetSubtitle(for: mode))
                .font(.callout)
                .foregroundStyle(.secondary)

            SecureField(
                mode == .enable ? "New passphrase (min \(VaultCrypto.minPassphraseLength) chars)" : "Current passphrase",
                text: $uiState.vaultPassphrase
            )
            .textFieldStyle(.roundedBorder)

            if mode == .enable {
                SecureField("Confirm passphrase", text: $uiState.vaultPassphraseConfirm)
                    .textFieldStyle(.roundedBorder)
            }

            if let error = uiState.vaultSheetError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    uiState.vaultSheet = nil
                }
                .keyboardShortcut(.cancelAction)

                Button(vaultSheetActionTitle(for: mode)) {
                    submitVaultSheet(mode: mode)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(uiState.vaultPassphrase.isEmpty || (mode == .enable && uiState.vaultPassphraseConfirm.isEmpty))
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func vaultSheetTitle(for mode: SettingsViewModel.VaultSheetMode) -> String {
        switch mode {
        case .enable: return "Enable Encrypted Vault"
        case .unlock: return "Unlock Encrypted Vault"
        case .disable: return "Disable Encrypted Vault"
        }
    }

    private func vaultSheetSubtitle(for mode: SettingsViewModel.VaultSheetMode) -> String {
        switch mode {
        case .enable:
            return "Choose a passphrase to encrypt your saved clipboard history and images with AES-256-GCM. If forgotten, you will need to wipe history."
        case .unlock:
            return "Enter your passphrase to decrypt your clipboard history for this session."
        case .disable:
            return "Enter your current passphrase to decrypt saved history back to plaintext files."
        }
    }

    private func vaultSheetActionTitle(for mode: SettingsViewModel.VaultSheetMode) -> String {
        switch mode {
        case .enable: return "Enable Encryption"
        case .unlock: return "Unlock"
        case .disable: return "Disable Encryption"
        }
    }

    private func submitVaultSheet(mode: SettingsViewModel.VaultSheetMode) {
        let entered = uiState.vaultPassphrase
        let confirm = uiState.vaultPassphraseConfirm
        uiState.vaultSheetError = nil

        switch mode {
        case .enable:
            guard entered.count >= VaultCrypto.minPassphraseLength else {
                uiState.vaultSheetError = "Passphrase must be at least \(VaultCrypto.minPassphraseLength) characters."
                return
            }
            guard entered == confirm else {
                uiState.vaultSheetError = "Passphrases do not match."
                return
            }
            do {
                try store.enableEncryption(passphrase: entered)
                uiState.vaultSheet = nil
            } catch {
                uiState.vaultSheetError = "Failed to enable encryption. Please try again."
            }

        case .unlock:
            do {
                try store.unlockVault(passphrase: entered)
                uiState.vaultSheet = nil
            } catch VaultError.wrongPassphrase {
                uiState.vaultSheetError = "Incorrect passphrase."
            } catch {
                uiState.vaultSheetError = "Unable to unlock vault."
            }

        case .disable:
            do {
                try store.disableEncryption(passphrase: entered)
                uiState.vaultSheet = nil
            } catch VaultError.wrongPassphrase {
                uiState.vaultSheetError = "Incorrect passphrase."
            } catch {
                uiState.vaultSheetError = "Unable to disable encryption."
            }
        }
    }

    private func addCustomBundleID() {
        let trimmed = uiState.customBundleIDInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !settings.ignoredBundleIDs.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            settings.ignoredBundleIDs.append(trimmed)
        }
        uiState.customBundleIDInput = ""
    }

    private func chooseAppToExclude() {
        let panel = NSOpenPanel()
        panel.title = "Choose an Application to Exclude"
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url, let bid = Bundle(url: url)?.bundleIdentifier {
            if !settings.ignoredBundleIDs.contains(where: { $0.caseInsensitiveCompare(bid) == .orderedSame }) {
                settings.ignoredBundleIDs.append(bid)
            }
        }
    }

    private func displayName(forBundleID bundleID: String) -> String {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return appURL.deletingPathExtension().lastPathComponent
        }
        return "App"
    }
}
