import AppKit

/// Fork (franklintra/OpenYoink): Sparkle is removed. Upstream's updater would
/// replace this build with an upstream release, and it was the app's only
/// background network traffic. This stub keeps the settings and menu code
/// compiling; it never checks or downloads anything.
@MainActor
@Observable
final class UpdateController: NSObject {

    static let manualDownloadURL = URL(
        string: "https://github.com/franklintra/OpenYoink/tree/franklin"
    )!

    enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case error(String)
    }

    private(set) var status: Status = .idle

    init(settings: SettingsStore) {
        super.init()
    }

    var canCheckForUpdates: Bool { false }

    func start() {}

    func applySettings() {}

    /// The fork is built from source; there is nothing to check.
    func checkForUpdates() {
        status = .upToDate
    }

    func openManualDownloadPage() {
        NSWorkspace.shared.open(Self.manualDownloadURL)
    }
}
