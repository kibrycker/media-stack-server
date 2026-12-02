import Foundation

/// Persisted progress of the first-run configuration of one component.
///
/// A component is considered provisioned when every registered step has been
/// completed at least once. Completed step identifiers are kept forever so a
/// retry after a crash resumes from the first unfinished step and never repeats
/// a side effect that already succeeded.
struct ProvisioningProgress: Codable, Sendable, Equatable {
    var completedSteps: [String]
    var lastError: String?
    var lastAttemptAt: Date?
    var completedAt: Date?

    init(
        completedSteps: [String] = [],
        lastError: String? = nil,
        lastAttemptAt: Date? = nil,
        completedAt: Date? = nil
    ) {
        self.completedSteps = completedSteps
        self.lastError = lastError
        self.lastAttemptAt = lastAttemptAt
        self.completedAt = completedAt
    }

    var isComplete: Bool { completedAt != nil }

    func hasCompleted(_ step: String) -> Bool {
        completedSteps.contains(step)
    }
}

/// Root document of `state/provisioning.json`.
struct ProvisioningLedger: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var components: [String: ProvisioningProgress]

    init(
        schemaVersion: Int = ProvisioningLedger.currentSchemaVersion,
        components: [String: ProvisioningProgress] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.components = components
    }
}

/// Loads and saves the provisioning ledger atomically. The file lives in the
/// application support state directory, never in the bundle.
struct ProvisioningLedgerStore: Sendable {
    let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func load() throws -> ProvisioningLedger {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return ProvisioningLedger()
        }
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let ledger = try decoder.decode(ProvisioningLedger.self, from: data)
        guard ledger.schemaVersion <= ProvisioningLedger.currentSchemaVersion else {
            throw ProvisioningError.unsupportedSchema(ledger.schemaVersion)
        }
        return ledger
    }

    func save(_ ledger: ProvisioningLedger) throws {
        var normalized = ledger
        normalized.schemaVersion = ProvisioningLedger.currentSchemaVersion

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(normalized)

        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: .atomic)
    }
}

enum ProvisioningError: Error, Equatable, Sendable, LocalizedError {
    case unsupportedSchema(Int)
    case unknownComponent(String)

    var errorDescription: String? {
        switch self {
        case let .unsupportedSchema(version):
            return MSLocalization.text(
                "Версия журнала провижининга \(version) не поддерживается.",
                "Provisioning journal version \(version) is not supported."
            )
        case let .unknownComponent(id):
            return MSLocalization.text(
                "Компонент \(id) отсутствует в каталоге.",
                "Component \(id) is missing from the catalog."
            )
        }
    }
}
