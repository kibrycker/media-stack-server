import Foundation

enum SeerrError: Error, LocalizedError {
    case apiKeyMissing
    case loginFailed(String)
    case noJellyfinLibraries

    var errorDescription: String? {
        switch self {
        case .apiKeyMissing:
            return MSLocalization.text(
                "Seerr ещё не создал API-ключ",
                "Seerr has not created an API key yet"
            )
        case let .loginFailed(message):
            return MSLocalization.text(
                "Не удалось войти в Seerr: \(message)",
                "Failed to sign in to Seerr: \(message)"
            )
        case .noJellyfinLibraries:
            return MSLocalization.text(
                "Seerr не увидел библиотеки Jellyfin",
                "Seerr did not see any Jellyfin libraries"
            )
        }
    }
}

/// Клиент админского API Seerr.
///
/// API-ключ создаётся Seerr при первом запуске и хранится в его
/// собственном `settings.json`; приложение перенимает его вместо
/// редактирования файла.
struct SeerrClient: Sendable {
    let client: HTTPClient
    let settingsURL: URL

    init(port: Int, dataDirectory: URL) {
        self.client = HTTPClient(
            baseURL: URL(string: "http://127.0.0.1:\(port)")!,
            timeout: 60
        )
        self.settingsURL = dataDirectory.appendingPathComponent("settings.json")
    }

