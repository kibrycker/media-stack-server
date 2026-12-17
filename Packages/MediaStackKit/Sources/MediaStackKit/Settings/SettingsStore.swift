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
        SettingsMigration(fromVersion: 2) { object in
            // v3 introduced the solver-only outbound proxy. Installations that
            // never configured one keep talking to the network directly.
            if object["proxy"] == nil {
                object["proxy"] = [
                    "enabled": false,
                    "server": "",
                    "username": "",
                ]
            }
        },
        SettingsMigration(fromVersion: 3) { object in
            // v4 introduced the browser choice. A missing identifier means the
            // system default browser, which is the previous behaviour.
            if object["browser"] == nil {
                object["browser"] = [String: Any]()
            }
        },
        SettingsMigration(fromVersion: 4) { object in
            // v5 changes the default log level from INFO to WARNING. The old
            // schema cannot distinguish the default from a deliberate INFO
            // choice, so INFO migrates once; explicit ERROR/DEBUG are kept.
            if var logging = object["logging"] as? [String: Any],
               (logging["level"] as? String)?.lowercased() == "info" {
                logging["level"] = "warning"
                object["logging"] = logging
            }
        },
        SettingsMigration(fromVersion: 5) { object in
            // v6 adds an opt-in proxy for Jellyfin/Radarr metadata. Existing
            // installations keep talking to the network directly.
            if var proxy = object["proxy"] as? [String: Any] {
                if proxy["useForMetadata"] == nil {
                    proxy["useForMetadata"] = false
                }
                object["proxy"] = proxy
            } else {
                object["proxy"] = [
                    "enabled": false,
                    "server": "",
                    "username": "",
                    "useForMetadata": false,
                ]
            }
        },
        SettingsMigration(fromVersion: 6) { object in
            // v7 replaces the single useForMetadata flag with an explicit
            // per-component selection. Installations that opted in keep the
            // previous set of components; everyone else opts out.
            if var proxy = object["proxy"] as? [String: Any] {
                let optedIn = proxy.removeValue(forKey: "useForMetadata") as? Bool ?? false
                proxy["metadataComponents"] = optedIn
                    ? ProxySettings.metadataComponentIDs
                    : [String]()
                object["proxy"] = proxy
            } else {
                object["proxy"] = [
                    "enabled": false,
                    "server": "",
                    "username": "",
                    "metadataComponents": [String](),
                ]
            }
        },
        SettingsMigration(fromVersion: 7) { object in
            // v8 adds a user-editable list of extra hosts that bypass the
            // proxy. Empty keeps the generated loopback/private list alone.
            if var proxy = object["proxy"] as? [String: Any] {
                if proxy["bypassHosts"] == nil {
                    proxy["bypassHosts"] = ""
                }
                object["proxy"] = proxy
            } else {
                object["proxy"] = [
                    "enabled": false,
                    "server": "",
                    "username": "",
                    "metadataComponents": [String](),
                    "bypassHosts": "",
                ]
            }
        },
        SettingsMigration(fromVersion: 8) { object in
            // v9 adds launch-time behaviour: whether components start with
            // the app — the first-run flow already started them, ordinary
            // launches did not — and whether the app itself starts at login,
            // which stays opt-in.
            object["startComponentsAtLaunch"] = true
            object["launchAtLogin"] = false
        },
        SettingsMigration(fromVersion: 9) { object in
            // v10 adds where the app presents itself. Existing installations
            // keep the Dock, which is the behaviour they have been using.
            object["interfaceMode"] = InterfaceMode.default.rawValue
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
