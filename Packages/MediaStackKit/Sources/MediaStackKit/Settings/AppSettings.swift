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

    /// Уровни, отображаемые для заданного минимального уровня. Настройка
    /// `warning` показывает ошибки и предупреждения, а `debug` — всё.
    static func visible(upTo level: LogLevel) -> Set<LogLevel> {
        Set(allCases.filter { $0 <= level })
    }
}

struct LoggingSettings: Codable, Sendable, Equatable {
    var level: LogLevel
    var maxFileSizeBytes: Int
    var maxFiles: Int
    var redactSecrets: Bool

    init(
        level: LogLevel = .warning,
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
    /// В локальную сеть могут выставляться только пользовательские сервисы;
    /// внутренние API остаются на loopback.
    var lanComponents: [String]

    init(allowLANAccess: Bool = false, lanComponents: [String] = ["jellyfin", "seerr"]) {
        self.allowLANAccess = allowLANAccess
        self.lanComponents = lanComponents
    }
}

/// Исходящий прокси для браузерного движка солвера и, когда явно включён,
/// для запросов метаданных Jellyfin и Radarr. Пароль намеренно отсутствует:
/// он хранится в Keychain.
struct ProxySettings: Codable, Sendable, Equatable {
    /// Компоненты, чьи исходящие запросы за метаданными могут идти через
    /// прокси. Пользователь включает их поштучно; остальные сохраняют
    /// прямое соединение.
    static let metadataComponentIDs = ["jellyfin", "radarr", "sonarr"]

    var enabled: Bool
    var server: String
    var username: String
    /// Выбранные компоненты (подмножество `metadataComponentIDs`), которые
    /// ходят в TMDb/TVDB через прокси.
    var metadataComponents: [String]
    /// Дополнительные хосты, домены или диапазоны CIDR через запятую,
    /// которые должны миновать прокси; дописываются к стандартному списку
    /// локальных и частных адресов.
    var bypassHosts: String

    init(
        enabled: Bool = false,
        server: String = "",
        username: String = "",
        metadataComponents: [String] = [],
        bypassHosts: String = ""
    ) {
        self.enabled = enabled
        self.server = server
        self.username = username
        self.metadataComponents = metadataComponents
        self.bypassHosts = bypassHosts
    }

    /// Возвращает нормализованные замечания по полям прокси.
    /// `AppSettings.validate` выдаёт их с именами полей `proxy.server`
    /// и `proxy.username`.
    func validate() -> [(field: String, message: String)] {
        guard enabled else { return [] }

        var issues: [(field: String, message: String)] = []
        let address = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowedSchemes = ["http", "https", "socks5"]

        if address.isEmpty {
            issues.append((
                "proxy.server",
                MSLocalization.text(
                    "Укажите адрес прокси в формате http://host:port",
                    "Enter the proxy address in the http://host:port format"
                )
            ))
        } else if let components = URLComponents(string: address) {
            let scheme = components.scheme?.lowercased() ?? ""
            if !allowedSchemes.contains(scheme) {
                issues.append((
                    "proxy.server",
                    MSLocalization.text(
                        "Поддерживаются схемы http, https и socks5",
                        "Supported schemes are http, https and socks5"
                    )
                ))
            }
            if components.user != nil || components.password != nil {
                issues.append((
                    "proxy.server",
                    MSLocalization.text(
                        "Логин и пароль укажите в отдельных полях, а не в адресе",
                        "Enter the username and password in separate fields, not in the address"
                    )
                ))
            }
            if let host = components.host, host.isEmpty {
                issues.append((
                    "proxy.server",
                    MSLocalization.text("В адресе нет хоста", "The address has no host")
                ))
            } else if components.host == nil {
                issues.append((
                    "proxy.server",
                    MSLocalization.text("В адресе нет хоста", "The address has no host")
                ))
            }
            if let port = components.port {
                if Port(port) == nil {
                    issues.append((
                        "proxy.server",
                        MSLocalization.text(
                            "Порт должен быть в диапазоне 1...65535",
                            "The port must be in the 1...65535 range"
                        )
                    ))
                }
            } else {
                issues.append((
                    "proxy.server",
                    MSLocalization.text(
                        "Укажите порт прокси явно",
                        "Specify the proxy port explicitly"
                    )
                ))
            }
        } else {
            issues.append((
                "proxy.server",
                MSLocalization.text(
                    "Некорректный адрес прокси",
                    "Invalid proxy address"
                )
            ))
        }

        if username.rangeOfCharacter(from: .controlCharacters) != nil {
            issues.append((
                "proxy.username",
                MSLocalization.text(
                    "Имя пользователя содержит недопустимые символы",
                    "The username contains invalid characters"
                )
            ))
        }

        for component in metadataComponents
        where !Self.metadataComponentIDs.contains(component) {
            issues.append((
                "proxy.metadataComponents",
                MSLocalization.text(
                    "Неизвестный компонент \(component) для прокси метаданных",
                    "Unknown metadata proxy component \(component)"
                )
            ))
        }
        return issues
    }
}

/// Браузер для веб-интерфейса каждого компонента. `nil` означает браузер
/// по умолчанию в macOS.
struct BrowserSettings: Codable, Sendable, Equatable {
    var bundleIdentifier: String?

