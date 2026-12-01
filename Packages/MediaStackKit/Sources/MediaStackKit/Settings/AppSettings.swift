import Foundation

enum LogLevel: String, Codable, Sendable, CaseIterable, Comparable {
    case error
    case warning
    case info
    case debug

    private var rank: Int {
        switch self {
        case .error: 0
        case .warning: 1
        case .info: 2
        case .debug: 3
        }
    }

    static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

struct LoggingSettings: Codable, Sendable, Equatable {
    var level: LogLevel
    var maxFileSizeBytes: Int
    var maxFiles: Int
    var redactSecrets: Bool

    init(
        level: LogLevel = .info,
        maxFileSizeBytes: Int = 10 * 1024 * 1024,
        maxFiles: Int = 5,
        redactSecrets: Bool = true
    ) {
        self.level = level
        self.maxFileSizeBytes = maxFileSizeBytes
        self.maxFiles = maxFiles
        self.redactSecrets = redactSecrets
    }
}

enum UpdateChannel: String, Codable, Sendable, CaseIterable {
    case stable
    case beta
}

struct UpdateSettings: Codable, Sendable, Equatable {
    var checkAutomatically: Bool
    var channel: UpdateChannel
    var autoUpdateComponents: [String]

    init(
        checkAutomatically: Bool = true,
        channel: UpdateChannel = .stable,
        autoUpdateComponents: [String] = []
    ) {
        self.checkAutomatically = checkAutomatically
        self.channel = channel
        self.autoUpdateComponents = autoUpdateComponents
    }
}

struct NetworkSettings: Codable, Sendable, Equatable {
    var allowLANAccess: Bool
    /// Only user-facing services may be exposed; internal APIs stay on loopback.
    var lanComponents: [String]

    init(allowLANAccess: Bool = false, lanComponents: [String] = ["jellyfin", "seerr"]) {
        self.allowLANAccess = allowLANAccess
        self.lanComponents = lanComponents
    }
}

/// Persisted application settings. Secrets never live here; they are stored in Keychain.
struct AppSettings: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 2

    var schemaVersion: Int
    var mediaDirectories: [String]
    var downloadDirectory: String
    var componentConfigDirectories: [String: String]
    var ports: [String: Int]
    var autoStart: [String: Bool]
    var logging: LoggingSettings
    var updates: UpdateSettings
    var network: NetworkSettings

    init(
        schemaVersion: Int = AppSettings.currentSchemaVersion,
        mediaDirectories: [String] = [],
        downloadDirectory: String = "",
        componentConfigDirectories: [String: String] = [:],
        ports: [String: Int] = [:],
        autoStart: [String: Bool] = [:],
        logging: LoggingSettings = LoggingSettings(),
        updates: UpdateSettings = UpdateSettings(),
        network: NetworkSettings = NetworkSettings()
    ) {
        self.schemaVersion = schemaVersion
        self.mediaDirectories = mediaDirectories
        self.downloadDirectory = downloadDirectory
        self.componentConfigDirectories = componentConfigDirectories
        self.ports = ports
        self.autoStart = autoStart
        self.logging = logging
        self.updates = updates
        self.network = network
    }

    static func defaults() -> AppSettings { AppSettings() }

    func port(for manifest: ComponentManifest) -> Int {
        ports[manifest.id] ?? manifest.defaultPort
    }

    func isAutoStart(_ manifest: ComponentManifest) -> Bool {
        autoStart[manifest.id] ?? manifest.required
    }

    func isDisabled(_ manifest: ComponentManifest) -> Bool {
        autoStart[manifest.id] == false && !manifest.required
    }
}

struct SettingsIssue: Sendable, Equatable, CustomStringConvertible {
    let field: String
    let message: String

    var description: String { "\(field): \(message)" }
}

enum SettingsError: Error, Equatable, Sendable, LocalizedError {
    case unsupportedSchema(Int)
    case migrationMissing(from: Int)
    case decode(String)
    case invalid([String])

    var errorDescription: String? {
        switch self {
        case let .unsupportedSchema(version):
            return "Версия схемы настроек \(version) не поддерживается."
        case let .migrationMissing(version):
            return "Нет миграции настроек с версии \(version)."
        case let .decode(message):
            return "Не удалось прочитать настройки: \(message)"
        case let .invalid(issues):
            return "Некорректные настройки: " + issues.joined(separator: "; ")
        }
    }
}