    func apiKey() -> String? {
        guard let data = try? Data(contentsOf: settingsURL),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return nil
        }
        let key = json["main"]?["apiKey"]?.stringValue
        return (key?.isEmpty == false) ? key : nil
    }

    func jellyfinSettings() throws -> JSONValue? {
        try readSettings()?["jellyfin"]
    }

    /// `true`, когда мастер первого запуска Seerr завершён.
    func isInitialized() -> Bool {
        guard let settings = try? readSettings() else { return false }
        return settings["public"]?["initialized"]?.boolValue == true
    }

    /// Число медиатек Jellyfin, выбранных Seerr для сканирования.
    func enabledJellyfinLibraryCount() -> Int {
        guard let settings = try? readSettings(),
              let jellyfin = settings["jellyfin"] else { return 0 }
        return (jellyfin["libraries"]?.arrayValue ?? [])
            .filter { $0["enabled"]?.boolValue == true }
            .count
    }

    private func readSettings() throws -> JSONValue? {
        guard let data = try? Data(contentsOf: settingsURL) else { return nil }
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// Выполняет вход с учётной записью администратора Jellyfin. Это создаёт
    /// первого администратора Seerr и сохраняет API-ключ Jellyfin внутри
    /// Seerr.
    ///
    /// `hostname` должен быть `nil`, когда у Seerr уже настроен хост:
    /// маршрут отклоняет повторный вход с `Jellyfin hostname already
    /// configured`, как только `settings.jellyfin.ip` задан *и* в теле
    /// передан хост.
    func loginWithJellyfin(
        hostname: String?,
        port: Int,
        username: String,
        password: String
    ) async throws {
        var body: [String: JSONValue] = [
            "username": .string(username),
            "password": .string(password),
            "port": .number(Double(port)),
            "useSsl": .bool(false),
            "urlBase": .string(""),
            // Seerr проверяет это как число, хотя интерфейс отправляет имя
            // перечисления; 2 — это `MediaServerType.JELLYFIN`.
            "serverType": .number(2),
            "email": .string("\(username)@mediastack.local"),
        ]
        if let hostname {
            body["hostname"] = .string(hostname)
        }
        let result = try await client.request(
            "POST",
            path: "/api/v1/auth/jellyfin",
            headers: ["Content-Type": "application/json"],
            body: try JSONEncoder().encode(JSONValue.object(body))
        )
        guard result.isSuccess else {
            throw SeerrError.loginFailed(result.text())
        }
    }

    /// Снова привязывает Seerr к пересозданному серверу Jellyfin после
    /// сброса данных.
    ///
    /// Одного повторного входа недостаточно: Seerr отклоняет вход, пока
    /// `settings.jellyfin.ip` задан (`Jellyfin hostname already
    /// configured`), и только его ветка *unconfigured* переписывает
    /// сохранённый API-ключ и привязывает администратора к новому id
    /// учётной записи Jellyfin. Поэтому медиасервер сначала отвязывается
    /// (`MediaServerType.NOT_CONFIGURED` — это 4), перенастраивается через
    /// эту ветку, а хост восстанавливается потом: ветка берёт хост из тела
    /// входа, что запрещает проверка, поэтому иначе она очищает `ip`.
    func reconfigureJellyfin(
        hostname: String,
        port: Int,
        username: String,
        password: String
    ) async throws {
        guard let apiKey = apiKey() else { throw SeerrError.apiKeyMissing }
        let configured = try jellyfinSettings()?["ip"]?.stringValue?.isEmpty == false
        if configured {
            try await updateMain(
                .object(["mediaServerType": .number(4)]), // NOT_CONFIGURED
                apiKey: apiKey
            )
            do {
                try await loginWithJellyfin(
                    hostname: nil,
                    port: port,
                    username: username,
                    password: password
                )
            } catch {
                // Не оставляем Seerr полуотвязанным, если вход не удался.
                try? await updateMain(
                    .object(["mediaServerType": .number(2)]), // JELLYFIN
                    apiKey: apiKey
                )
                throw error
            }
        } else {
            try await loginWithJellyfin(
                hostname: hostname,
                port: port,
                username: username,
                password: password
            )
        }
        // Ветка перенастройки записала `ip` пустым; возвращаем настоящий
        // хост, чтобы Seerr продолжал обращаться к Jellyfin (и наша проверка
        // связи его видела).
        if try jellyfinSettings()?["ip"]?.stringValue?.isEmpty != false {
            _ = try await post(
                "/api/v1/settings/jellyfin",
                body: .object([
                    "ip": .string(hostname),
                    "port": .number(Double(port)),
                    "urlBase": .string(""),
                    "useSsl": .bool(false),
                ]),
                apiKey: apiKey
            )
        }
        // Идентификаторы медиатек принадлежат старой базе Jellyfin;
        // перестраиваем список с живого сервера, чтобы сканер не гонялся
        // за мёртвыми id.
        try await syncJellyfinLibraries(apiKey: apiKey)
    }

    /// Завершает ту часть мастера первого запуска Seerr, которую оставляет
    /// незакрытой его вход через API: выбор медиатек Jellyfin и пометка
    /// настройки завершённой.
    ///
    /// Без этого Seerr сохраняет `mediaServerType`, но ни одной включённой
    /// медиатеки, поэтому веб-мастер переходит к «Configure Media Server» и
    /// не может продолжить.
    func completeJellyfinSetup(apiKey: String) async throws {
        var settings = try await jellyfinSettings(apiKey: apiKey)
        if settings["libraries"]?.arrayValue?.isEmpty != false {
            try await syncJellyfinLibraries(apiKey: apiKey)
            settings = try await jellyfinSettings(apiKey: apiKey)
        }

        let libraries = settings["libraries"]?.arrayValue ?? []
        guard !libraries.isEmpty else {
            throw SeerrError.noJellyfinLibraries
        }

        for id in Self.libraryIDsToEnable(in: settings) {
            try await setJellyfinLibrary(id: id, enabled: true, apiKey: apiKey)
        }
        try await markInitialized(apiKey: apiKey)
    }

    /// Идентификаторы медиатек, которые ещё нужно включить.
    static func libraryIDsToEnable(in settings: JSONValue) -> [String] {
        (settings["libraries"]?.arrayValue ?? []).compactMap { library in
            guard let id = library["id"]?.stringValue,
                  !id.isEmpty,
                  library["enabled"]?.boolValue != true else { return nil }
            return id
        }
    }

    func jellyfinSettings(apiKey: String) async throws -> JSONValue {
        try await get("/api/v1/settings/jellyfin", apiKey: apiKey)
    }

    func syncJellyfinLibraries(apiKey: String) async throws {
        let result = try await client.request(
            "POST",
            path: "/api/v1/settings/jellyfin/library/sync",
            headers: ["X-API-Key": apiKey]
        )
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
    }

    func setJellyfinLibrary(
        id: String,
        enabled: Bool,
        apiKey: String
    ) async throws {
        let result = try await client.request(
            "PUT",
            path: "/api/v1/settings/jellyfin/library/\(id)",
            headers: [
                "Content-Type": "application/json",
                "X-API-Key": apiKey,
            ],
            body: try JSONEncoder().encode(
                JSONValue.object(["enabled": .bool(enabled)])
            )
        )
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
    }

    func markInitialized(apiKey: String) async throws {
        let result = try await client.request(
            "POST",
            path: "/api/v1/settings/initialize",
            headers: ["X-API-Key": apiKey]
        )
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
    }

    func mainSettings(apiKey: String) async throws -> JSONValue {
        try await get("/api/v1/settings/main", apiKey: apiKey)
    }

    func updateMain(_ patch: JSONValue, apiKey: String) async throws -> JSONValue {
        try await post("/api/v1/settings/main", body: patch, apiKey: apiKey)
    }

    func sonarrServers(apiKey: String) async throws -> [JSONValue] {
        (try await get("/api/v1/settings/sonarr", apiKey: apiKey)).arrayValue ?? []
    }

    func radarrServers(apiKey: String) async throws -> [JSONValue] {
        (try await get("/api/v1/settings/radarr", apiKey: apiKey)).arrayValue ?? []
    }

    func arrServers(kind: ServarrKind, apiKey: String) async throws -> [JSONValue] {
        kind == .sonarr
            ? try await sonarrServers(apiKey: apiKey)
            : try await radarrServers(apiKey: apiKey)
    }

    /// Добавляет инстанцию *arr, если сервер с тем же портом уже существует.
    ///
    /// Схема OpenAPI Seerr требует `enableSeasonFolders` для Sonarr и
    /// `minimumAvailability` для Radarr; маршрут отклоняет тела без них.
    @discardableResult
    func ensureArrServer(
        kind: ServarrKind,
        hostname: String,
        port: Int,
        arrAPIKey: String,
        profileID: Int,
        profileName: String,
        rootFolder: String,
        apiKey: String
    ) async throws -> Bool {
        let existing = try await arrServers(kind: kind, apiKey: apiKey)
        if existing.contains(where: { $0["port"]?.intValue == port }) {
            return false
        }
        var body: [String: JSONValue] = [
            "name": .string(kind.displayName),
            "hostname": .string(hostname),
            "port": .number(Double(port)),
            "apiKey": .string(arrAPIKey),
            "useSsl": .bool(false),
            "baseUrl": .string(""),
            "activeProfileId": .number(Double(profileID)),
            "activeProfileName": .string(profileName),
            "activeDirectory": .string(rootFolder),
            "is4k": .bool(false),
            "isDefault": .bool(true),
            "syncEnabled": .bool(true),
            "preventSearch": .bool(false),
            "tags": .array([]),
        ]
        if kind == .sonarr {
            body["enableSeasonFolders"] = .bool(true)
        } else if kind == .radarr {
            body["minimumAvailability"] = .string("released")
        }
        _ = try await post(
            "/api/v1/settings/\(kind.rawValue)",
            body: .object(body),
            apiKey: apiKey
        )
        return true
    }

    private func get(_ path: String, apiKey: String) async throws -> JSONValue {
        let result = try await client.request(
            "GET",
            path: path,
            headers: ["X-API-Key": apiKey]
        )
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
        return try result.json()
    }

    private func post(
        _ path: String,
        body: JSONValue,
        apiKey: String
    ) async throws -> JSONValue {
        let result = try await client.request(
            "POST",
            path: path,
            headers: [
                "Content-Type": "application/json",
                "X-API-Key": apiKey,
            ],
            body: try JSONEncoder().encode(body)
        )
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
        return try result.json()
    }
}
