import Foundation

struct HTTPResult: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data

    func text() -> String {
        String(data: body, encoding: .utf8) ?? ""
    }

    func json() throws -> JSONValue {
        guard !body.isEmpty else { return .null }
        return try JSONDecoder().decode(JSONValue.self, from: body)
    }

    var isSuccess: Bool { (200..<300).contains(status) }
}

enum HTTPError: Error, LocalizedError, Equatable {
    case invalidURL(String)
    case transport(String)
    /// API компонента отклонил соединение — обычно процесс только что
    /// запустился, и его слушатель ещё не поднят. Провижининг повторяет такие
    /// попытки вместо падения шага с первой же попытки
    /// (media-directory-reapply, дефект 3).
    case connectionFailed(String)
    case status(code: Int, body: String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case let .invalidURL(url):
            return MSLocalization.text(
                "Некорректный URL: \(url)",
                "Invalid URL: \(url)"
            )
        case let .transport(message), let .connectionFailed(message):
            return message
        case let .status(code, body):
            let trimmed = body.count > 400 ? String(body.prefix(400)) + "…" : body
            return "HTTP \(code): \(trimmed)"
        case let .decoding(message):
            return MSLocalization.text(
                "Некорректный ответ: \(message)",
                "Invalid response: \(message)"
            )
        }
    }
}

/// Лёгкий async HTTP-клиент с немногими удобствами, которые нужны API
/// компонентов: JSON-тела, формы, basic auth и заголовки для каждого запроса.
struct HTTPClient: Sendable {
    var baseURL: URL
    var defaultHeaders: [String: String]
    var timeout: TimeInterval

    init(
        baseURL: URL,
        defaultHeaders: [String: String] = [:],
        timeout: TimeInterval = 30
    ) {
        self.baseURL = baseURL
        self.defaultHeaders = defaultHeaders
        self.timeout = timeout
    }

    func request(
        _ method: String,
        path: String,
        query: [URLQueryItem] = [],
        headers: [String: String] = [:],
        body: Data? = nil
    ) async throws -> HTTPResult {
        guard var components = URLComponents(
            url: baseURL,
            resolvingAgainstBaseURL: false
        ) else {
            throw HTTPError.invalidURL(baseURL.absoluteString)
        }
        let basePath = components.path
        let joined: String
        if path.isEmpty {
            joined = basePath
        } else if basePath.hasSuffix("/") {
            joined = basePath + path.drop(while: { $0 == "/" })
        } else {
            joined = basePath + (path.hasPrefix("/") ? path : "/" + path)
        }
        components.path = joined
        if !query.isEmpty {
            components.queryItems = (components.queryItems ?? []) + query
        }
        guard let url = components.url else {
            throw HTTPError.invalidURL(baseURL.absoluteString + path)
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        for (key, value) in defaultHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let body {
            request.httpBody = body
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw HTTPError.transport(MSLocalization.text(
                    "Ответ не является HTTP",
                    "Response is not HTTP"
                ))
            }
            var headers: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                if let key = key as? String, let value = value as? String {
                    headers[key.lowercased()] = value
                }
            }
            return HTTPResult(status: http.statusCode, headers: headers, body: data)
        } catch let error as HTTPError {
            throw error
        } catch let error as URLError {
            if Self.connectionFailureCodes.contains(error.code) {
                throw HTTPError.connectionFailed(error.localizedDescription)
            }
            throw HTTPError.transport(error.localizedDescription)
        } catch {
            throw HTTPError.transport(error.localizedDescription)
        }
    }

    /// Коды URLError, означающие «сейчас никто не слушает». Компонент, который
    /// ещё загружается, какое-то время отказывает в соединениях; это
    /// временное состояние, а не сломанная конфигурация.
    private static let connectionFailureCodes: Set<URLError.Code> = [
        .cannotConnectToHost,
        .networkConnectionLost,
    ]

    func getJSON(_ path: String, query: [URLQueryItem] = []) async throws -> JSONValue {
        try await expectJSON("GET", path: path, query: query)
    }

    func postJSON(
        _ path: String,
        _ value: JSONValue,
        query: [URLQueryItem] = []
    ) async throws -> JSONValue {
        let body = try JSONEncoder().encode(value)
        let result = try await request(
            "POST",
            path: path,
            query: query,
            headers: ["Content-Type": "application/json"],
            body: body
        )
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
        do {
            return try result.json()
        } catch {
            throw HTTPError.decoding(error.localizedDescription)
        }
    }

    func post(
        _ path: String,
        body: Data? = nil,
        contentType: String? = nil,
        query: [URLQueryItem] = []
    ) async throws -> HTTPResult {
        var headers: [String: String] = [:]
        if let contentType { headers["Content-Type"] = contentType }
        let result = try await request("POST", path: path, query: query, headers: headers, body: body)
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
        return result
    }

    func putJSON(_ path: String, _ value: JSONValue) async throws -> JSONValue {
        let body = try JSONEncoder().encode(value)
        let result = try await request(
            "PUT",
            path: path,
            headers: ["Content-Type": "application/json"],
            body: body
        )
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
        return try result.json()
    }

    func delete(_ path: String) async throws {
        let result = try await request("DELETE", path: path)
        guard result.isSuccess || result.status == 404 else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
    }

    /// Отправляет данные в кодировке формы. `[String: [String]]` допускает
    /// повторяющиеся ключи, которые Bazarr использует для списков вроде
    /// включённых языков.
    func postForm(_ path: String, fields: [(String, String)]) async throws -> HTTPResult {
        var components = URLComponents()
        components.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
        let body = Data((components.percentEncodedQuery ?? "").utf8)
        return try await post(
            path,
            body: body,
            contentType: "application/x-www-form-urlencoded"
        )
    }

    private func expectJSON(
        _ method: String,
        path: String,
        query: [URLQueryItem] = []
    ) async throws -> JSONValue {
        let result = try await request(method, path: path, query: query)
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
        do {
            return try result.json()
        } catch {
            throw HTTPError.decoding(error.localizedDescription)
        }
    }
}