extension AppSettings {
    func validate(against catalog: ComponentCatalog) -> [SettingsIssue] {
        var issues: [SettingsIssue] = []

        if schemaVersion != Self.currentSchemaVersion {
            issues.append(
                SettingsIssue(
                    field: "schemaVersion",
                    message: "Ожидается \(Self.currentSchemaVersion), получено \(schemaVersion)"
                )
            )
        }

        if downloadDirectory.trimmingCharacters(in: .whitespaces).isEmpty {
            issues.append(
                SettingsIssue(field: "downloadDirectory", message: "Каталог загрузок не выбран")
            )
        } else if !downloadDirectory.hasPrefix("/") {
            issues.append(
                SettingsIssue(field: "downloadDirectory", message: "Нужен абсолютный путь")
            )
        }

        var seenMedia: Set<String> = []
        for (index, path) in mediaDirectories.enumerated() {
            let field = "mediaDirectories[\(index)]"
            if path.trimmingCharacters(in: .whitespaces).isEmpty {
                issues.append(SettingsIssue(field: field, message: "Пустой путь"))
            } else if !path.hasPrefix("/") {
                issues.append(SettingsIssue(field: field, message: "Нужен абсолютный путь"))
            }
            if !seenMedia.insert(path).inserted {
                issues.append(SettingsIssue(field: field, message: "Путь повторяется"))
            }
        }

        var usedPorts: [Int: String] = [:]
        for (component, port) in ports {
            if !catalog.contains(ComponentID(component)) {
                issues.append(
                    SettingsIssue(field: "ports.\(component)", message: "Неизвестный компонент")
                )
            }
            if Port(port) == nil {
                issues.append(
                    SettingsIssue(
                        field: "ports.\(component)",
                        message: "Порт \(port) вне диапазона 1...65535"
                    )
                )
            } else if let owner = usedPorts[port] {
                issues.append(
                    SettingsIssue(
                        field: "ports.\(component)",
                        message: "Порт \(port) уже назначен компоненту \(owner)"
                    )
                )
            } else {
                usedPorts[port] = component
            }
        }

        for component in autoStart.keys where !catalog.contains(ComponentID(component)) {
            issues.append(
                SettingsIssue(field: "autoStart.\(component)", message: "Неизвестный компонент")
            )
        }
        for component in componentConfigDirectories.keys
        where !catalog.contains(ComponentID(component)) {
            issues.append(
                SettingsIssue(
                    field: "componentConfigDirectories.\(component)",
                    message: "Неизвестный компонент"
                )
            )
        }
        for (component, path) in componentConfigDirectories
        where !path.hasPrefix("/") {
            issues.append(
                SettingsIssue(
                    field: "componentConfigDirectories.\(component)",
                    message: "Нужен абсолютный путь"
                )
            )
        }

        if logging.maxFileSizeBytes < 1024 {
            issues.append(
                SettingsIssue(
                    field: "logging.maxFileSizeBytes",
                    message: "Минимальный размер файла лога — 1 КБ"
                )
            )
        }
        if logging.maxFiles < 1 {
            issues.append(
                SettingsIssue(field: "logging.maxFiles", message: "Нужен хотя бы один файл лога")
            )
        }

        for component in network.lanComponents {
            if !catalog.contains(ComponentID(component)) {
                issues.append(
                    SettingsIssue(
                        field: "network.lanComponents",
                        message: "Неизвестный компонент \(component)"
                    )
                )
            } else if !["jellyfin", "seerr"].contains(component) {
                issues.append(
                    SettingsIssue(
                        field: "network.lanComponents",
                        message: "Компонент \(component) нельзя выставлять в локальную сеть"
                    )
                )
            }
        }

        for component in updates.autoUpdateComponents
        where !catalog.contains(ComponentID(component)) {
            issues.append(
                SettingsIssue(
                    field: "updates.autoUpdateComponents",
                    message: "Неизвестный компонент \(component)"
                )
            )
        }

        return issues
    }

    /// Checks that user-selected directories can actually be written.
    func validatePaths(createIfNeeded: Bool = true) throws {
        if !downloadDirectory.isEmpty {
            try DataLayout.validateWritableDirectory(
                URL(fileURLWithPath: downloadDirectory, isDirectory: true),
                createIfNeeded: createIfNeeded
            )
        }
        for path in mediaDirectories where !path.isEmpty {
            try DataLayout.validateWritableDirectory(
                URL(fileURLWithPath: path, isDirectory: true),
                createIfNeeded: createIfNeeded
            )
        }
    }
}
