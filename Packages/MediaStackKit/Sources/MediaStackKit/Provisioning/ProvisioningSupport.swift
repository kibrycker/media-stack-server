import Foundation

/// Ключи Keychain, используемые провижинингом. Хранение их в одном месте
/// предотвращает опечатки и делает инвентарь секретов проверяемым.
enum ProvisioningSecretKey {
    static let jellyfinAdminPassword = "provisioning.jellyfin.adminPassword"
    static let jellyfinAPIKey = "provisioning.jellyfin.apiKey"
    static let sonarrAPIKey = "provisioning.sonarr.apiKey"
    static let radarrAPIKey = "provisioning.radarr.apiKey"
    static let prowlarrAPIKey = "provisioning.prowlarr.apiKey"
    static let bazarrAPIKey = "provisioning.bazarr.apiKey"
    static let bazarrPassword = "provisioning.bazarr.password"
    static let servarrPassword = "provisioning.servarr.password"
    static let transmissionPassword = "provisioning.transmission.password"
    static let seerrAPIKey = "provisioning.seerr.apiKey"
    static let solverProxyPassword = "provisioning.solver.proxyPassword"

    static let all = [
        jellyfinAdminPassword,
        jellyfinAPIKey,
        sonarrAPIKey,
        radarrAPIKey,
        prowlarrAPIKey,
        bazarrAPIKey,
        bazarrPassword,
        servarrPassword,
        transmissionPassword,
        seerrAPIKey,
        solverProxyPassword,
    ]

    /// Ключи, создаваемые при провижининге `id` и удаляемые вместе с его
    /// данными.
    ///
    /// Осознанный белый список, а не совпадение по префиксу (design.md,
    /// решение 6): общие ключи — `servarrPassword`, `solverProxyPassword` —
    /// обслуживают несколько компонентов и никогда не возвращаются, потому
    /// что их удаление сломало бы соседей. У компонентов, для которых записи
    /// ещё нет, нет и собственных одноразовых секретов.
    static func owned(by id: ComponentID) -> [String] {
        switch id.rawValue {
        case "jellyfin":
            [jellyfinAdminPassword, jellyfinAPIKey]
        default:
            []
        }
    }
}

/// Учётные записи, автоматически создаваемые для компонентов, чей
/// веб-интерфейс требует входа. Приложение должно уметь показывать их
/// человеку: иначе открытие Transmission или Jellyfin приведёт к запросу
/// пароля без известного ответа.
enum ProvisioningAccount {
    static let jellyfinUsername = "admin"
    static let transmissionUsername = "mediastack"
    static let bazarrUsername = "admin"
    static let servarrUsername = "admin"

    struct WebAccess: Sendable, Equatable {
        let username: String
        let secretKey: String
    }

    static func webAccess(for id: ComponentID) -> WebAccess? {
        switch id.rawValue {
        case "jellyfin":
            WebAccess(
                username: jellyfinUsername,
                secretKey: ProvisioningSecretKey.jellyfinAdminPassword
            )
        case "transmission":
            WebAccess(
                username: transmissionUsername,
                secretKey: ProvisioningSecretKey.transmissionPassword
            )
        case "bazarr":
            WebAccess(
                username: bazarrUsername,
                secretKey: ProvisioningSecretKey.bazarrPassword
            )
        case "radarr", "sonarr", "prowlarr":
            // Имеет смысл, только когда провижининг создал учётную запись,
            // одновременно открывая компонент для локальной сети. До этого
            // в Keychain нет секрета, и интерфейс не показывает строку.
            WebAccess(
                username: servarrUsername,
                secretKey: ProvisioningSecretKey.servarrPassword
            )
        default:
            nil
        }
    }
}

enum ProvisioningSecretError: Error, LocalizedError {
    case missing(String)