    init(bundleIdentifier: String? = nil) {
        self.bundleIdentifier = bundleIdentifier
    }
}

/// Где приложение показывается: в Dock или в меню баре. Храним как raw
/// value, чтобы неизвестное будущее значение деградировало к значению по
/// умолчанию, а не ломало весь файл настроек.
enum InterfaceMode: String, Codable, Sendable, CaseIterable {
    case dock
    case menuBar

    static let `default` = InterfaceMode.dock

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        // Терпим значение, записанное более новой версией приложения: всё
        // нераспознанное означает классическое поведение Dock вместо сбоя
        // загрузки.
        self = InterfaceMode(rawValue: raw) ?? .default
    }
}

/// Сохраняемые настройки приложения. Секреты здесь никогда не живут; они
/// хранятся в Keychain.
struct AppSettings: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 10

    var schemaVersion: Int
    var mediaDirectories: [String]
    var downloadDirectory: String
    var componentConfigDirectories: [String: String]
    var ports: [String: Int]
    var autoStart: [String: Bool]
    /// Запускаются ли компоненты сами при старте приложения. Покомпонентный
    /// `autoStart` решает, какие именно; здесь решается, запускать ли при
    /// старте вообще хоть какие-то.
    var startComponentsAtLaunch: Bool
    /// Намерение зарегистрировать приложение как login item. Источник истины
    /// для фактического состояния — системная регистрация, и показывается
    /// она отдельно.
    var launchAtLogin: Bool
    /// Где живёт приложение: в Dock (по умолчанию) или в меню баре.
    /// Применяется при сохранении, а не при следующем запуске.
    var interfaceMode: InterfaceMode
    var logging: LoggingSettings
    var updates: UpdateSettings
    var network: NetworkSettings
    var proxy: ProxySettings
    var browser: BrowserSettings

    init(
        schemaVersion: Int = AppSettings.currentSchemaVersion,
        mediaDirectories: [String] = [],
        downloadDirectory: String = "",
        componentConfigDirectories: [String: String] = [:],
        ports: [String: Int] = [:],
        autoStart: [String: Bool] = [:],
        startComponentsAtLaunch: Bool = true,
        launchAtLogin: Bool = false,
        interfaceMode: InterfaceMode = .default,
        logging: LoggingSettings = LoggingSettings(),
        updates: UpdateSettings = UpdateSettings(),
        network: NetworkSettings = NetworkSettings(),
        proxy: ProxySettings = ProxySettings(),
        browser: BrowserSettings = BrowserSettings()
    ) {
        self.schemaVersion = schemaVersion
        self.mediaDirectories = mediaDirectories
        self.downloadDirectory = downloadDirectory
        self.componentConfigDirectories = componentConfigDirectories
        self.ports = ports
        self.autoStart = autoStart
        self.startComponentsAtLaunch = startComponentsAtLaunch
        self.launchAtLogin = launchAtLogin
        self.interfaceMode = interfaceMode
        self.logging = logging
        self.updates = updates
        self.network = network
        self.proxy = proxy
        self.browser = browser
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

    /// Запускает ли старт приложения компоненты самостоятельно.
    ///
    /// При первом запуске они всегда стартуют — последний шаг онбординга
    /// показывает работающие серверы, поэтому почтить настройку там значило
    /// бы заявить о готовности, которой нет. Дальше решает настройка.
    func startsComponentsOnLaunch(onboardingCompleted: Bool) -> Bool {
        !onboardingCompleted || startComponentsAtLaunch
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
            return MSLocalization.text(
                "Версия схемы настроек \(version) не поддерживается.",
                "Settings schema version \(version) is not supported."
            )
        case let .migrationMissing(version):
            return MSLocalization.text(
                "Нет миграции настроек с версии \(version).",
                "No settings migration from version \(version)."
            )
        case let .decode(message):
            return MSLocalization.text(
                "Не удалось прочитать настройки: \(message)",
                "Failed to read settings: \(message)"
            )
        case let .invalid(issues):
            return MSLocalization.text(
                "Некорректные настройки: ",
                "Invalid settings: "
            ) + issues.joined(separator: "; ")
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
                    message: MSLocalization.text(
                        "Ожидается \(Self.currentSchemaVersion), получено \(schemaVersion)",
                        "Expected \(Self.currentSchemaVersion), got \(schemaVersion)"
                    )
                )
            )
        }

        if downloadDirectory.trimmingCharacters(in: .whitespaces).isEmpty {
            issues.append(
                SettingsIssue(field: "downloadDirectory", message: MSLocalization.text(
                        "Каталог загрузок не выбран",
                        "Download directory is not selected"
                    ))
            )
        } else if !downloadDirectory.hasPrefix("/") {
            issues.append(
                SettingsIssue(field: "downloadDirectory", message: MSLocalization.text("Нужен абсолютный путь", "An absolute path is required"))
            )
        }

        var seenMedia: Set<String> = []
        for (index, path) in mediaDirectories.enumerated() {
            let field = "mediaDirectories[\(index)]"
            if path.trimmingCharacters(in: .whitespaces).isEmpty {
                issues.append(SettingsIssue(field: field, message: MSLocalization.text("Пустой путь", "Empty path")))
            } else if !path.hasPrefix("/") {
                issues.append(SettingsIssue(field: field, message: MSLocalization.text("Нужен абсолютный путь", "An absolute path is required")))
            }
            if !seenMedia.insert(path).inserted {
                issues.append(SettingsIssue(field: field, message: MSLocalization.text("Путь повторяется", "Duplicate path")))
            }
        }

        var usedPorts: [Int: String] = [:]
        for (component, port) in ports {
            if !catalog.contains(ComponentID(component)) {
                issues.append(
                    SettingsIssue(field: "ports.\(component)", message: MSLocalization.text("Неизвестный компонент", "Unknown component"))
                )
            }
            if Port(port) == nil {
                issues.append(
                    SettingsIssue(
                        field: "ports.\(component)",
                        message: MSLocalization.text(
                            "Порт \(port) вне диапазона 1...65535",
                            "Port \(port) is outside 1...65535"
                        )
                    )
                )
            } else if let owner = usedPorts[port] {
                issues.append(
                    SettingsIssue(
                        field: "ports.\(component)",
                        message: MSLocalization.text(
                            "Порт \(port) уже назначен компоненту \(owner)",
                            "Port \(port) is already assigned to \(owner)"
                        )
                    )
                )
            } else {
                usedPorts[port] = component
            }
        }

        for component in autoStart.keys where !catalog.contains(ComponentID(component)) {
            issues.append(
                SettingsIssue(field: "autoStart.\(component)", message: MSLocalization.text("Неизвестный компонент", "Unknown component"))
            )
        }
        for component in componentConfigDirectories.keys
        where !catalog.contains(ComponentID(component)) {
            issues.append(
                SettingsIssue(
                    field: "componentConfigDirectories.\(component)",
                    message: MSLocalization.text("Неизвестный компонент", "Unknown component")
                )
            )
        }
        for (component, path) in componentConfigDirectories
        where !path.hasPrefix("/") {
            issues.append(
                SettingsIssue(
                    field: "componentConfigDirectories.\(component)",
                    message: MSLocalization.text("Нужен абсолютный путь", "An absolute path is required")
                )
            )
        }

        if logging.maxFileSizeBytes < 1024 {
            issues.append(
                SettingsIssue(
                    field: "logging.maxFileSizeBytes",
                    message: MSLocalization.text(
                        "Минимальный размер файла лога — 1 КБ",
                        "Minimum log file size is 1 KB"
                    )
                )
            )
        }
        if logging.maxFiles < 1 {
            issues.append(
                SettingsIssue(field: "logging.maxFiles", message: MSLocalization.text(
                        "Нужен хотя бы один файл лога",
                        "At least one log file is required"
                    ))
            )
        }

        for issue in proxy.validate() {
            issues.append(SettingsIssue(field: issue.field, message: issue.message))
        }

        for component in network.lanComponents {
            if !catalog.contains(ComponentID(component)) {
                issues.append(
                    SettingsIssue(
                        field: "network.lanComponents",
                        message: MSLocalization.text(
                            "Неизвестный компонент \(component)",
                            "Unknown component \(component)"
                        )
                    )
                )
            } else if component == "solver"
                        || catalog.manifest(for: ComponentID(component))?.webPath == nil {
                issues.append(
                    SettingsIssue(
                        field: "network.lanComponents",
                        message: MSLocalization.text(
                            "Компонент \(component) нельзя выставлять в локальную сеть",
                            "\(component) cannot be exposed to the local network"
                        )
                    )
                )
            }
        }

        for component in updates.autoUpdateComponents
        where !catalog.contains(ComponentID(component)) {
            issues.append(
                SettingsIssue(
                    field: "updates.autoUpdateComponents",
                    message: MSLocalization.text(
                            "Неизвестный компонент \(component)",
                            "Unknown component \(component)"
                        )
                )
            )
        }

        return issues
    }

    /// Проверяет, что выбранные пользователем каталоги действительно
    /// доступны на запись.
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
