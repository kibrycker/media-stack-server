import Foundation
import Sparkle

/// Владеет стандартным апдейтером Sparkle.
///
/// Sparkle читает `SUFeedURL` и `SUPublicEDKey` из Info.plist. Release-сборки
/// передают их через `MS_APPCAST_URL` и `MS_UPDATE_PUBLIC_KEY`; локальные сборки
/// оставляют их пустыми, и в этом случае апдейтер никогда не запускается, поэтому
/// предупреждение о неверной конфигурации не появляется.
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

    /// Истинно, когда в бандле присутствуют подписанный appcast и открытый ключ.
    var isAvailable: Bool { controller != nil }

    /// Показывает стандартный интерфейс Sparkle. Установка начинается только после
    /// того, как пользователь подтвердит обновление там.
    func checkForUpdates() {
        controller?.updater.checkForUpdates()
    }
}
