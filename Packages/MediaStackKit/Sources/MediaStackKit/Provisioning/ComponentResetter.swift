import Foundation

/// Та часть сброса данных, что работает с ledger: забывание прогресса
/// провижининга.
///
/// Объявлено как протокол, чтобы `ComponentResetter` можно было тестировать
/// без сборки настоящего движка, и как `async`, потому что единственная
/// реализация — актор `ProvisioningEngine`.
protocol ProvisioningResetting: Sendable {
    func reset(_ id: ComponentID) async
    func resetSteps(_ stepIDs: Set<String>, for id: ComponentID) async
}

extension ProvisioningEngine: ProvisioningResetting {}

enum ComponentResetError: Error, Equatable, Sendable, LocalizedError {
    case notStopped(id: String)
    case pathOutsideComponent(id: String, path: String)
    case removalFailed(path: String, reason: String)
    case recreationFailed(path: String, reason: String)

    var errorDescription: String? {
        switch self {
        case let .notStopped(id):
            return MSLocalization.text(
                "Чтобы сбросить данные, сначала остановите компонент «\(id)».",
                "Stop component “\(id)” before resetting its data."
            )
        case let .pathOutsideComponent(id, path):
            return MSLocalization.text(
                "Каталог компонента \(id) находится вне ожидаемого места: \(path)",
                "The component directory \(id) is outside the expected location: \(path)"
            )
        case let .removalFailed(path, reason):
            return MSLocalization.text(
                "Не удалось удалить \(path): \(reason)",
                "Failed to delete \(path): \(reason)"
            )
        case let .recreationFailed(path, reason):
            return MSLocalization.text(
                "Не удалось пересоздать каталог: \(path) (\(reason))",
                "Failed to recreate the directory: \(path) (\(reason))"
            )
        }
    }
}

/// Удаляет собственные данные компонента, чтобы следующий запуск провижинил
/// его заново (proposal.md).
///
/// Порядок — это свойство безопасности (design.md, решение 2): сначала
/// секреты, затем ledger провижининга — включая шаги соседей, настроенных
/// из данных этого компонента, — затем каталоги, которые пересоздаются
/// пустыми, чтобы следующий запуск никогда не падал из-за отсутствующего
/// каталога. Если падает ранний шаг, не теряется ничего, что провижининг не
/// может воссоздать; если падает поздний шаг, ledger уже указывает на
/// полное перепровижинивание.
///
/// Вызывающий должен убедиться, что компонент остановлен; рантайм повторно
/// проверяет состояние непосредственно перед вызовом. Медиатеки и загрузки
/// никогда не находятся под `components/<id>/` и не затрагиваются.
struct ComponentResetter: Sendable {
    /// Шаги *других* компонентов, настроенных из данных этого компонента
    /// (design.md, решение 4). Сброс компонента забывает только эти шаги
    /// через `resetSteps` — никогда не каскадный сброс соседа.
    static let dependentSteps: [ComponentID: [(component: ComponentID, steps: Set<String>)]] = [
        ComponentID("jellyfin"): [(ComponentID("seerr"), ["seerr.jellyfin"])],
    ]

    let layout: DataLayout
    let secrets: any SecretStore
    let ledger: any ProvisioningResetting
    let bundleURL: URL
    private let secretKeys: @Sendable (ComponentID) -> [String]

    init(
        layout: DataLayout,
        secrets: any SecretStore,
        ledger: any ProvisioningResetting,
        bundleURL: URL = Bundle.main.bundleURL,
        secretKeys: @escaping @Sendable (ComponentID) -> [String] = ProvisioningSecretKey.owned(by:)
    ) {
        self.layout = layout
        self.secrets = secrets
        self.ledger = ledger
        self.bundleURL = bundleURL
        self.secretKeys = secretKeys
    }

    /// Удаляет секреты компонента, прогресс в ledger (собственный и
    /// зависимый) и каталоги `config`/`data`/`cache`, затем пересоздаёт их
    /// пустыми.
    ///
    /// - Throws: `ComponentResetError`, если путь не является собственным
    ///   каталогом компонента, если каталог не удалось удалить (в ошибке
    ///   называется неудачный путь) или если пустые каталоги не удалось
    ///   пересоздать. Секреты удаляются только после успешной проверки пути.
    func reset(_ id: ComponentID) async throws {
        let root = try validatedRoot(id)

        // 1. Секроты: записи Keychain умирают первыми, поэтому сбой ниже
        //    оставляет систему, к которой провижининг сходится с новыми ключами.
        for key in secretKeys(id) {
            try secrets.removeSecret(for: key)
        }

        // 2. Ledger: собственный прогресс компонента, затем шаги соседа,
        //    потребившие его данные (`seerr.jellyfin` после сброса Jellyfin).
        await ledger.reset(id)
        for dependency in Self.dependentSteps[id] ?? [] {
            await ledger.resetSteps(dependency.steps, for: dependency.component)
        }

        // 3. Каталоги: по одному; ошибка называет путь, вызвавший сбой.
        let fileManager = FileManager.default
        for directory in [
            layout.configDirectory(id),
            layout.dataDirectory(id),
            layout.cacheDirectory(id),
        ] {
            guard fileManager.fileExists(atPath: directory.path) else { continue }
            do {
                try fileManager.removeItem(at: directory)
            } catch {
                throw ComponentResetError.removalFailed(
                    path: directory.path,
                    reason: error.localizedDescription
                )
            }
        }

        do {
            try layout.createComponentDirectories(id)
        } catch {
            throw ComponentResetError.recreationFailed(
                path: root.path,
                reason: error.localizedDescription
            )
        }
    }

    /// Разрешает `components/<id>/` и отвергает всё остальное.
    ///
    /// Подделанный идентификатор (`../shared`, `jellyfin/config`) или
    /// побег через symlink нормализуется в путь, чей родитель — не каталог
    /// компонентов, поэтому удаление нельзя направить никуда, кроме
    /// собственного корня компонента (design.md, Риски: «Сброс чужого
    /// каталога»).
    private func validatedRoot(_ id: ComponentID) throws -> URL {
        let root = layout.componentRoot(id)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let components = layout.componentsDirectory
            .standardizedFileURL
            .resolvingSymlinksInPath()
        guard root.deletingLastPathComponent().path == components.path,
              root.lastPathComponent == id.rawValue,
              !layout.isInsideBundle(root, bundleURL: bundleURL)
        else {
            throw ComponentResetError.pathOutsideComponent(
                id: id.rawValue,
                path: root.path
            )
        }
        return root
    }
}
