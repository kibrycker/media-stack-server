import Foundation

/// One step of the raw-JSON settings migration chain.
struct SettingsMigration {
    let fromVersion: Int
    let apply: (inout [String: Any]) throws -> Void
}

/// Ordered migrations applied before `settings.json` is decoded.
enum SettingsMigrations {
    static func all() -> [SettingsMigration] {
        return [
        SettingsMigration(fromVersion: 0) { object in
            // Files written before schemaVersion existed are treated as v1.
            object["schemaVersion"] = 1
        },
        SettingsMigration(fromVersion: 1) { object in
            // v2 introduced the network section (LAN exposure policy).
            if object["network"] == nil {
                object["network"] = [
                    "allowLANAccess": false,
                    "lanComponents": ["jellyfin", "seerr"],
                ]
            }
        },
    ]
    }
}

/// Loads and saves `settings.json` atomically and migrates older schemas before
/// decoding. Secrets are not part of this file.
struct SettingsStore {
    let fileURL: URL
    let migrations: [SettingsMigration]

    init(fileURL: URL, migrations: [SettingsMigration] = SettingsMigrations.all()) {
        self.fileURL = fileURL
        self.migrations = migrations
    }

    func load() throws -> AppSettings {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return .defaults()
        }

        let data = try Data(contentsOf: fileURL)
        var object: [String: Any]
        do {
            guard let json = try JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
                throw SettingsError.decode(MSLocalization.text(
                    "корневой объект не является словарём",
                    "the root object is not a dictionary"
                ))
            }
            object = json
        } catch let error as SettingsError {
            throw error
        } catch {
            throw SettingsError.decode(error.localizedDescription)
        }

        var version = object["schemaVersion"] as? Int ?? 0
        if version > AppSettings.currentSchemaVersion {
            throw SettingsError.unsupportedSchema(version)
        }

        if version < AppSettings.currentSchemaVersion {
            try backup(version: version)
            while version < AppSettings.currentSchemaVersion {
                guard let migration = migrations.first(where: {
                    $0.fromVersion == version
                }) else {
                    throw SettingsError.migrationMissing(from: version)
                }
                try migration.apply(&object)
                version += 1
                object["schemaVersion"] = version
            }
        }

        do {
            let migrated = try JSONSerialization.data(withJSONObject: object)
            return try JSONDecoder().decode(AppSettings.self, from: migrated)
        } catch {
            throw SettingsError.decode(error.localizedDescription)
        }
    }

    func save(_ settings: AppSettings) throws {
        var normalized = settings
        normalized.schemaVersion = AppSettings.currentSchemaVersion

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(normalized)

        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: .atomic)
    }

    func reset() throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: fileURL.path) {
            try fileManager.removeItem(at: fileURL)
        }
    }

    private func backup(version: Int) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        let backupURL = fileURL
            .deletingPathExtension()
            .appendingPathExtension("v\(version).bak")
        if fileManager.fileExists(atPath: backupURL.path) {
            try fileManager.removeItem(at: backupURL)
        }
        try fileManager.copyItem(at: fileURL, to: backupURL)
    }
}
