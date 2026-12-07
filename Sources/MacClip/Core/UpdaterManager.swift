import AppKit
import Combine
import Sparkle

/// Wraps Sparkle 2's `SPUStandardUpdaterController` for EdDSA-signed GitHub Releases updates.
@MainActor
public final class UpdaterManager: NSObject, ObservableObject {
    private var updaterController: SPUStandardUpdaterController?
    private var canCheckCancellable: AnyCancellable?

    @Published public private(set) var canCheckForUpdates = false

    public var isAvailable: Bool { updaterController != nil }

    public static func hasValidConfiguration(bundleURL: URL, infoDictionary: [String: Any]?) -> Bool {
        guard bundleURL.pathExtension == "app" else { return false }
        let feedURLString = (infoDictionary?["SUFeedURL"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let publicKey = (infoDictionary?["SUPublicEDKey"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let url = URL(string: feedURLString),
              url.scheme?.lowercased() == "https",
              url.host != nil else {
            return false
        }
        return !publicKey.isEmpty && !publicKey.hasPrefix("__")
    }

    public init(bundle: Bundle = .main) {
        super.init()
        // Sparkle requires running from a properly configured .app bundle with SUFeedURL and SUPublicEDKey.
        if Self.hasValidConfiguration(bundleURL: bundle.bundleURL, infoDictionary: bundle.infoDictionary) {
            let controller = SPUStandardUpdaterController(
                startingUpdater: true,
                updaterDelegate: nil,
                userDriverDelegate: nil
            )
            self.updaterController = controller
            self.canCheckForUpdates = controller.updater.canCheckForUpdates
            self.canCheckCancellable = controller.updater
                .publisher(for: \.canCheckForUpdates)
                .receive(on: RunLoop.main)
                .sink { [weak self] canCheck in
                    self?.canCheckForUpdates = canCheck
                }
        }
    }

    public func checkForUpdates() {
        if let updaterController {
            NSApp.activate(ignoringOtherApps: true)
            updaterController.checkForUpdates(nil)
        } else {
            let alert = NSAlert()
            alert.messageText = "Updates Not Available in Dev Build"
            alert.informativeText = "Automatic updates work in packaged Clipboard History.app releases from GitHub."
            alert.alertStyle = .informational
            alert.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    public var automaticallyChecksForUpdates: Bool {
        get { updaterController?.updater.automaticallyChecksForUpdates ?? true }
        set {
            objectWillChange.send()
            updaterController?.updater.automaticallyChecksForUpdates = newValue
        }
    }
}
