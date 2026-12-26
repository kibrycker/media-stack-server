import Foundation

/// Метаданные, сохраняемые внутри каждого архива резервной копии.
struct BackupManifest: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var createdAt: Date
    var appVersion: String
    var components: [BackupComponent]

    init(
        schemaVersion: Int = 1,
        createdAt: Date,
        appVersion: String,
        components: [BackupComponent]
    ) {
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.appVersion = appVersion
        self.components = components
    }
}

struct BackupComponent: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var version: String

    var componentID: ComponentID { ComponentID(id) }
}

struct BackupRecord: Sendable, Equatable, Identifiable {
    var id: String
    var createdAt: Date
    var archiveURL: URL
    var components: [BackupComponent]
    var sizeBytes: Int

    var displayName: String { archiveURL.lastPathComponent }
}

enum BackupError: Error, Equatable, Sendable, LocalizedError {
    case noComponents
    case unsafePath(String)
    case archiveFailed(Int32)
    case restoreFailed(Int32)
    case manifestMissing
    case componentMissing(String)

    var errorDescription: String? {
        switch self {
        case .noComponents:
            return MSLocalization.text(
                "Не выбрано ни одного компонента для резервной копии.",
                "No components were selected for backup."
            )
        case let .unsafePath(path):
            return MSLocalization.text(
                "Небезопасный путь резервной копии: \(path)",
                "Unsafe backup path: \(path)"
            )
        case let .archiveFailed(status):
            return MSLocalization.text(
                "Не удалось создать архив (ditto, код \(status)).",
                "Failed to create the archive (ditto, code \(status))."
            )
        case let .restoreFailed(status):
            return MSLocalization.text(
                "Не удалось восстановить архив (ditto, код \(status)).",
                "Failed to restore the archive (ditto, code \(status))."
            )
        case .manifestMissing:
            return MSLocalization.text(
                "В архиве нет manifest.json.",
                "The archive has no manifest.json."
            )
        case let .componentMissing(id):
            return MSLocalization.text(
                "Компонент \(id) отсутствует в резервной копии.",
                "Component \(id) is missing from the backup."
            )
        }
    }
}

/// Создаёт и восстанавливает архивы конфигурации и данных компонентов.
///
/// Медиафайлы не включаются: копируются только `config/` и `data/` под корнем
/// управляемого компонента. Архивы хранятся в `backups/` в application support
/// и усекаются по количеству.
struct BackupManager: @unchecked Sendable {
    let layout: DataLayout
    var fileManager: FileManager = .default

    init(layout: DataLayout, fileManager: FileManager = .default) {
        self.layout = layout
        self.fileManager = fileManager
    }

