import Foundation
import Sparkle

/// Owns Sparkle's standard updater.
///
/// Sparkle reads `SUFeedURL` and `SUPublicEDKey` from Info.plist. Release builds
/// pass them through `MS_APPCAST_URL` and `MS_UPDATE_PUBLIC_KEY`; local builds
/// leave them empty, and in that case the updater is never started, so no
/// misconfiguration alert appears.
@MainActor
final class AppUpdater {
    static let shared = AppUpdater()

    private var controller: SPUStandardUpdaterController?

    private init() {
        let info = Bundle.main.infoDictionary ?? [:]
        let feed = (info["SUFeedURL"] as? String) ?? ""
        let key = (info["SUPublicEDKey"] as? String) ?? ""
        guard !feed.isEmpty, !key.isEmpty else { return }
        controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
    }

    /// True when a signed feed and public key are present in the bundle.
    var isAvailable: Bool { controller != nil }

    /// Shows Sparkle's standard UI. Installation only starts after the user
    /// confirms the update there.
    func checkForUpdates() {
        controller?.updater.checkForUpdates()
    }
}
