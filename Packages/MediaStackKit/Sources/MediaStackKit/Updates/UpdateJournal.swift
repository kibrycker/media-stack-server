import Foundation

enum UpdateResult: String, Codable, Sendable {
    case success
    case failed
    case rolledBack
    case skipped
}

/// Запись в истории обновлений. Сохраняется даже при неудачной установке,
/// чтобы UI мог объяснить произошедшее и указать на журнал.
struct UpdateJournalEntry: Codable, Sendable, Equatable, Identifiable {
    var id: UUID
    var componentID: String
    var fromVersion: String?
    var toVersion: String?
    var startedAt: Date
    var finishedAt: Date?
    var result: UpdateResult
    var message: String?
    var logPath: String?
    var backupPath: String?

    init(
        id: UUID = UUID(),
        componentID: String,
        fromVersion: String? = nil,
        toVersion: String? = nil,
        startedAt: Date = Date(),
        finishedAt: Date? = nil,
        result: UpdateResult = .failed,
        message: String? = nil,
        logPath: String? = nil,
        backupPath: String? = nil
    ) {
        self.id = id
        self.componentID = componentID
        self.fromVersion = fromVersion
        self.toVersion = toVersion
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.result = result
        self.message = message
        self.logPath = logPath
        self.backupPath = backupPath
    }
}

/// История обновлений, которая дополняется только добавлением, в формате JSON.
struct UpdateJournal: Sendable {
    let fileURL: URL
    var maxEntries: Int = 500

    init(fileURL: URL, maxEntries: Int = 500) {
        self.fileURL = fileURL
        self.maxEntries = max(1, maxEntries)
    }

    func load() throws -> [UpdateJournalEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let entries = try decoder.decode([UpdateJournalEntry].self, from: Data(contentsOf: fileURL))
        return entries.sorted { $0.startedAt > $1.startedAt }
    }

    @discardableResult
    func append(_ entry: UpdateJournalEntry) throws -> [UpdateJournalEntry] {
        var entries = (try? load()) ?? []
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
        } else {
            entries.append(entry)
        }
        entries.sort { $0.startedAt > $1.startedAt }
        if entries.count > maxEntries {
            entries = Array(entries.prefix(maxEntries))
        }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(entries).write(to: fileURL, options: .atomic)
        return entries
    }
}

/// Операции, необходимые координатору. Реализуются рантаймом приложения;
/// тесты используют подделку со сценарием успешного обновления и неудачной
/// проверки здоровья.
protocol UpdateOperations: Sendable {
    func installedVersion(_ id: ComponentID) async -> String?
    func download(_ update: ComponentUpdate) async throws -> URL
    func stop(_ id: ComponentID) async throws
    func start(_ id: ComponentID) async throws
    func isHealthy(_ id: ComponentID) async -> Bool
    func makeBackup(_ ids: [ComponentID]) async throws -> BackupRecord
    func install(_ update: ComponentUpdate, archive: URL) async throws
    func restore(_ backup: BackupRecord) async throws
    func previousInstallation(_ id: ComponentID) async -> ManagedComponentInstallation?
    func restoreInstallation(
        _ id: ComponentID,
        to installation: ManagedComponentInstallation?
    ) async throws
    func logPath(_ id: ComponentID) async -> URL?
}

/// Выполняет обновление одного компонента: резервную копию, проверку
/// здоровья и откат.
actor UpdateCoordinator {
    let operations: any UpdateOperations
    let journal: UpdateJournal
    var healthTimeout: TimeInterval

    init(
        operations: any UpdateOperations,
        journal: UpdateJournal,
        healthTimeout: TimeInterval = 60
    ) {
        self.operations = operations
        self.journal = journal
        self.healthTimeout = healthTimeout
    }

    /// Запускает полную последовательность. Сбой после установки
    /// восстанавливает резервную копию, запускает старую версию и записывает
    /// `rolledBack`; вызывающий никогда не увидит наполовину обновлённый
    /// компонент без объяснения.
    @discardableResult
    func apply(_ planned: PlannedUpdate) async -> UpdateJournalEntry {
        let id = planned.update.componentID
        var entry = UpdateJournalEntry(
            componentID: id.rawValue,
            fromVersion: planned.fromVersion,
            toVersion: planned.update.version,
            logPath: await operations.logPath(id)?.path
        )
        var backup: BackupRecord?
        var installed = false
        let previousInstallation = await operations.previousInstallation(id)

        do {
            backup = try await operations.makeBackup([id])
            entry.backupPath = backup?.archiveURL.path
            try await operations.stop(id)

            let archive = try await operations.download(planned.update)
            let digest = try UpdateSignature.sha256(fileURL: archive)
            guard digest.caseInsensitiveCompare(planned.update.sha256) == .orderedSame else {
                throw UpdateManifestError.invalidSHA256(digest)
            }

            try await operations.install(planned.update, archive: archive)
            installed = true
            try await operations.start(id)

            let healthy = await waitForHealth(id)
            guard healthy else {
                throw MediaStackError.healthCheckTimedOut(
                    component: id.rawValue,
                    seconds: healthTimeout
                )
            }
            entry.finishedAt = Date()
            entry.result = .success
            entry.message = MSLocalization.text(
                "Обновление установлено и проверено.",
                "The update was installed and verified."
            )
            _ = try? journal.append(entry)
            return entry
        } catch {
            entry.message = error.localizedDescription
            if installed, let backup {
                do {
                    try? await operations.stop(id)
                    try await operations.restore(backup)
                    try await operations.restoreInstallation(id, to: previousInstallation)
                    try await operations.start(id)
                    let healthy = await waitForHealth(id)
                    entry.result = .rolledBack
                    entry.message = healthy
                        ? MSLocalization.text(
                            "Обновление отменено, восстановлена версия \(planned.fromVersion).",
                            "The update was rolled back to \(planned.fromVersion)."
                        )
                        : MSLocalization.text(
                            "Обновление отменено, но старая версия не прошла проверку.",
                            "The update was rolled back, but the previous version failed its check."
                        )
                } catch {
                    entry.result = .failed
                    entry.message = MSLocalization.text(
                        "Не удалось откатить обновление: \(error.localizedDescription)",
                        "Failed to roll the update back: \(error.localizedDescription)"
                    )
                }
            } else {
                entry.result = .failed
                // Компонент, остановленный из-за неудачной загрузки или
                // проверки, нужно запустить снова, даже если ничего не было
                // установлено.
                if let fromVersion = SemanticVersion(planned.fromVersion) {
                    _ = fromVersion
                    try? await operations.start(id)
                }
            }
            entry.finishedAt = Date()
            _ = try? journal.append(entry)
            return entry
        }
    }

    private func waitForHealth(_ id: ComponentID) async -> Bool {
        let deadline = Date().addingTimeInterval(healthTimeout)
        while Date() < deadline {
            if await operations.isHealthy(id) { return true }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return await operations.isHealthy(id)
    }
}
