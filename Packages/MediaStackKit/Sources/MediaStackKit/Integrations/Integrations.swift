import Foundation

/// Одна основная связь, которой владеет приложение и которую оно может
/// проверить или починить.
///
/// Связи объявляются здесь один раз и используются планом провижининга
/// через `stepID`. Поэтому UI может показывать состояние каждой связи,
/// не зная, как конкретный компонент хранит свою конфигурацию.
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
    /// Компонент, чей план содержит шаг восстановления.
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

/// Статическое описание всех связей, которыми управляет приложение.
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
                title: MSLocalization.text("Библиотеки Jellyfin", "Jellyfin libraries"),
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
                title: MSLocalization.text(
                    "Prowlarr → решатель Cloudflare",
                    "Prowlarr → Cloudflare solver"
                ),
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
                stepID: "seerr.setup"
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
                title: MSLocalization.text(
                    "Transmission RPC и каталог загрузок",
                    "Transmission RPC and download directory"
                ),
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

/// Проверяет фактическое состояние каждой объявленной связи по
/// работающим сервисам.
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
                return .unknown(MSLocalization.text(
                    "Нет проверки для связи \(link.id)",
                    "No check exists for \(link.id)"
                ))
            }
        } catch {
            return .broken(error.localizedDescription)
        }
    }

    // MARK: - Проверки

    private func checkJellyfinLibraries() async throws -> IntegrationState {
        guard let key = try preparation.secrets.value(
            ProvisioningSecretKey.jellyfinAPIKey
        ) else {
            // Ключ воссоздаётся из пароля администратора, поэтому нужно
            // указать, чего именно не хватает: «ключа нет» скрывает
            // реальную причину.
            let storedPassword = (try? preparation.secrets.value(
                ProvisioningSecretKey.jellyfinAdminPassword
            )) ?? nil
            guard storedPassword != nil else {
                return .broken(MSLocalization.text(
                    "API-ключ Jellyfin отсутствует, и пароль администратора не найден "
                        + "в Keychain — приложение не может создать ключ. Введите пароль "
                        + "администратора Jellyfin в настройках («Доступ к веб-интерфейсам») "
                        + "и сохраните: ключ будет создан автоматически.",
                    "The Jellyfin API key is missing and the admin password is not in "
                        + "the Keychain, so the app cannot create a key. Enter the "
                        + "Jellyfin admin password in Settings (Web interface access) "
                        + "and save — the key will be created automatically."
                ))
            }
            return .broken(MSLocalization.text(
                "API-ключ Jellyfin отсутствует — нажмите «Починить», чтобы создать ключ. "
                    + "Если починка сообщит, что пароль не подходит, введите актуальный "
                    + "пароль в настройках («Доступ к веб-интерфейсам»).",
                "Jellyfin API key is missing — use Repair to create it. If Repair "
                    + "reports that the password does not match, enter the current "
                    + "one in Settings (Web interface access)."
            ))
        }
        let client = JellyfinClient(port: preparation.port(for: ComponentID("jellyfin")))
        let libraries = try await client.libraries(apiKey: key)
        let paths = ProvisioningPaths(
            settings: preparation.settings,
            layout: preparation.layout
        )
        // Библиотека засчитывается, если её путь — это ожидаемая папка
        // или содержит её: имя — дело пользователя, Jellyfin сканирует
        // рекурсивно.
        let locations = libraries.flatMap(\.libraryLocations)
        let expected = [paths.movies.path, paths.tv.path]
            + paths.extraLibraries.map(\.path)
        guard let missing = expected.first(where: {
            !JellyfinLibraryCoverage.covers(locations: locations, path: $0)
        }) else {
            return .ok
        }
        let present = libraries.isEmpty
            ? MSLocalization.text("библиотек нет", "there are no libraries")
            : libraries.map { library in
                let targets = library.libraryLocations.joined(separator: ", ")
                return "\(library["Name"]?.stringValue ?? "?") → \(targets)"
            }.joined(separator: "; ")
        return .broken(MSLocalization.text(
            "Не найдена библиотека для каталога \(missing). Есть: \(present)",
            "No library covers \(missing). Existing: \(present)"
        ))
    }

    private func checkTransmission() async throws -> IntegrationState {
        guard let password = try preparation.secrets.value(
            ProvisioningSecretKey.transmissionPassword
        ) else {
            return .broken(MSLocalization.text(
                "Пароль Transmission отсутствует",
                "Transmission password is missing"
            ))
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
                MSLocalization.text(
                    "Каталог загрузок: \(session["download-dir"]?.stringValue ?? "не задан")",
                    "Download directory: \(session["download-dir"]?.stringValue ?? "not set")"
                )
            )
        }
        return .ok
    }

    private func checkDownloadClient(_ kind: ServarrKind) async throws -> IntegrationState {
        guard let key = try preparation.secrets.value(secretKey(for: kind)) else {
            return .broken(MSLocalization.text(
                "API-ключ \(kind.displayName) отсутствует",
                "\(kind.displayName) API key is missing"
            ))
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
            return .broken(MSLocalization.text(
                "Клиент Transmission не добавлен",
                "Transmission client is not configured"
            ))
        }
        let port = transmission.fieldValue(named: "port")?.intValue
        let expected = preparation.port(for: ComponentID("transmission"))
        if let port, port != expected {
            return .broken(MSLocalization.text(
                "Transmission настроен на порт \(port), ожидается \(expected)",
                "Transmission uses port \(port), expected \(expected)"
            ))
        }
        return .ok
    }

    private func checkProwlarrApplication(target: ServarrKind) async throws -> IntegrationState {
        guard let key = try preparation.secrets.value(
            ProvisioningSecretKey.prowlarrAPIKey
        ) else {
            return .broken(MSLocalization.text(
                "API-ключ Prowlarr отсутствует",
                "Prowlarr API key is missing"
            ))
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
            return .broken(MSLocalization.text(
                "Приложение \(target.displayName) не подключено",
                "\(target.displayName) is not connected"
            ))
        }
        let baseURL = application.fieldValue(named: "baseUrl")?.stringValue ?? ""
        let expected = "http://127.0.0.1:\(preparation.port(for: ComponentID(target.rawValue)))"
        guard baseURL.hasSuffix(":\(preparation.port(for: ComponentID(target.rawValue)))")
            || baseURL == expected else {
            return .broken(MSLocalization.text(
                "Prowlarr указывает на \(baseURL), ожидается \(expected)",
                "Prowlarr points to \(baseURL), expected \(expected)"
            ))
        }
        return .ok
    }

    private func checkProwlarrProxy() async throws -> IntegrationState {
        guard let key = try preparation.secrets.value(
            ProvisioningSecretKey.prowlarrAPIKey
        ) else {
            return .broken(MSLocalization.text(
                "API-ключ Prowlarr отсутствует",
                "Prowlarr API key is missing"
            ))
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
            return .broken(MSLocalization.text(
                "Прокси FlareSolverr не добавлен",
                "FlareSolverr proxy is not configured"
            ))
        }
        let host = proxy.fieldValue(named: "host")?.stringValue ?? ""
        let expected = ":\(preparation.port(for: ComponentID("solver")))"
        guard host.contains(expected) else {
            return .broken(MSLocalization.text(
                "Прокси указывает на \(host), ожидается порт \(expected.dropFirst())",
                "Proxy points to \(host), expected port \(expected.dropFirst())"
            ))
        }
        return .ok
    }

    private func checkBazarr(target: ServarrKind) async throws -> IntegrationState {
        guard let key = try preparation.secrets.value(
            ProvisioningSecretKey.bazarrAPIKey
        ) else {
            return .broken(MSLocalization.text(
                "API-ключ Bazarr отсутствует",
                "Bazarr API key is missing"
            ))
        }
        let client = BazarrClient(
            port: preparation.port(for: ComponentID("bazarr")),
            dataDirectory: preparation.layout.dataDirectory(ComponentID("bazarr"))
        )
        let settings = try await client.settings(apiKey: key)
        let section = target == .sonarr ? "sonarr" : "radarr"
        let enabled = settings["general"]?["use_\(section)"]?.boolValue ?? false
        guard enabled else {
            return .broken(MSLocalization.text(
                "Интеграция с \(target.displayName) отключена",
                "Integration with \(target.displayName) is disabled"
            ))
        }
        let port = settings[section]?["port"]?.intValue
        let expected = preparation.port(for: ComponentID(target.rawValue))
        if let port, port != expected {
            return .broken(MSLocalization.text(
                "Bazarr настроен на порт \(port), ожидается \(expected)",
                "Bazarr uses port \(port), expected \(expected)"
            ))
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
            return .broken(MSLocalization.text(
                "Seerr не создал API-ключ",
                "Seerr did not create an API key"
            ))
        }
        let settings = try client.jellyfinSettings() ?? .null
        let host = settings["ip"]?.stringValue ?? ""
        guard !host.isEmpty else {
            return .broken(MSLocalization.text(
                "Jellyfin не подключён",
                "Jellyfin is not connected"
            ))
        }
        let port = settings["port"]?.intValue
        let expected = preparation.port(for: ComponentID("jellyfin"))
        if let port, port != expected {
            return .broken(MSLocalization.text(
                "Seerr настроен на порт \(port), ожидается \(expected)",
                "Seerr is set to port \(port), expected \(expected)"
            ))
        }
        guard let jellyfinKey = settings["apiKey"]?.stringValue,
              !jellyfinKey.isEmpty else {
            return .broken(MSLocalization.text(
                "Seerr не получил API-ключ Jellyfin",
                "Seerr did not receive the Jellyfin API key"
            ))
        }
        // Сервер всё ещё должен принимать ключ: после сброса данных Jellyfin
        // остаётся синтаксически валидный ключ, который новый сервер
        // отклоняет с 401 — этого не видят проверки наличия выше.
        let jellyfin = JellyfinClient(
            port: preparation.port(for: ComponentID("jellyfin"))
        )
        guard try await jellyfin.isAPIKeyValid(jellyfinKey) else {
            return .broken(MSLocalization.text(
                "Seerr использует устаревший API-ключ Jellyfin — нажмите «Починить»",
                "Seerr holds a stale Jellyfin API key — press “Repair”"
            ))
        }
        guard client.isInitialized() else {
            return .broken(MSLocalization.text(
                "Настройка Seerr не завершена",
                "Seerr setup is not complete"
            ))
        }
        guard client.enabledJellyfinLibraryCount() > 0 else {
            return .broken(MSLocalization.text(
                "В Seerr не выбрана ни одна библиотека Jellyfin",
                "No Jellyfin libraries are enabled in Seerr"
            ))
        }
        return .ok
    }

    private func checkSeerrArr(target: ServarrKind) async throws -> IntegrationState {
        let client = SeerrClient(
            port: preparation.port(for: ComponentID("seerr")),
            dataDirectory: preparation.layout.dataDirectory(ComponentID("seerr"))
        )
        guard let apiKey = client.apiKey() else {
            return .broken(MSLocalization.text(
                "Seerr не создал API-ключ",
                "Seerr did not create an API key"
            ))
        }
        let servers = try await client.arrServers(kind: target, apiKey: apiKey)
        let expected = preparation.port(for: ComponentID(target.rawValue))
        guard let server = servers.first(where: {
            $0["port"]?.intValue == expected
        }) else {
            return .broken(
                MSLocalization.text(
                    "\(target.displayName) не подключён на порту \(expected)",
                    "\(target.displayName) is not connected on port \(expected)"
                )
            )
        }
        if server["apiKey"]?.stringValue?.isEmpty == true {
            return .broken(MSLocalization.text(
                "Ключ \(target.displayName) в Seerr пуст",
                "\(target.displayName) key in Seerr is empty"
            ))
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
