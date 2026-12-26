import Foundation

/// Всё, что может понадобиться шагу провижининга. Шаги напрямую общаются с
/// локальными API компонентов; секреты берутся из Keychain, никогда из
/// `settings.json`.
struct ProvisioningContext: Sendable {
    let componentID: ComponentID
    let layout: DataLayout
    let settings: AppSettings
    let secrets: any SecretStore
}

/// Один именованный идемпотентный шаг провижининга.
///
/// Шаги должны быть безопасны при повторном запуске: ledger предотвращает
/// повторы *завершённого* шага, но шаг, упавший на полпути, может быть
/// повторён и должен сойтись к тому же целевому состоянию, не дублируя
/// пользователей, медиатеки, клиентов или индексаторы.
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
    /// Все шаги выполнены сейчас или уже были завершены. `executed` — это
    /// число шагов, реально вызванных в этом запуске.
    case completed(executed: Int)
    case skipped(reason: String)
    case failed(step: String, message: String)
}

/// Запускает шаги провижининга компонентов по порядку и записывает прогресс.
///
/// Сам движок не запускает и не останавливает серверы: вызывающий запускает
/// компонент, ждёт готовности и передаёт пробу `isReady`. Это держит правило
/// «провижинить только после готовности» в одном месте и делает движок
/// тестируемым без реальных сервисов.
actor ProvisioningEngine {
    private let catalog: ComponentCatalog
    private let layout: DataLayout
    private var settings: AppSettings
    private let secrets: any SecretStore
    private let store: ProvisioningLedgerStore
    private var steps: [ComponentID: [ProvisioningStep]]
    private var ledger: ProvisioningLedger
    /// Задержка между попытками шага, который упал из-за того, что API
    /// компонента отклонил соединение (процесс может ещё загружаться).
    private let connectionRetryDelay: Duration
    /// Сколько раз повторяется сбой соединения, прежде чем шаг будет записан
    /// как упавший. При задержке по умолчанию 2 с это покрывает ~30 секунд
    /// загрузки компонента — дольше любой проверки готовности в каталоге.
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

    /// Заменяет настройки и шаги, используемые с этого момента. Вызывается,
    /// когда пользователь меняет порты или каталоги: следующий `repairAll`
    /// перепишет каждую ссылку новыми значениями.
    func update(
        settings: AppSettings,
        steps: [ComponentID: [ProvisioningStep]]
    ) {
        self.settings = settings
        self.steps = steps
    }

    /// Забывает прогресс одного компонента, чтобы следующий запуск снова
    /// сошёлся к цели.
    func reset(_ id: ComponentID) {
        ledger.components[id.rawValue] = ProvisioningProgress()
        try? store.save(ledger)
    }

    /// Забывает только шаги, восстанавливающие указанные ссылки. Другой
    /// прогресс компонента остаётся действительным, поэтому ремонт одной
    /// ссылки дешёв.
    func resetSteps(_ stepIDs: Set<String>, for id: ComponentID) {
        var progress = ledger.components[id.rawValue] ?? ProvisioningProgress()
        progress.completedSteps.removeAll { stepIDs.contains($0) }
        progress.completedAt = nil
        progress.lastError = nil
        ledger.components[id.rawValue] = progress
        try? store.save(ledger)
    }

    /// Чинит один компонент: очищает его прогресс и снова сходится к цели.
    func repair(
        _ id: ComponentID,
        isReady: @Sendable (ComponentID) async -> Bool = { _ in true }
    ) async -> ProvisioningOutcome {
        reset(id)
        return await provision(id, isReady: isReady)
    }

    /// Чинит только шаги, стоящие за указанными ссылками.
    func repair(
        steps stepIDs: Set<String>,
        of id: ComponentID,
        isReady: @Sendable (ComponentID) async -> Bool = { _ in true }
    ) async -> ProvisioningOutcome {
        resetSteps(stepIDs, for: id)
        return await provision(id, isReady: isReady)
    }

    /// Чинит каждый компонент в порядке зависимостей.
    func repairAll(
        isReady: @Sendable (ComponentID) async -> Bool = { _ in true }
    ) async -> [ComponentID: ProvisioningOutcome] {
        for id in catalog.startOrder {
            reset(id)
        }
        return await provisionAll(isReady: isReady)
    }

    /// Приводит компонент к целевой конфигурации.
    ///
    /// - Parameter isReady: проба готовности запущенного компонента.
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
                    // Компонент, только что запущенный, какое-то время отказывает
                    // в соединениях даже после проверки готовности: повторяем,
                    // пока он ещё сообщает о готовности, вместо записи сбоя,
                    // который продержится до следующего схождения
                    // (media-directory-reapply, дефект 3).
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
            // Сохраняем после каждого шага: при падении теряется максимум
            // шаг, который был в полёте, и он повторится в следующий раз.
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

    /// `true`, если шаг упал из-за того, что никто не слушал порт компонента —
    /// временное состояние при запуске, стоит повторить попытку.
    private static func isConnectionFailure(_ error: Error) -> Bool {
        if case HTTPError.connectionFailed = error { return true }
        if let urlError = error as? URLError {
            return urlError.code == .cannotConnectToHost
                || urlError.code == .networkConnectionLost
        }
        return false
    }

    /// Провижинит компоненты в порядке зависимостей. Компонент, чья
    /// зависимость не завершилась, пропускается вместо настройки наполовину
    /// готового сервиса.
    func provisionAll(
        isReady: @Sendable (ComponentID) async -> Bool = { _ in true }
    ) async -> [ComponentID: ProvisioningOutcome] {
        var outcomes: [ComponentID: ProvisioningOutcome] = [:]

        for id in catalog.startOrder {
            let blocked = catalog.directDependencies(of: id).compactMap { dependency -> String? in
                guard let outcome = outcomes[dependency] else {
                    // Не провижинился в этом проходе: блокируем, только если
                    // у него есть шаги и он всё ещё неполон с более раннего
                    // запуска.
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
