import Foundation

/// Шаг цепочки миграций настроек на сырой JSON.
struct SettingsMigration {
    let fromVersion: Int
    let apply: (inout [String: Any]) throws -> Void
}

/// Миграции, применяемые по порядку до декодирования `settings.json`.
enum SettingsMigrations {
    static func all() -> [SettingsMigration] {
        return [
        SettingsMigration(fromVersion: 0) { object in
            // Файлы, записанные до появления schemaVersion, считаются v1.
            object["schemaVersion"] = 1
        },
        SettingsMigration(fromVersion: 1) { object in
            // В v2 появился раздел network (политика выставления в локальную
            // сеть).
            if object["network"] == nil {
                object["network"] = [
                    "allowLANAccess": false,
                    "lanComponents": ["jellyfin", "seerr"],
                ]
            }
        },
        SettingsMigration(fromVersion: 2) { object in
            // В v3 появился исходящий прокси только для солвера. Установки,
            // которые его никогда не настраивали, продолжают ходить в сеть
            // напрямую.
            if object["proxy"] == nil {
                object["proxy"] = [
                    "enabled": false,
                    "server": "",
                    "username": "",
                ]
            }
        },
        SettingsMigration(fromVersion: 3) { object in
            // В v4 появился выбор браузера. Отсутствующий идентификатор
            // означает системный браузер по умолчанию — как и раньше.
            if object["browser"] == nil {
                object["browser"] = [String: Any]()
            }
        },
        SettingsMigration(fromVersion: 4) { object in
            // В v5 уровень журнала по умолчанию меняется с INFO на WARNING.
            // В старой схеме нельзя отличить значение по умолчанию от
            // осознанно выбранного INFO, поэтому INFO мигрирует один раз;
            // явные ERROR/DEBUG сохраняются.
            if var logging = object["logging"] as? [String: Any],
               (logging["level"] as? String)?.lowercased() == "info" {
                logging["level"] = "warning"
                object["logging"] = logging
            }
        },
        SettingsMigration(fromVersion: 5) { object in
            // В v6 добавляется прокси по желанию для метаданных Jellyfin/
            // Radarr. Существующие установки продолжают ходить в сеть
            // напрямую.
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
            // В v7 один флаг useForMetadata заменяется явным выбором по
            // компонентам. Установки, включившие его, сохраняют прежний набор
            // компонентов; остальные остаются выключенными.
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
            // В v8 добавляется редактируемый пользователем список хостов,
            // минующих прокси. Пустое значение оставляет сгенерированный
            // список loopback и частных адресов как есть.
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
            // В v9 добавляется поведение при старте: запускаются ли компоненты
            // вместе с приложением — при первом запуске они уже запускались, при
            // обычных нет — и стартует ли само приложение при входе в системе;
            // последнее остаётся по желанию пользователя.
            object["startComponentsAtLaunch"] = true
            object["launchAtLogin"] = false
        },
        SettingsMigration(fromVersion: 9) { object in
            // В v10 добавляется оболочка, в которой живёт приложение.
            // Существующие установки остаются в Dock — так же, как и
            // использовали до сих пор.
            object["interfaceMode"] = InterfaceMode.default.rawValue
        },
    ]
    }
}

/// Атомарно загружает и сохраняет `settings.json` и мигрирует старые схемы
/// до декодирования. Секретов в этом файле нет.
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
