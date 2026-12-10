import Foundation

/// Keychain keys used by provisioning. Keeping them in one place prevents
/// typos and makes the secret inventory auditable.
enum ProvisioningSecretKey {
    static let jellyfinAdminPassword = "provisioning.jellyfin.adminPassword"
    static let jellyfinAPIKey = "provisioning.jellyfin.apiKey"
    static let sonarrAPIKey = "provisioning.sonarr.apiKey"
    static let radarrAPIKey = "provisioning.radarr.apiKey"
    static let prowlarrAPIKey = "provisioning.prowlarr.apiKey"
    static let bazarrAPIKey = "provisioning.bazarr.apiKey"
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
        transmissionPassword,
        seerrAPIKey,
        solverProxyPassword,
    ]
}

/// Accounts created automatically for components whose web UI requires a
/// login. The app must be able to show these to the person: otherwise opening
/// Transmission or Jellyfin leads to a password prompt with no known answer.
enum ProvisioningAccount {
    static let jellyfinUsername = "admin"
    static let transmissionUsername = "mediastack"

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

/// Generates and remembers component secrets.
struct SecretProvisioner: Sendable {
    let store: any SecretStore

    func value(_ key: String) throws -> String? {
        try store.secret(for: key)
    }

    /// Returns the stored secret or generates, persists and returns a new one.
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

/// Resolves the media and download locations used by provisioning. The app
/// keeps working without a user-selected directory by falling back to a
/// writable location under Application Support.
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

/// Snapshot used both by the pre-spawn configuration hook and the provisioning
/// steps. One instance lives for the lifetime of the app.
struct ComponentPreparation: Sendable {
    let catalog: ComponentCatalog
    let layout: DataLayout
    let settings: AppSettings
    let secrets: SecretProvisioner

    func port(for id: ComponentID) -> Int {
        if let configured = settings.ports[id.rawValue] { return configured }
        return catalog.manifest(for: id)?.defaultPort ?? 0
    }

    /// Writes configuration that must exist before the process starts.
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
                values: .init(port: port, apiKey: key)
            )
        case "radarr":
            let key = try secrets.ensure(ProvisioningSecretKey.radarrAPIKey)
            try ServarrConfigFile.ensure(
                dataDirectory: layout.dataDirectory(id),
                values: .init(port: port, apiKey: key)
            )
        case "prowlarr":
            let key = try secrets.ensure(ProvisioningSecretKey.prowlarrAPIKey)
            try ServarrConfigFile.ensure(
                dataDirectory: layout.dataDirectory(id),
                values: .init(port: port, apiKey: key)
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
                    username: "mediastack",
                    password: password
                )
            )
        case "bazarr":
            // Bazarr reads Sonarr/Radarr credentials during boot, so they must
            // exist before the first spawn. Only the language profile is added
            // later through the API (it lives in Bazarr's database).
            let bazarrKey = try secrets.ensure(ProvisioningSecretKey.bazarrAPIKey)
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
                )
            )
        default:
            break
        }
    }
}
