import SwiftUI
import AppKit

public struct VisualEffectBackground: NSViewRepresentable {
    public var material: NSVisualEffectView.Material
    public var blendingMode: NSVisualEffectView.BlendingMode

    public init(
        material: NSVisualEffectView.Material = .hudWindow,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    ) {
        self.material = material
        self.blendingMode = blendingMode
    }

    public func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    public func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

/// Transparent AppKit view that initiates native window dragging on mouseDown,
/// allowing the borderless SwiftUI NSPanel to be dragged smoothly by its header/grip.
private struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragNSView {
        DragNSView()
    }

    func updateNSView(_ nsView: DragNSView, context: Context) {}

    final class DragNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

/// Displays a cached thumbnail immediately when available, or requests off-main-thread decoding
/// on a cache miss so scrolling through large screenshots stays smooth.
private struct AsyncThumbnailView: View {
    let image: NSImage?
    let loadFailed: Bool
    let imageWidth: Int?
    let imageHeight: Int?
    let onRequestLoad: () -> Void

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 260, maxHeight: 108)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                    )
            } else if loadFailed {
                Label("Image unavailable", systemImage: "photo")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                placeholder
                    .onAppear(perform: onRequestLoad)
            }
        }
    }

    private var placeholder: some View {
        let size = placeholderSize
        return RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.primary.opacity(0.06))
            .frame(width: size.width, height: size.height)
            .overlay(
                Image(systemName: "photo")
                    .font(.system(size: 16, weight: .light))
                    .foregroundStyle(.secondary.opacity(0.5))
            )
    }

    private var placeholderSize: CGSize {
        guard let w = imageWidth, let h = imageHeight, w > 0, h > 0 else {
            return CGSize(width: 140, height: 84)
        }
        let maxW: CGFloat = 260
        let maxH: CGFloat = 108
        let scale = min(maxW / CGFloat(w), maxH / CGFloat(h), 1.0)
        return CGSize(width: max(48, CGFloat(w) * scale), height: max(36, CGFloat(h) * scale))
    }
}

public struct ClipboardPopupView: View {
    @ObservedObject public var viewModel: ClipboardPopupViewModel
    @ObservedObject public var settings: AppSettings

    public let onSelectItem: (ClipboardItem, Bool, Bool) -> Void
    public let onOpenSettings: () -> Void
    public let onClose: () -> Void

    @FocusState private var searchFocused: Bool
    @FocusState private var passphraseFocused: Bool

