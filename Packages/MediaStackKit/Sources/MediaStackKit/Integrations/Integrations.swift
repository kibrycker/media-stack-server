import Foundation

/// One first-class connection the app owns and can verify or repair.
///
/// Links are declared once here and referenced by the provisioning plan through
/// `stepID`. The UI can therefore show a per-link state without knowing how a
/// particular component stores its configuration.
struct IntegrationLink: Sendable, Identifiable, Hashable {
    enum Kind: String, Sendable {
        case libraries
        case downloadClient
        case application
        case indexerProxy
        case arrConnection
        case mediaServer
    }

    let id: String
    let kind: Kind
    let title: String
    let source: ComponentID
    let target: ComponentID?
    /// Component whose plan contains the restoring step.
    let owner: ComponentID
    let stepID: String
}

enum IntegrationState: Sendable, Equatable {
    case ok
    case broken(String)
    case unknown(String)

    var isBroken: Bool {
        if case .broken = self { return true }
        return false
    }
}

struct IntegrationCheck: Sendable, Identifiable, Equatable {
    let link: IntegrationLink
    let state: IntegrationState

    var id: String { link.id }
}

/// Static description of every app-managed connection.
struct IntegrationMap: Sendable {
    let links: [IntegrationLink]

    init() {
        let sonarr = ComponentID("sonarr")
        let radarr = ComponentID("radarr")
        let prowlarr = ComponentID("prowlarr")
        let bazarr = ComponentID("bazarr")
        let seerr = ComponentID("seerr")
        let jellyfin = ComponentID("jellyfin")
        let transmission = ComponentID("transmission")
        let solver = ComponentID("solver")

        links = [
            IntegrationLink(
                id: "jellyfin.libraries",
                kind: .libraries,
                title: "Библиотеки Jellyfin",
                source: jellyfin,
                target: nil,
                owner: jellyfin,
                stepID: "jellyfin.libraries"
            ),
            IntegrationLink(
                id: "sonarr.transmission",
                kind: .downloadClient,
                title: "Sonarr → Transmission",
                source: sonarr,
                target: transmission,
                owner: sonarr,
                stepID: "sonarr.download-client"
            ),
            IntegrationLink(
                id: "radarr.transmission",
                kind: .downloadClient,
                title: "Radarr → Transmission",
                source: radarr,
                target: transmission,
                owner: radarr,
                stepID: "radarr.download-client"
            ),
            IntegrationLink(
                id: "prowlarr.sonarr",
                kind: .application,
                title: "Prowlarr → Sonarr",
                source: prowlarr,
                target: sonarr,
                owner: prowlarr,
                stepID: "prowlarr.applications"
            ),
            IntegrationLink(
                id: "prowlarr.radarr",
                kind: .application,
                title: "Prowlarr → Radarr",
                source: prowlarr,
                target: radarr,
                owner: prowlarr,
                stepID: "prowlarr.applications"
            ),
            IntegrationLink(
                id: "prowlarr.solver",
                kind: .indexerProxy,
                title: "Prowlarr → решатель Cloudflare",
                source: prowlarr,
                target: solver,
                owner: prowlarr,
                stepID: "prowlarr.solver-proxy"
            ),
            IntegrationLink(
                id: "bazarr.sonarr",
                kind: .arrConnection,
                title: "Bazarr → Sonarr",
                source: bazarr,
                target: sonarr,
                owner: bazarr,
                stepID: "bazarr.connections"
            ),
            IntegrationLink(
                id: "bazarr.radarr",
                kind: .arrConnection,
                title: "Bazarr → Radarr",
                source: bazarr,
                target: radarr,
                owner: bazarr,
                stepID: "bazarr.connections"
            ),
            IntegrationLink(
                id: "seerr.jellyfin",
                kind: .mediaServer,
                title: "Seerr → Jellyfin",
                source: seerr,
                target: jellyfin,
                owner: seerr,
                stepID: "seerr.jellyfin"
            ),
            IntegrationLink(
                id: "seerr.sonarr",
                kind: .arrConnection,
                title: "Seerr → Sonarr",
                source: seerr,
                target: sonarr,
                owner: seerr,
                stepID: "seerr.arr"
            ),
            IntegrationLink(
                id: "seerr.radarr",
                kind: .arrConnection,
                title: "Seerr → Radarr",
                source: seerr,
                target: radarr,
                owner: seerr,
                stepID: "seerr.arr"
            ),
            IntegrationLink(
                id: "transmission.rpc",
                kind: .downloadClient,
                title: "Transmission RPC и каталог загрузок",
                source: transmission,
                target: nil,
                owner: transmission,
                stepID: "transmission.rpc"
            ),
        ]
    }

    func link(id: String) -> IntegrationLink? {
        links.first { $0.id == id }
    }
}