    var errorDescription: String? {
        switch self {
        case let .missing(key):
            return MSLocalization.text(
                "Секрет \(key) отсутствует в Keychain",
                "Secret \(key) is missing from the Keychain"
            )
        }
    }
}

/// Генерирует и запоминает секреты компонентов.
struct SecretProvisioner: Sendable {
    let store: any SecretStore

    func value(_ key: String) throws -> String? {
        try store.secret(for: key)
    }

    /// Возвращает сохранённый секрет или генерирует, сохраняет и возвращает
    /// новый.
    func ensure(_ key: String, kind: Kind = .hex32) throws -> String {
        if let existing = try store.secret(for: key), !existing.isEmpty {
            return existing
        }
        let value: String
        switch kind {
        case .hex32:
            value = Self.randomHex(bytes: 16)
        case .password:
            value = Self.randomPassword(length: 24)
        }
        try store.setSecret(value, for: key)
        return value
    }

    enum Kind {
        case hex32
        case password
    }

    private static func randomHex(bytes: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<bytes).map { _ in
            String(format: "%02x", UInt8.random(in: 0...255, using: &generator))
        }.joined()
    }

    private static func randomPassword(length: Int) -> String {
        let alphabet = Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in alphabet.randomElement(using: &generator)! })
    }
}

/// Определяет расположения медиа и загрузок, используемые провижинингом.
/// Приложение продолжает работать и без выбранного пользователем каталога,
/// выбирая доступное для записи место в Application Support.
struct ProvisioningPaths: Sendable {
    let movies: URL
    let tv: URL
    let downloads: URL
    let extraLibraries: [URL]

    init(settings: AppSettings, layout: DataLayout) {
        let mediaRoot: URL
        let extra: [URL]
        if let first = settings.mediaDirectories.first(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }) {
            mediaRoot = URL(fileURLWithPath: first, isDirectory: true)
            extra = settings.mediaDirectories
                .drop(while: { $0 != first })
                .dropFirst()
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .map { URL(fileURLWithPath: $0, isDirectory: true) }
        } else {
            mediaRoot = layout.applicationSupport
                .appendingPathComponent("media", isDirectory: true)
            extra = []
        }
        self.movies = mediaRoot.appendingPathComponent("Movies", isDirectory: true)
        self.tv = mediaRoot.appendingPathComponent("TV", isDirectory: true)
        self.extraLibraries = extra
        if settings.downloadDirectory.isEmpty {
            self.downloads = layout.applicationSupport
                .appendingPathComponent("downloads", isDirectory: true)
        } else {
            self.downloads = URL(
                fileURLWithPath: settings.downloadDirectory,
                isDirectory: true
            )
        }
    }

    func createDirectories() throws {
        let fileManager = FileManager.default
        for directory in [movies, tv, downloads] + extraLibraries {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
    }
}

/// Снимок, используемый и хуком конфигурации перед запуском процесса, и
/// шагами провижининга. Один экземпляр живёт весь срок жизни приложения.
struct ComponentPreparation: Sendable {
    let catalog: ComponentCatalog
    let layout: DataLayout
    let settings: AppSettings
    let secrets: SecretProvisioner

    func port(for id: ComponentID) -> Int {
        if let configured = settings.ports[id.rawValue] { return configured }
        return catalog.manifest(for: id)?.defaultPort ?? 0
    }

    /// Открыл ли пользователь этот компонент явно для локальной сети.
    func isExposedToLAN(_ id: ComponentID) -> Bool {
        settings.network.allowLANAccess
            && settings.network.lanComponents.contains(id.rawValue)
    }

    /// Приложение Servarr привязывается ко всем интерфейсам только после
    /// активации собственного входа. Чистый `config.xml` запускается без
    /// аутентификации, поэтому первое открытие для LAN оставляет порт на
    /// loopback, пока провижининг не создаст учётную запись.
    func servarrBindAddress(for id: ComponentID) -> String {
        guard isExposedToLAN(id),
              let state = ServarrConfigFile.state(in: layout.dataDirectory(id)),
              ServarrConfigFile.hasWorkingAuthentication(state) else {
            return "127.0.0.1"
        }
        return "*"
    }

