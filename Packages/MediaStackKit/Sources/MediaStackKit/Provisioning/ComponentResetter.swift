import Foundation

/// The ledger-facing half of a data reset: forgetting provisioning progress.
///
/// Declared as a protocol so `ComponentResetter` is testable without building
/// a real engine, and as `async` because the only implementation is the
/// `ProvisioningEngine` actor.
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

/// Deletes one component's own data so the next start provisions it from
/// scratch (proposal.md).
///
/// The order is the safety property (design.md, decision 2): secrets first,
/// then the provisioning ledger — including the steps of neighbours that were
/// configured from this component's data — then the directories, which are
/// recreated empty so the next start never fails on a missing directory. If an
/// early step fails nothing is lost that provisioning cannot regenerate; if a
/// late step fails the ledger already points at a full re-provision.
///
/// The caller must have verified the component is stopped; the runtime checks
/// the state again immediately before calling. Media libraries and downloads
/// never live under `components/<id>/` and are never touched.
struct ComponentResetter: Sendable {
    /// Steps of *other* components that were configured from this component's
    /// data (design.md, decision 4). Resetting a component forgets only these
    /// steps through `resetSteps` — never a cascade reset of the neighbour.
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

    /// Removes the component's secrets, ledger progress (own and dependent)
    /// and `config`/`data`/`cache` directories, then recreates them empty.
    ///
    /// - Throws: `ComponentResetError` when the path is not the component's
    ///   own directory, when a directory cannot be deleted (the failing path is
    ///   named) or when the empty directories cannot be recreated. Secrets are
    ///   only removed after the path check passes.
    func reset(_ id: ComponentID) async throws {
        let root = try validatedRoot(id)

        // 1. Secrets: Keychain entries die first, so a failure further down
        //    leaves a system that provisioning converges with new keys.
        for key in secretKeys(id) {
            try secrets.removeSecret(for: key)
        }

        // 2. Ledger: the component's own progress, then the neighbour steps
        //    that consumed its data (`seerr.jellyfin` after a Jellyfin reset).
        await ledger.reset(id)
        for dependency in Self.dependentSteps[id] ?? [] {
            await ledger.resetSteps(dependency.steps, for: dependency.component)
        }

        // 3. Directories: one by one; the error names the path that failed.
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

    /// Resolves `components/<id>/` and refuses anything else.
    ///
    /// A crafted identifier (`../shared`, `jellyfin/config`) or a symlink
    /// escape standardizes to a path whose parent is not the components
    /// directory, so the deletion cannot be aimed anywhere but the component's
    /// own root (design.md, Risks: «Сброс чужого каталога»).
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