    public var body: some View {
        VStack(spacing: 0) {
            headerSection

            if viewModel.isVaultLocked {
                Divider().opacity(0.45)
                vaultLockedView
            } else {
                searchBar
                filterBar

                if settings.autoPaste && !viewModel.accessibilityTrusted {
                    accessibilityBanner
                }

                if let message = viewModel.statusBanner {
                    statusBannerView(message)
                }

                Divider().opacity(0.45)

                contentList

                Divider().opacity(0.45)

                footerBar
            }
        }
        .frame(width: 392, height: 520)
        .background(
            VisualEffectBackground(material: .popover, blendingMode: .behindWindow)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .task(id: viewModel.focusRequest) {
            viewModel.unlockPassphrase = ""
            viewModel.confirmingVaultReset = false
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, viewModel.isPanelVisible else { return }
            if viewModel.isVaultLocked {
                passphraseFocused = true
            } else {
                searchFocused = true
            }
        }
    }

    private var vaultLockedView: some View {
        VStack(spacing: 14) {
            Spacer()

            Image(systemName: "lock.shield.fill")
                .font(.system(size: 36, weight: .regular))
                .foregroundStyle(.tint)

            VStack(spacing: 4) {
                Text("Clipboard History is Locked")
                    .font(.system(size: 14.5, weight: .semibold))
                Text("Enter your vault passphrase to unlock and resume recording.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }

            HStack(spacing: 8) {
                SecureField("Vault passphrase", text: $viewModel.unlockPassphrase)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5))
                    .focused($passphraseFocused)
                    .onSubmit {
                        attemptUnlock()
                    }

                Button("Unlock") {
                    attemptUnlock()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(viewModel.unlockPassphrase.isEmpty)
            }
            .padding(.horizontal, 28)

            if let error = viewModel.unlockError {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 24)
            }

            Spacer()

            if viewModel.confirmingVaultReset {
                VStack(spacing: 6) {
                    Text("This permanently deletes all encrypted history and images.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button("Cancel") {
                            viewModel.confirmingVaultReset = false
                        }
                        .controlSize(.small)
                        Button("Wipe & Reset Vault", role: .destructive) {
                            viewModel.unlockPassphrase = ""
                            viewModel.confirmingVaultReset = false
                            viewModel.store.resetEncryptedVaultAndWipeAll()
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.bottom, 16)
            } else {
                Button("Forgot passphrase? Wipe & reset vault…") {
                    viewModel.confirmingVaultReset = true
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.bottom, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func attemptUnlock() {
        let entered = viewModel.unlockPassphrase
        viewModel.unlockPassphrase = ""
        if viewModel.unlockVault(passphrase: entered) {
            searchFocused = true
        } else {
            passphraseFocused = true
        }
    }

    private var headerSection: some View {
        VStack(spacing: 2) {
            // Dedicated full-width top drag grip (guaranteed native window drag target)
            ZStack {
                Color.clear
                Capsule()
                    .fill(Color.primary.opacity(0.24))
                    .frame(width: 40, height: 4)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 16)
            .overlay(WindowDragArea())

            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "clipboard.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.tint)

                    Text("Clipboard")
                        .font(.system(size: 15, weight: .semibold))

                    Text("\(viewModel.totalItemCount)")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.08), in: Capsule())

                    Spacer()
                }
                .contentShape(Rectangle())
                .overlay(WindowDragArea())

                if !viewModel.isVaultLocked && viewModel.unpinnedCount > 0 {
                    Button {
                        viewModel.store.clearUnpinned()
                    } label: {
                        Text("Clear all")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Clear all unpinned items (pinned items are kept)")
                }

                if viewModel.store.isEncryptionEnabled && !viewModel.isVaultLocked {
                    Button {
                        viewModel.store.lockVault()
                    } label: {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Lock Encrypted Vault")
                }

                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Settings")

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close (Esc)")
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("Search clipboard history…", text: $viewModel.searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($searchFocused)

            if !viewModel.searchText.isEmpty {
                Button {
                    viewModel.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    private var filterBar: some View {
        HStack(spacing: 6) {
            ForEach(ClipboardFilter.allCases) { filter in
                let isSelected = viewModel.selectedFilter == filter
                Button {
                    viewModel.selectedFilter = filter
                    viewModel.selectedIndex = 0
                } label: {
                    HStack(spacing: 4) {
                        if filter == .pinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 9))
                        }
                        Text(filter.rawValue)
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        if filter == .pinned && viewModel.pinnedCount > 0 {
                            Text("\(viewModel.pinnedCount)")
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .opacity(0.75)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        isSelected
                            ? Color.accentColor.opacity(0.18)
                            : Color.primary.opacity(0.05),
                        in: Capsule()
                    )
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 9)
    }

    private var accessibilityBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)

            Text("Grant Accessibility for instant auto-paste (copies only right now).")
                .font(.system(size: 11))
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(2)

            Spacer(minLength: 4)

            Button("Enable") {
                PasteService.requestAccessibilityPermission()
                PasteService.openAccessibilitySettings()
            }
            .font(.system(size: 11, weight: .semibold))
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12))
    }

    private func statusBannerView(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 11))
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                viewModel.statusBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12))
    }

    private var contentList: some View {
        let items = viewModel.visibleItems
        let now = viewModel.referenceDate
        return Group {
            if items.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: viewModel.searchText.isEmpty ? "clipboard" : "magnifyingglass")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(.secondary.opacity(0.6))
                    Text(emptyStateTitle)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(emptyStateSubtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 36)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 7) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                ClipboardCardRow(
                                    item: item,
                                    metrics: viewModel.displayMetrics(for: item),
                                    referenceDate: now,
                                    index: index,
                                    isSelected: index == viewModel.selectedIndex,
                                    isHovered: viewModel.hoveredID == item.id,
                                    thumbnail: item.kind == .image ? viewModel.cachedThumbnail(for: item) : nil,
                                    thumbnailUnavailable: item.kind == .image ? viewModel.isThumbnailUnavailable(for: item) : false,
                                    onRequestThumbnail: { viewModel.requestThumbnailIfNeeded(for: item) },
                                    onPaste: { onSelectItem(item, false, false) },
                                    onPastePlainText: { onSelectItem(item, true, false) },
                                    onCopyOnly: { onSelectItem(item, false, true) },
                                    onTogglePin: { viewModel.store.togglePin(id: item.id) },
                                    onDelete: { viewModel.store.delete(id: item.id) }
                                )
                                .id(item.id)
                                .onHover { hovering in
                                    viewModel.setHover(hovering: hovering, itemID: item.id, index: index)
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    }
                    .onChange(of: viewModel.selectedIndex) { _, newIdx in
                        if viewModel.selectionFromKeyboard, items.indices.contains(newIdx) {
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(items[newIdx].id, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
    }

    private var emptyStateTitle: String {
        if !viewModel.searchText.isEmpty {
            return "No matching items"
        }
        switch viewModel.selectedFilter {
        case .all: return "Nothing copied yet"
        case .pinned: return "No pinned items"
        case .text: return "No text clips yet"
        case .images: return "No copied images yet"
        }
    }

    private var emptyStateSubtitle: String {
        if !viewModel.searchText.isEmpty {
            return "Try a different search term or switch filter tabs."
        }
        if viewModel.selectedFilter == .pinned {
            return "Click the pin icon on any item (or press ⌘P) to keep it permanently."
        }
        return "Copy text, images, or files anywhere and they’ll appear here automatically."
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            hintChip("↵", "Paste")
            hintChip("⇧↵", "Plain")
            hintChip("⌘P", "Pin")
            hintChip("⌘⌫", "Delete")
            Spacer()
            Text(HotkeyFormatter.displayString(for: settings.hotkey))
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func hintChip(_ key: String, _ label: String) -> some View {
        HStack(spacing: 3) {
            Text(key)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .padding(.horizontal, 4)
                .padding(.vertical, 1.5)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }
}

private struct ClipboardCardRow: View {
    let item: ClipboardItem
    let metrics: RowDisplayMetrics
    let referenceDate: Date
    let index: Int
    let isSelected: Bool
    let isHovered: Bool
    let thumbnail: NSImage?
    let thumbnailUnavailable: Bool
    let onRequestThumbnail: () -> Void
    let onPaste: () -> Void
    let onPastePlainText: () -> Void
    let onCopyOnly: () -> Void
    let onTogglePin: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                contentBody
                Spacer(minLength: 4)
                trailingControls
            }

            metadataFooter
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    isSelected ? Color.accentColor.opacity(0.75) : Color.primary.opacity(0.08),
                    lineWidth: isSelected ? 1.5 : 1
                )
        )
        .contentShape(Rectangle())
        .onTapGesture {
            onPaste()
        }
        .contextMenu {
            Button("Paste") { onPaste() }
            if item.kind == .text {
                Button("Paste as Plain Text") { onPastePlainText() }
            }
            Button("Copy to Clipboard Only") { onCopyOnly() }
            Divider()
            Button(item.isPinned ? "Unpin" : "Pin") { onTogglePin() }
            Button("Delete", role: .destructive) { onDelete() }
        }
    }

    private var cardBackground: some View {
        Group {
            if isSelected {
                Color.accentColor.opacity(0.13)
            } else if isHovered {
                Color.primary.opacity(0.07)
            } else {
                Color.primary.opacity(0.04)
            }
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        switch item.kind {
        case .text:
            HStack(alignment: .top, spacing: 8) {
                if let rgb = metrics.hexColor {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color(red: rgb.r, green: rgb.g, blue: rgb.b))
                        .frame(width: 20, height: 20)
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.25), lineWidth: 1)
                        )
                        .padding(.top, 1)
                } else if metrics.isURL {
                    Image(systemName: "link")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tint)
                        .padding(.top, 2)
                }

                Text(metrics.previewText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .image:
            VStack(alignment: .leading, spacing: 5) {
                AsyncThumbnailView(
                    image: thumbnail,
                    loadFailed: thumbnailUnavailable,
                    imageWidth: item.imageWidth,
                    imageHeight: item.imageHeight,
                    onRequestLoad: onRequestThumbnail
                )
            }

        case .files:
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "doc.on.doc.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(metrics.previewText)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    if let first = metrics.abbreviatedFirstPath {
                        Text(first)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
        }
    }