/// Verifies the live state of every declared link against the running services.
struct IntegrationInspector: Sendable {
    let preparation: ComponentPreparation
    let map: IntegrationMap

    init(preparation: ComponentPreparation, map: IntegrationMap = IntegrationMap()) {
        self.preparation = preparation
        self.map = map
    }

    func checkAll() async -> [IntegrationCheck] {
        var checks: [IntegrationCheck] = []
        for link in map.links {
            checks.append(IntegrationCheck(link: link, state: await check(link)))
        }
        return checks
    }

    func check(_ link: IntegrationLink) async -> IntegrationState {
        do {
            switch link.id {
            case "jellyfin.libraries":
                return try await checkJellyfinLibraries()
            case "transmission.rpc":
                return try await checkTransmission()
            case "sonarr.transmission":
                return try await checkDownloadClient(.sonarr)
            case "radarr.transmission":
                return try await checkDownloadClient(.radarr)
            case "prowlarr.sonarr":
                return try await checkProwlarrApplication(target: .sonarr)
            case "prowlarr.radarr":
                return try await checkProwlarrApplication(target: .radarr)
            case "prowlarr.solver":
                return try await checkProwlarrProxy()
            case "bazarr.sonarr":
                return try await checkBazarr(target: .sonarr)
            case "bazarr.radarr":
                return try await checkBazarr(target: .radarr)
            case "seerr.jellyfin":
                return try await checkSeerrJellyfin()
            case "seerr.sonarr":
                return try await checkSeerrArr(target: .sonarr)
            case "seerr.radarr":
                return try await checkSeerrArr(target: .radarr)
            default:
                return .unknown("Нет проверки для связи \(link.id)")
            }
        } catch {
            return .broken(error.localizedDescription)
        }
    }

    // MARK: - Checks

    private func checkJellyfinLibraries() async throws -> IntegrationState {
        guard let key = try preparation.secrets.value(
            ProvisioningSecretKey.jellyfinAPIKey
        ) else {
            return .broken("API-ключ Jellyfin отсутствует")
        }
        let client = JellyfinClient(port: preparation.port(for: ComponentID("jellyfin")))
        let libraries = try await client.libraries(apiKey: key)
        let paths = ProvisioningPaths(
            settings: preparation.settings,
            layout: preparation.layout
        )
        let expected = [
            ("Movies", paths.movies.path),
            ("TV", paths.tv.path),
        ]
        for (name, path) in expected {
            guard let library = libraries.first(where: {
                $0["Name"]?.stringValue == name
            }) else {
                return .broken("Библиотека \(name) отсутствует")
            }
            let locations = library["Locations"]?.arrayValue?
                .compactMap(\.stringValue) ?? []
            guard locations.contains(path) else {
                return .broken("Библиотека \(name) указывает на \(locations.joined(separator: ", "))")
            }
        }
        return .ok
    }

    private func checkTransmission() async throws -> IntegrationState {
        guard let password = try preparation.secrets.value(
            ProvisioningSecretKey.transmissionPassword
        ) else {
            return .broken("Пароль Transmission отсутствует")
        }
        let client = TransmissionClient(
            port: preparation.port(for: ComponentID("transmission")),
            username: "mediastack",
            password: password
        )
        let session = try await client.sessionGet()
        let paths = ProvisioningPaths(
            settings: preparation.settings,
            layout: preparation.layout
        )
        if session["download-dir"]?.stringValue != paths.downloads.path {
            return .broken(
                "Каталог загрузок: \(session["download-dir"]?.stringValue ?? "не задан")"
            )
        }
        return .ok
    }

    private func checkDownloadClient(_ kind: ServarrKind) async throws -> IntegrationState {
        guard let key = try preparation.secrets.value(secretKey(for: kind)) else {
            return .broken("API-ключ \(kind.displayName) отсутствует")
        }
        let client = ServarrClient(
            kind: kind,
            port: preparation.port(for: ComponentID(kind.rawValue)),
            apiKey: key
        )
        let clients = try await client.downloadClients()
        guard let transmission = clients.first(where: {
            $0["implementation"]?.stringValue == "Transmission"
        }) else {
            return .broken("Клиент Transmission не добавлен")
        }
        let port = transmission.fieldValue(named: "port")?.intValue
        let expected = preparation.port(for: ComponentID("transmission"))
        if let port, port != expected {
            return .broken("Transmission настроен на порт \(port), ожидается \(expected)")
        }
        return .ok
    }

