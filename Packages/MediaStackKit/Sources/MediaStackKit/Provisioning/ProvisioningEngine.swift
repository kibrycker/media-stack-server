import Foundation

/// Everything a provisioning step may need. Steps talk to local component APIs
/// directly; secrets come from Keychain, never from `settings.json`.
struct ProvisioningContext: Sendable {
    let componentID: ComponentID
    let layout: DataLayout
    let settings: AppSettings
    let secrets: any SecretStore
}

/// One named, idempotent provisioning step.
///
/// Steps must be safe to run twice: the ledger prevents repeats of a *completed*
/// step, but a step that failed halfway may be retried and must converge to the
/// same target state without duplicating users, libraries, clients or indexers.
struct ProvisioningStep: Sendable {
    let id: String
    let run: @Sendable (ProvisioningContext) async throws -> Void

    init(
        id: String,
        run: @escaping @Sendable (ProvisioningContext) async throws -> Void
    ) {
        self.id = id
        self.run = run
    }
}

enum ProvisioningOutcome: Sendable, Equatable {
    /// Every step ran now or had already been completed. `executed` is the
    /// number of steps actually invoked in this run.
    case completed(executed: Int)
    case skipped(reason: String)
    case failed(step: String, message: String)
}

/// Runs component provisioning steps in order and records progress.
///
/// The engine itself does not start or stop servers: the caller starts the
/// component, waits for readiness and passes an `isReady` probe. This keeps the
/// "provision only after readiness" rule in one place and makes the engine
/// testable without real services.
actor ProvisioningEngine {
    private let catalog: ComponentCatalog
    private let layout: DataLayout
    private var settings: AppSettings
    private let secrets: any SecretStore
    private let store: ProvisioningLedgerStore
    private var steps: [ComponentID: [ProvisioningStep]]
    private var ledger: ProvisioningLedger
    /// Delay between attempts of a step that failed because the component's
    /// API refused the connection (the process may still be booting).
    private let connectionRetryDelay: Duration
    /// How many times a connection failure is retried before the step is
    /// recorded as failed. With the default 2s delay this covers ~30 seconds
    /// of component startup — longer than any health check in the catalog.
    private let maxConnectionRetries: Int

    init(
        catalog: ComponentCatalog,
        layout: DataLayout,
        settings: AppSettings,
        secrets: any SecretStore,
        store: ProvisioningLedgerStore,
        steps: [ComponentID: [ProvisioningStep]],
        connectionRetryDelay: Duration = .seconds(2),
        maxConnectionRetries: Int = 14
    ) throws {
        self.catalog = catalog
        self.layout = layout
        self.settings = settings
        self.secrets = secrets
        self.store = store
        self.steps = steps
        self.connectionRetryDelay = connectionRetryDelay
        self.maxConnectionRetries = maxConnectionRetries
        self.ledger = try store.load()
    }

    func progress(for id: ComponentID) -> ProvisioningProgress {
        ledger.components[id.rawValue] ?? ProvisioningProgress()
    }

    /// Replaces the settings and steps used from now on. Called when the user
    /// changes ports or directories: the next `repairAll` rewrites every link
    /// with the new values.
    func update(
        settings: AppSettings,
        steps: [ComponentID: [ProvisioningStep]]
    ) {
        self.settings = settings
        self.steps = steps
    }

    /// Forgets one component's progress so the next run converges again.
    func reset(_ id: ComponentID) {
        ledger.components[id.rawValue] = ProvisioningProgress()
        try? store.save(ledger)
    }

    /// Forgets only the steps that restore the given links. Other progress in
    /// the component stays valid, so a single-link repair is cheap.
    func resetSteps(_ stepIDs: Set<String>, for id: ComponentID) {
        var progress = ledger.components[id.rawValue] ?? ProvisioningProgress()
        progress.completedSteps.removeAll { stepIDs.contains($0) }
        progress.completedAt = nil
        progress.lastError = nil
        ledger.components[id.rawValue] = progress
        try? store.save(ledger)
    }

    /// Repairs one component by clearing its progress and converging again.
    func repair(
        _ id: ComponentID,
        isReady: @Sendable (ComponentID) async -> Bool = { _ in true }
    ) async -> ProvisioningOutcome {
        reset(id)
        return await provision(id, isReady: isReady)
    }

    /// Repairs only the steps behind the given links.
    func repair(
        steps stepIDs: Set<String>,
        of id: ComponentID,
        isReady: @Sendable (ComponentID) async -> Bool = { _ in true }
    ) async -> ProvisioningOutcome {
        resetSteps(stepIDs, for: id)
        return await provision(id, isReady: isReady)
    }

    /// Repairs every component in dependency order.
    func repairAll(
        isReady: @Sendable (ComponentID) async -> Bool = { _ in true }
    ) async -> [ComponentID: ProvisioningOutcome] {
        for id in catalog.startOrder {
            reset(id)
        }
        return await provisionAll(isReady: isReady)
    }

    /// Brings the component to its target configuration.
    ///
    /// - Parameter isReady: readiness probe for the running component.
    func provision(
        _ id: ComponentID,
        isReady: @Sendable (ComponentID) async -> Bool = { _ in true }
    ) async -> ProvisioningOutcome {
        guard catalog.contains(id) else {
            return .failed(
                step: "catalog",
                message: MSLocalization.text(
                    "Компонент \(id.rawValue) отсутствует в каталоге",
                    "Component \(id.rawValue) is missing from the catalog"
                )
            )
        }

        let plan = steps[id] ?? []
        guard !plan.isEmpty else {
            var progress = ledger.components[id.rawValue] ?? ProvisioningProgress()
            progress.completedAt = progress.completedAt ?? Date()
            ledger.components[id.rawValue] = progress
            try? store.save(ledger)
            return .completed(executed: 0)
        }

        guard await isReady(id) else {
            return .skipped(reason: MSLocalization.text(
                    "компонент не прошёл проверку готовности",
                    "the component did not pass its readiness check"
                ))
        }

        var progress = ledger.components[id.rawValue] ?? ProvisioningProgress()
        var executed = 0

        for step in plan where !progress.hasCompleted(step.id) {
            executed += 1
            var retries = 0
            while true {
                progress.lastAttemptAt = Date()
                do {
                    try await step.run(ProvisioningContext(
                        componentID: id,
                        layout: layout,
                        settings: settings,
                        secrets: secrets
                    ))
                    break
                } catch {
                    // A component that has just been started refuses connections
                    // for a moment even after the readiness check: retry while it
                    // still reports ready instead of recording a failure that
                    // would stick until the next converge (media-directory-
                    // reapply, defect 3).
                    if Self.isConnectionFailure(error),
                       retries < maxConnectionRetries,
                       await isReady(id) {
                        retries += 1
                        try? await Task.sleep(for: connectionRetryDelay)
                        continue
                    }
                    progress.lastError = "\(step.id): \(error.localizedDescription)"
                    ledger.components[id.rawValue] = progress
                    try? store.save(ledger)
                    return .failed(step: step.id, message: error.localizedDescription)
                }
            }

            progress.completedSteps.append(step.id)
            progress.lastError = nil
            ledger.components[id.rawValue] = progress
            // Persist after every step: a crash loses at most the step that was
            // in flight, and that step is retried next time.
            do {
                try store.save(ledger)
            } catch {
                progress.lastError = MSLocalization.text(
                    "Не удалось сохранить журнал: \(error.localizedDescription)",
                    "Failed to save the journal: \(error.localizedDescription)"
                )
                ledger.components[id.rawValue] = progress
                return .failed(step: step.id, message: progress.lastError ?? "")
            }
        }

        progress.completedAt = Date()
        ledger.components[id.rawValue] = progress
        do {
            try store.save(ledger)
        } catch {
            return .failed(step: "ledger", message: error.localizedDescription)
        }
        return .completed(executed: executed)
    }

    /// True when the step failed because nothing was listening on the
    /// component's port — a transient startup condition, worth a retry.
    private static func isConnectionFailure(_ error: Error) -> Bool {
        if case HTTPError.connectionFailed = error { return true }
        if let urlError = error as? URLError {
            return urlError.code == .cannotConnectToHost
                || urlError.code == .networkConnectionLost
        }
        return false
    }

    /// Provisions components in dependency order. A component whose dependency
    /// did not complete is skipped instead of being configured against a
    /// half-ready service.
    func provisionAll(
        isReady: @Sendable (ComponentID) async -> Bool = { _ in true }
    ) async -> [ComponentID: ProvisioningOutcome] {
        var outcomes: [ComponentID: ProvisioningOutcome] = [:]

        for id in catalog.startOrder {
            let blocked = catalog.directDependencies(of: id).compactMap { dependency -> String? in
                guard let outcome = outcomes[dependency] else {
                    // Not provisioned in this pass: only block if it has steps
                    // and is still incomplete from an earlier run.
                    return progress(for: dependency).isComplete
                        ? nil
                        : MSLocalization.text(
                            "зависимость \(dependency.rawValue) не настроена",
                            "dependency \(dependency.rawValue) is not configured"
                        )
                }
                switch outcome {
                case .completed:
                    return nil
                case let .skipped(reason):
                    return MSLocalization.text(
                        "зависимость \(dependency.rawValue): \(reason)",
                        "dependency \(dependency.rawValue): \(reason)"
                    )
                case let .failed(step, _):
                    return MSLocalization.text(
                        "зависимость \(dependency.rawValue) не настроена (\(step))",
                        "dependency \(dependency.rawValue) is not configured (\(step))"
                    )
                }
            }

            if let reason = blocked.first {
                outcomes[id] = .skipped(reason: reason)
                continue
            }
            outcomes[id] = await provision(id, isReady: isReady)
        }

        return outcomes
    }
}
