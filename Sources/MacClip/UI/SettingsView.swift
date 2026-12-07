import SwiftUI
import AppKit
import Carbon
import ServiceManagement

@MainActor
public final class SettingsViewModel: ObservableObject {
    @Published public var isRecordingHotkey = false
    @Published public var accessibilityTrusted = PasteService.isAccessibilityTrusted()
    @Published public var launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
    @Published public var launchAtLoginError: String?
    @Published public var hotkeyError: String?

    private var keyMonitor: Any?

    public init() {}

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
    /// Registers the shortcut and saves it on success; returns false if the system refused it.
    public let onHotkeyChanged: (HotkeyConfig) -> Bool

    public init(
        settings: AppSettings,
        store: ClipboardStore,
        uiState: SettingsViewModel,
        onHotkeyChanged: @escaping (HotkeyConfig) -> Bool
    ) {
        self.settings = settings
        self.store = store
        self.uiState = uiState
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
                    Button("Clear Everything", role: .destructive) {
                        store.clearAllIncludingPinned()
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
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 500)
        .onAppear {
            uiState.refreshStatus()
        }
        .onDisappear {
            uiState.stopRecording()
        }
    }
}