    private func checkProwlarrApplication(target: ServarrKind) async throws -> IntegrationState {
        guard let key = try preparation.secrets.value(
            ProvisioningSecretKey.prowlarrAPIKey
        ) else {
            return .broken("API-ключ Prowlarr отсутствует")
        }
        let client = ServarrClient(
            kind: .prowlarr,
            port: preparation.port(for: ComponentID("prowlarr")),
            apiKey: key
        )
        let applications = try await client.applications()
        guard let application = applications.first(where: {
            $0["name"]?.stringValue == target.displayName
        }) else {
            return .broken("Приложение \(target.displayName) не подключено")
        }
        let baseURL = application.fieldValue(named: "baseUrl")?.stringValue ?? ""
        let expected = "http://127.0.0.1:\(preparation.port(for: ComponentID(target.rawValue)))"
        guard baseURL.hasSuffix(":\(preparation.port(for: ComponentID(target.rawValue)))")
            || baseURL == expected else {
            return .broken("Prowlarr указывает на \(baseURL), ожидается \(expected)")
        }
        return .ok
    }

    private func checkProwlarrProxy() async throws -> IntegrationState {
        guard let key = try preparation.secrets.value(
            ProvisioningSecretKey.prowlarrAPIKey
        ) else {
            return .broken("API-ключ Prowlarr отсутствует")
        }
        let client = ServarrClient(
            kind: .prowlarr,
            port: preparation.port(for: ComponentID("prowlarr")),
            apiKey: key
        )
        let proxies = try await client.indexerProxies()
        guard let proxy = proxies.first(where: {
            $0["implementation"]?.stringValue == "FlareSolverr"
        }) else {
            return .broken("Прокси FlareSolverr не добавлен")
        }
        let host = proxy.fieldValue(named: "host")?.stringValue ?? ""
        let expected = ":\(preparation.port(for: ComponentID("solver")))"
        guard host.contains(expected) else {
            return .broken("Прокси указывает на \(host), ожидается порт \(expected.dropFirst())")
        }
        return .ok
    }

    private func checkBazarr(target: ServarrKind) async throws -> IntegrationState {
        guard let key = try preparation.secrets.value(
            ProvisioningSecretKey.bazarrAPIKey
        ) else {
            return .broken("API-ключ Bazarr отсутствует")
        }
        let client = BazarrClient(
            port: preparation.port(for: ComponentID("bazarr")),
            dataDirectory: preparation.layout.dataDirectory(ComponentID("bazarr"))
        )
        let settings = try await client.settings(apiKey: key)
        let section = target == .sonarr ? "sonarr" : "radarr"
        let enabled = settings["general"]?["use_\(section)"]?.boolValue ?? false
        guard enabled else {
            return .broken("Интеграция с \(target.displayName) отключена")
        }
        let port = settings[section]?["port"]?.intValue
        let expected = preparation.port(for: ComponentID(target.rawValue))
        if let port, port != expected {
            return .broken("Bazarr настроен на порт \(port), ожидается \(expected)")
        }
        let issues = try await client.health(apiKey: key)
        if let issue = issues.first?["issue"]?.stringValue {
            return .broken(issue)
        }
        return .ok
    }

    private func checkSeerrJellyfin() async throws -> IntegrationState {
        let client = SeerrClient(
            port: preparation.port(for: ComponentID("seerr")),
            dataDirectory: preparation.layout.dataDirectory(ComponentID("seerr"))
        )
        guard client.apiKey() != nil else {
            return .broken("Seerr не создал API-ключ")
        }
        let settings = try client.jellyfinSettings() ?? .null
        let host = settings["ip"]?.stringValue ?? ""
        guard !host.isEmpty else {
            return .broken("Jellyfin не подключён")
        }
        let port = settings["port"]?.intValue
        let expected = preparation.port(for: ComponentID("jellyfin"))
        if let port, port != expected {
            return .broken("Seerr настроен на порт \(port), ожидается \(expected)")
        }
        guard settings["apiKey"]?.stringValue?.isEmpty == false else {
            return .broken("Seerr не получил API-ключ Jellyfin")
        }
        return .ok
    }

    private func checkSeerrArr(target: ServarrKind) async throws -> IntegrationState {
        let client = SeerrClient(
            port: preparation.port(for: ComponentID("seerr")),
            dataDirectory: preparation.layout.dataDirectory(ComponentID("seerr"))
        )
        guard let apiKey = client.apiKey() else {
            return .broken("Seerr не создал API-ключ")
        }
        let servers = try await client.arrServers(kind: target, apiKey: apiKey)
        let expected = preparation.port(for: ComponentID(target.rawValue))
        guard let server = servers.first(where: {
            $0["port"]?.intValue == expected
        }) else {
            return .broken(
                "\(target.displayName) не подключён на порту \(expected)"
            )
        }
        if server["apiKey"]?.stringValue?.isEmpty == true {
            return .broken("Ключ \(target.displayName) в Seerr пуст")
        }
        return .ok
    }

    private func secretKey(for kind: ServarrKind) -> String {
        if kind == .sonarr { return ProvisioningSecretKey.sonarrAPIKey }
        if kind == .radarr { return ProvisioningSecretKey.radarrAPIKey }
        if kind == .prowlarr { return ProvisioningSecretKey.prowlarrAPIKey }
        return ""
    }
}