    func backup(
        components: [(ComponentID, String)],
        appVersion: String,
        createdAt: Date = Date()
    ) throws -> BackupRecord {
        let unique = Dictionary(components, uniquingKeysWith: { first, _ in first })
        guard !unique.isEmpty else { throw BackupError.noComponents }

        let stamp = Self.stamp(createdAt)
        let work = layout.backupsDirectory
            .appendingPathComponent("work-\(stamp)-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: work) }

        var manifestComponents: [BackupComponent] = []
        for (id, version) in unique.sorted(by: { $0.key < $1.key }) {
            let componentRoot = layout.componentRoot(id)
            let destination = work.appendingPathComponent(id.rawValue, isDirectory: true)
            try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)

            for name in ["config", "data"] {
                let source = componentRoot.appendingPathComponent(name, isDirectory: true)
                guard fileManager.fileExists(atPath: source.path) else { continue }
                let target = destination.appendingPathComponent(name, isDirectory: true)
                try fileManager.copyItem(at: source, to: target)
            }
            manifestComponents.append(BackupComponent(id: id.rawValue, version: version))
        }

        let manifest = BackupManifest(
            createdAt: createdAt,
            appVersion: appVersion,
            components: manifestComponents
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(
            to: work.appendingPathComponent("manifest.json"),
            options: .atomic
        )

        try fileManager.createDirectory(
            at: layout.backupsDirectory,
            withIntermediateDirectories: true
        )
        let archive = layout.backupsDirectory
            .appendingPathComponent("MediaStack-\(stamp).zip")
        try runDitto(["-c", "-k", "--sequesterRsrc", work.path, archive.path])

        let size: Int = {
            guard let attributes = try? fileManager.attributesOfItem(atPath: archive.path),
                  let number = attributes[.size] as? NSNumber else { return 0 }
            return number.intValue
        }()
        return BackupRecord(
            id: stamp,
            createdAt: createdAt,
            archiveURL: archive,
            components: manifestComponents,
            sizeBytes: size
        )
    }

    func restore(_ record: BackupRecord) throws {
        let root = layout.backupsDirectory.standardizedFileURL
        let archive = record.archiveURL.standardizedFileURL
        guard archive.path.hasPrefix(root.path + "/") else {
            throw BackupError.unsafePath(archive.path)
        }
        guard fileManager.fileExists(atPath: archive.path) else {
            throw BackupError.manifestMissing
        }

        let work = layout.backupsDirectory
            .appendingPathComponent("restore-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: work) }
        try runDitto(["-x", "-k", archive.path, work.path])

        let manifestURL = work.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL) else {
            throw BackupError.manifestMissing
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(BackupManifest.self, from: data)

        for component in manifest.components {
            let source = work.appendingPathComponent(component.id, isDirectory: true)
            guard fileManager.fileExists(atPath: source.path) else {
                throw BackupError.componentMissing(component.id)
            }
            let destination = layout.componentRoot(component.componentID)
            try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
            for name in ["config", "data"] {
                let sourcePath = source.appendingPathComponent(name, isDirectory: true)
                guard fileManager.fileExists(atPath: sourcePath.path) else { continue }
                let target = destination.appendingPathComponent(name, isDirectory: true)
                if fileManager.fileExists(atPath: target.path) {
                    try fileManager.removeItem(at: target)
                }
                try fileManager.copyItem(at: sourcePath, to: target)
            }
        }
    }

    func list() throws -> [BackupRecord] {
        guard fileManager.fileExists(atPath: layout.backupsDirectory.path) else { return [] }
        let urls = try fileManager.contentsOfDirectory(
            at: layout.backupsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        return urls
            .filter { $0.pathExtension == "zip" }
            .compactMap { url -> BackupRecord? in
                let values = try? url.resourceValues(
                    forKeys: [.contentModificationDateKey, .fileSizeKey]
                )
                let createdAt = values?.contentModificationDate ?? Date.distantPast
                let components = (try? Self.components(in: url, decoder: decoder)) ?? []
                return BackupRecord(
                    id: url.deletingPathExtension().lastPathComponent,
                    createdAt: createdAt,
                    archiveURL: url,
                    components: components,
                    sizeBytes: values?.fileSize ?? 0
                )
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// Удаляет старые архивы, всегда сохраняя самый новый.
    @discardableResult
    func prune(maxCount: Int) throws -> [URL] {
        guard maxCount >= 1 else { return [] }
        let records = try list()
        guard records.count > maxCount else { return [] }
        let removed = records.dropFirst(maxCount)
        for record in removed {
            try fileManager.removeItem(at: record.archiveURL)
        }
        return removed.map(\.archiveURL)
    }

    private func runDitto(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw arguments.first == "-c"
                ? BackupError.archiveFailed(process.terminationStatus)
                : BackupError.restoreFailed(process.terminationStatus)
        }
    }

    private static func components(
        in archive: URL,
        decoder: JSONDecoder
    ) throws -> [BackupComponent] {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaStackBackupRead-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, work.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return [] }

        guard let data = try? Data(
            contentsOf: work.appendingPathComponent("manifest.json")
        ) else { return [] }
        return try decoder.decode(BackupManifest.self, from: data).components
    }

    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}