    private var trailingControls: some View {
        HStack(spacing: 4) {
            if isHovered || isSelected {
                if item.kind == .text && item.rtfData != nil {
                    Button(action: onPastePlainText) {
                        Image(systemName: "textformat")
                            .font(.system(size: 10.5, weight: .medium))
                            .frame(width: 22, height: 22)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Paste as Plain Text (⇧↵)")
                }

                Button(action: onTogglePin) {
                    Image(systemName: item.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(item.isPinned ? Color.accentColor : Color.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(item.isPinned ? "Unpin (⌘P)" : "Pin (⌘P)")

                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Delete (⌘⌫)")
            } else {
                if item.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.accentColor)
                }
                if index < 9 {
                    Text("⌘\(index + 1)")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary.opacity(0.75))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }
        }
    }

    private var metadataFooter: some View {
        HStack(spacing: 6) {
            if let app = item.sourceAppName, !app.isEmpty {
                Text(app)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("·")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary.opacity(0.6))
            }

            Text(relativeTimeString(from: item.lastCopiedAt, relativeTo: referenceDate))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)

            Spacer()

            switch item.kind {
            case .text:
                let trailingSuffix = metrics.hasTrailingNewline ? " · ↵" : ""
                if metrics.lineCount > 1 {
                    Text("\(metrics.lineCount) lines · \(metrics.characterCount) chars\(trailingSuffix)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary.opacity(0.8))
                        .help(metrics.hasTrailingNewline ? "Contains a trailing newline" : "")
                } else {
                    Text("\(metrics.characterCount) chars\(trailingSuffix)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary.opacity(0.8))
                }
            case .image:
                if let w = item.imageWidth, let h = item.imageHeight {
                    Text("\(w) × \(h) PNG")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary.opacity(0.8))
                }
            case .files:
                let count = item.filePaths?.count ?? 0
                Text(count == 1 ? "1 file" : "\(count) files")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary.opacity(0.8))
            }
        }
    }

    private func relativeTimeString(from date: Date, relativeTo now: Date) -> String {
        let elapsed = max(0, now.timeIntervalSince(date))
        if elapsed < 10 { return "Just now" }
        if elapsed < 60 { return "\(Int(elapsed))s ago" }
        if elapsed < 3600 { return "\(Int(elapsed / 60))m ago" }
        if elapsed < 86400 { return "\(Int(elapsed / 3600))h ago" }
        return "\(Int(elapsed / 86400))d ago"
    }
}