    /// Записывает конфигурацию, которая должна существовать до запуска
    /// процесса.
    func prepare(_ id: ComponentID, port: Int) throws {
        let paths = ProvisioningPaths(settings: settings, layout: layout)
        try paths.createDirectories()
        try layout.createComponentDirectories(id)

        switch id.rawValue {
        case "jellyfin":
            try JellyfinNetworkFile(
                fileURL: JellyfinNetworkFile.url(
                    in: layout.configDirectory(id)
                )
            ).ensure(port: port)
        case "sonarr":
            let key = try secrets.ensure(ProvisioningSecretKey.sonarrAPIKey)
            try ServarrConfigFile.ensure(
                dataDirectory: layout.dataDirectory(id),
                values: .init(
                    port: port,
                    apiKey: key,
                    bindAddress: servarrBindAddress(for: id)
                )
            )
        case "radarr":
            let key = try secrets.ensure(ProvisioningSecretKey.radarrAPIKey)
            try ServarrConfigFile.ensure(
                dataDirectory: layout.dataDirectory(id),
                values: .init(
                    port: port,
                    apiKey: key,
                    bindAddress: servarrBindAddress(for: id)
                )
            )
        case "prowlarr":
            let key = try secrets.ensure(ProvisioningSecretKey.prowlarrAPIKey)
            try ServarrConfigFile.ensure(
                dataDirectory: layout.dataDirectory(id),
                values: .init(
                    port: port,
                    apiKey: key,
                    bindAddress: servarrBindAddress(for: id)
                )
            )
        case "transmission":
            let password = try secrets.ensure(
                ProvisioningSecretKey.transmissionPassword,
                kind: .password
            )
            let peerPort = port <= 55413 ? port + 10_000 : 51_413
            try TransmissionSettingsFile(
                fileURL: TransmissionSettingsFile.url(
                    configDirectory: layout.configDirectory(id)
                )
            ).ensure(
                .init(
                    rpcPort: port,
                    peerPort: peerPort,
                    downloadDirectory: paths.downloads.path,
                    username: ProvisioningAccount.transmissionUsername,
                    password: password,
                    rpcBindAddress: isExposedToLAN(id) ? "0.0.0.0" : "127.0.0.1"
                )
            )
        case "bazarr":
            // Bazarr читает учётные данные Sonarr/Radarr при загрузке,
            // поэтому они должны существовать до первого запуска. Только
            // языковой профиль добавляется позже через API (он живёт в базе
            // данных Bazarr).
            let bazarrKey = try secrets.ensure(ProvisioningSecretKey.bazarrAPIKey)
            let bazarrPassword = try secrets.ensure(
                ProvisioningSecretKey.bazarrPassword,
                kind: .password
            )
            let sonarrKey = try secrets.ensure(ProvisioningSecretKey.sonarrAPIKey)
            let radarrKey = try secrets.ensure(ProvisioningSecretKey.radarrAPIKey)
            try BazarrConfigFile(
                fileURL: BazarrConfigFile.url(
                    dataDirectory: layout.dataDirectory(id)
                )
            ).ensure(
                apiKey: bazarrKey,
                sonarr: .init(
                    port: self.port(for: ComponentID("sonarr")),
                    apiKey: sonarrKey
                ),
                radarr: .init(
                    port: self.port(for: ComponentID("radarr")),
                    apiKey: radarrKey
                ),
                ip: isExposedToLAN(id) ? "0.0.0.0" : "127.0.0.1",
                auth: .init(
                    username: ProvisioningAccount.bazarrUsername,
                    passwordHash: BazarrConfigFile.passwordHash(bazarrPassword)
                )
            )
        default:
            break
        }
    }
}
