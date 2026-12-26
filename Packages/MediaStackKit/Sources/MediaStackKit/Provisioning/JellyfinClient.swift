import Foundation

/// Небольшой клиент API сервера Jellyfin, используемый провижинингом первого
/// запуска.
///
/// Мастер намеренно управляется через официальные стартовые эндпоинты, чтобы
/// сервер оказался ровно в том состоянии, которого пользователь достиг бы с
/// помощью веб-мастера, только без его показа.
struct JellyfinClient: Sendable {
    let client: HTTPClient
    let deviceID: String

    init(port: Int, deviceID: String = "mediastack-macos") {
        self.client = HTTPClient(
            baseURL: URL(string: "http://127.0.0.1:\(port)")!,
            timeout: 60
        )
        self.deviceID = deviceID
    }

    private var clientHeader: String {
        #"MediaBrowser Client="MediaStack", Device="macOS", DeviceId="\#(deviceID)", Version="1.0""#
    }

    private func authHeader(token: String) -> String {
        #"MediaBrowser Client="MediaStack", Device="macOS", DeviceId="\#(deviceID)", Version="1.0", Token="\#(token)""#
    }

    func publicInfo() async throws -> JSONValue {
        try await client.getJSON("/System/Info/Public")
    }

    /// Ждёт, пока полный API Jellyfin начнёт обслуживать запросы.
    ///
    /// Jellyfin 12 сначала показывает небольшое setup-приложение на том же
    /// порту. Его ответ на `/System/Info/Public` использует ключи в camelCase
    /// и исчезает, пока основной сервер берёт на себя работу; настоящий
    /// сервер отвечает в PascalCase. Требование ключа `StartupWizardCompleted`
    /// не даёт запустить мастер во время этой передачи.
    func waitUntilAPIReady(timeout: TimeInterval = 180) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        var lastError: Error?
        while Date() < deadline {
            do {
                let result = try await client.request("GET", path: "/System/Info/Public")
                if result.status == 200,
                   let json = try? result.json(),
                   json["StartupWizardCompleted"] != nil {
                    return
                }
                lastError = HTTPError.status(code: result.status, body: result.text())
            } catch {
                lastError = error
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw lastError ?? HTTPError.transport(MSLocalization.text(
            "Jellyfin API не стал доступен за \(Int(timeout)) с",
            "The Jellyfin API did not become available within \(Int(timeout)) s"
        ))
    }

    /// Завершает мастер, только если он ещё не был завершён ранее.
    @discardableResult
    func ensureWizard(
        adminName: String,
        password: String,
        serverName: String = MSLocalization.text("Медиа-сервер", "MediaStack")
    ) async throws -> Bool {
        try await waitUntilAPIReady()
        let info = try await publicInfo()
        if info["StartupWizardCompleted"]?.boolValue == true {
            return false
        }

        _ = try await client.postJSON(
            "/Startup/Configuration",
            [
                "ServerName": .string(serverName),
                "UICulture": .string("ru-RU"),
                "MetadataCountryCode": .string("RU"),
                "PreferredMetadataLanguage": .string("ru"),
            ]
        )
        // Jellyfin 12 создаёт первого пользователя лениво. `POST /Startup/User`
        // возвращает 404, пока `GET /Startup/User` не инициализирует этого
        // пользователя.
        _ = try await client.getJSON("/Startup/User")
        _ = try await client.postJSON(
            "/Startup/User",
            ["Name": .string(adminName), "Password": .string(password)]
        )
        _ = try await client.postJSON(
            "/Startup/RemoteAccess",
            ["EnableRemoteAccess": .bool(false), "EnableAutomaticPortMapping": .bool(false)]
        )
        let completion = try await client.request("POST", path: "/Startup/Complete")
        guard completion.isSuccess else {
            throw HTTPError.status(code: completion.status, body: completion.text())
        }
        return true
    }

    func authenticate(username: String, password: String) async throws -> String {
        let result = try await client.request(
            "POST",
            path: "/Users/AuthenticateByName",
            headers: [
                "Content-Type": "application/json",
                "Authorization": clientHeader,
            ],
            body: try JSONEncoder().encode(
                JSONValue.object([
                    "Username": .string(username),
                    "Pw": .string(password),
                ])
            )
        )
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
        let json = try result.json()
        guard let token = json["AccessToken"]?.stringValue, !token.isEmpty else {
            throw HTTPError.decoding(MSLocalization.text(
                "Jellyfin не вернул AccessToken",
                "Jellyfin did not return an AccessToken"
            ))
        }
        return token
    }

    /// Возвращает первый ключ, принадлежащий этому приложению, создавая его,
    /// если его нет.
    func findOrCreateAPIKey(appName: String, userToken: String) async throws -> String {
        let existing = try await client.request(
            "GET",
            path: "/Auth/Keys",
            headers: ["Authorization": authHeader(token: userToken)]
        )
        guard existing.isSuccess else {
            throw HTTPError.status(code: existing.status, body: existing.text())
        }
        let json = try existing.json()
        let items = json["Items"]?.arrayValue ?? []
        if let key = items.first(where: { $0["AppName"]?.stringValue == appName })?["AccessToken"]?.stringValue,
           !key.isEmpty {
            return key
        }
        var created = try await client.request(
            "POST",
            path: "/Auth/Keys",
            query: [URLQueryItem(name: "app", value: appName)],
            headers: ["Authorization": authHeader(token: userToken)]
        )
        if !created.isSuccess {
            throw HTTPError.status(code: created.status, body: created.text())
        }
        created = try await client.request(
            "GET",
            path: "/Auth/Keys",
            headers: ["Authorization": authHeader(token: userToken)]
        )
        let refreshed = try created.json()
        guard let key = (refreshed["Items"]?.arrayValue ?? [])
            .first(where: { $0["AppName"]?.stringValue == appName })?["AccessToken"]?.stringValue,
            !key.isEmpty else {
            throw HTTPError.decoding(MSLocalization.text(
                    "Созданный ключ Jellyfin не найден",
                    "The created Jellyfin key was not found"
                ))
        }
        return key
    }

    /// Проверяет, принадлежит ли сохранённый токен всё ещё живому ключу
    /// сервера.
    ///
    /// Jellyfin отвечает `401` на неизвестные токены — это происходит после
    /// пересоздания базы сервера или удаления ключа в веб-интерфейсе.
    /// Доступный сервер, отклонивший токен, — определённый ответ; любая
    /// другая ошибка пробрасывается наружу, чтобы провижининг не выбрасывал
    /// ключ лишь потому, что сервер был недоступен короткое время.
    func isAPIKeyValid(_ apiKey: String) async throws -> Bool {
        let result = try await client.request(
            "GET",
            path: "/System/Info",
            headers: ["Authorization": authHeader(token: apiKey)]
        )
        switch result.status {
        case 200..<300:
            return true
        case 401, 403:
            return false
        default:
            throw HTTPError.status(code: result.status, body: result.text())
        }
    }

    func libraries(apiKey: String) async throws -> [JSONValue] {
        let result = try await client.request(
            "GET",
            path: "/Library/VirtualFolders",
            headers: ["Authorization": authHeader(token: apiKey)]
        )
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
        return try result.json().arrayValue ?? []
    }

    /// Добавляет медиатеку, если ни один из запрошенных путей ещё не
    /// индексируется существующей медиатекой. Если медиатека с таким именем
    /// есть, но не индексирует каталог — медиадиректория сменилась, а старая
    /// медиатека сохранила старый путь — каталог добавляется в неё вместо
    /// создания второй медиатеки с тем же именем. Повторный вызов на сервере
    /// тоже ничего не делает.
    @discardableResult
    func ensureLibrary(
        name: String,
        collectionType: String?,
        paths: [String],
        apiKey: String
    ) async throws -> Bool {
        let existing = try await libraries(apiKey: apiKey)
        let locations = existing.flatMap(\.libraryLocations)
        if paths.contains(where: {
            JellyfinLibraryCoverage.covers(locations: locations, path: $0)
        }) {
            // Медиатека под другим именем уже обслуживает этот каталог;
            // добавление ещё одной лишь продублирует содержимое в интерфейсе
            // Jellyfin.
            return false
        }
        if existing.contains(where: { $0["Name"]?.stringValue == name }) {
            // То же имя, новый каталог: направляем существующую медиатеку на
            // каталог вместо создания медиатеки с дублирующимся именем. Сервер
            // добавляет путь безусловно, поэтому проверка покрытия выше должна
            // была исключить, что каталог уже индексируется любой медиатекой.
            for path in paths {
                try await addLibraryPath(name: name, path: path, apiKey: apiKey)
            }
            return true
        }
        var query = [
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "refreshLibrary", value: "true"),
        ]
        if let collectionType {
            query.append(URLQueryItem(name: "collectionType", value: collectionType))
        }
        for path in paths {
            query.append(URLQueryItem(name: "paths", value: path))
        }
        let result = try await client.request(
            "POST",
            path: "/Library/VirtualFolders",
            query: query,
            headers: ["Authorization": authHeader(token: apiKey)]
        )
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
        return true
    }

    /// Направляет существующую виртуальную папку ещё на один каталог. Jellyfin
    /// добавляет путь даже тогда, когда он уже там, поэтому вызывающий должен
    /// был убедиться, что медиатека ещё не индексирует его.
    private func addLibraryPath(
        name: String,
        path: String,
        apiKey: String
    ) async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "name": name,
            "path": path,
        ])
        let result = try await client.request(
            "POST",
            path: "/Library/VirtualFolders/Paths",
            query: [URLQueryItem(name: "refreshLibrary", value: "true")],
            headers: [
                "Authorization": authHeader(token: apiKey),
                "Content-Type": "application/json",
            ],
            body: body
        )
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
    }

    func systemConfiguration(apiKey: String) async throws -> JSONValue {
        let result = try await client.request(
            "GET",
            path: "/System/Configuration",
            headers: ["Authorization": authHeader(token: apiKey)]
        )
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
        return try result.json()
    }
}

extension JSONValue {
    /// Массив `Locations` записи `/Library/VirtualFolders`.
    var libraryLocations: [String] {
        self["Locations"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }
}

/// Решает, индексирует ли существующая медиатека Jellyfin каталог.
///
/// Общая для проверки соединения и провижининга, чтобы они никогда не
/// расходились: проверка не должна сообщать об отсутствующей медиатеке, пока
/// провижининг отказывается создавать дубликат для того же самого пути.
enum JellyfinLibraryCoverage {
    static func covers(locations: [String], path: String) -> Bool {
        locations.contains { covers(location: $0, path: path) }
    }

    /// Медиатека в `location` индексирует `path`, если это один и тот же
    /// каталог или `path` лежит внутри него — Jellyfin сканирует подкаталоги
    /// рекурсивно. Сосед вроде `/media/Movies2` не покрывается
    /// `/media/Movies`.
    static func covers(location: String, path: String) -> Bool {
        let root = normalize(location)
        let target = normalize(path)
        guard !root.isEmpty, !target.isEmpty else { return false }
        return root == target || target.hasPrefix(root + "/")
    }

    private static func normalize(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }
}
