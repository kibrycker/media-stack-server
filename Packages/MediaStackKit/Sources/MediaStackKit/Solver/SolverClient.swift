import Foundation

/// Любой движок, способный превратить URL challenge в браузерное решение.
///
/// Автоматический движок — `SolverClient`; ручной поток на WKWebView
/// предоставляет тот же интерфейс, чтобы UI мог переключиться без изменения
/// мест вызова.
protocol ChallengeSolver: Sendable {
    func solve(url: URL, timeout: TimeInterval) async throws -> SolverSolution
}

/// Клиент loopback-фасада, совместимого с FlareSolverr.
struct SolverClient: ChallengeSolver, Sendable {
    let client: HTTPClient
    let limits: SolverLimits

    /// Допускается только loopback-эндпоинт. Сам процесс решателя привязан к
    /// `127.0.0.1`; отказ от других хостов не даёт при неверно настроенном
    /// порту отправить challenge в удалённый сервис.
    init(
        baseURL: URL = URL(string: "http://127.0.0.1:8191")!,
        limits: SolverLimits = SolverLimits(),
        timeout: TimeInterval = 150
    ) throws {
        guard Self.isLoopback(baseURL) else {
            throw SolverError.notLoopback(baseURL.absoluteString)
        }
        self.client = HTTPClient(baseURL: baseURL, timeout: timeout)
        self.limits = limits
    }

    init(port: Int, limits: SolverLimits = SolverLimits(), timeout: TimeInterval = 150) throws {
        try self.init(
            baseURL: URL(string: "http://127.0.0.1:\(port)")!,
            limits: limits,
            timeout: timeout
        )
    }

    static func isLoopback(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "::1" || host == "localhost"
    }

    /// `true`, если фасад отвечает на маршрут документации. `/health` выполняет
    /// настоящий запрос через браузер, поэтому он слишком тяжёл для опроса
    /// статуса.
    func isReachable() async -> Bool {
        do {
            let result = try await client.request("GET", path: "/docs")
            return result.isSuccess
        } catch {
            return false
        }
    }

    func solve(url: URL, timeout: TimeInterval) async throws -> SolverSolution {
        let milliseconds = Int(timeout * 1000)
        return try await solve(SolverRequest(url: url.absoluteString, maxTimeout: milliseconds))
    }

    func solve(_ request: SolverRequest) async throws -> SolverSolution {
        guard request.cmd == "request.get" else {
            throw SolverError.unsupportedCommand(request.cmd)
        }
        guard let target = URL(string: request.url),
              let scheme = target.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw SolverError.invalidURL(request.url)
        }

        var body = request
        body.maxTimeout = limits.clampMaxTimeout(milliseconds: request.maxTimeout)

        let encoded: Data
        do {
            encoded = try JSONEncoder().encode(body)
        } catch {
            throw SolverError.invalidResponse(error.localizedDescription)
        }

        let result: HTTPResult
        do {
            result = try await client.request(
                "POST",
                path: "/v1",
                headers: ["Content-Type": "application/json"],
                body: encoded
            )
        } catch let error as HTTPError {
            throw SolverError.unavailable(error.localizedDescription)
        } catch {
            throw SolverError.unavailable(error.localizedDescription)
        }

        guard result.isSuccess else {
            throw Self.mapHTTPFailure(status: result.status, body: result.text())
        }

        let response: SolverResponse
        do {
            response = try JSONDecoder().decode(SolverResponse.self, from: result.body)
        } catch {
            throw SolverError.invalidResponse(error.localizedDescription)
        }

        guard response.isOK, let solution = response.solution else {
            throw SolverError.challengeFailed(response.message.isEmpty
                ? MSLocalization.text("нет решения", "no solution")
                : response.message)
        }
        guard (100..<600).contains(solution.status) else {
            throw SolverError.invalidResponse(MSLocalization.text(
                "некорректный HTTP-статус \(solution.status)",
                "unexpected HTTP status \(solution.status)"
            ))
        }
        return solution
    }

    /// Передаёт cookie, полученные при ручном challenge в WKWebView, решателю,
    /// чтобы следующий запрос Prowlarr переиспользовал решённую сессию.
    func submitManualChallenge(_ result: ManualChallengeResult) async throws {
        var cookies = result.cookies.compactMap { $0.normalized() }
        guard !cookies.isEmpty else {
            throw SolverError.challengeFailed(MSLocalization.text(
                "не удалось получить cookies",
                "failed to obtain cookies"
            ))
        }
        if let host = result.url.host, cookies.allSatisfy({ $0.domain.isEmpty }) {
            for index in cookies.indices where cookies[index].domain.isEmpty {
                cookies[index].domain = host
            }
        }

        let payload = ManualCookiePayload(
            url: result.url.absoluteString,
            userAgent: result.userAgent,
            cookies: cookies
        )
        let data = try JSONEncoder().encode(payload)
        let response = try await client.request(
            "POST",
            path: "/v1/cookies",
            headers: ["Content-Type": "application/json"],
            body: data
        )
        guard response.isSuccess else {
            throw SolverError.upstream(status: response.status, message: response.text())
        }
    }

    func clearManualCookies() async throws {
        let response = try await client.request("DELETE", path: "/v1/cookies")
        guard response.isSuccess || response.status == 404 else {
            throw SolverError.upstream(status: response.status, message: response.text())
        }
    }

    private static func mapHTTPFailure(status: Int, body: String) -> SolverError {
        let message = decodedMessage(from: body) ?? body
        switch status {
        case 408, 504:
            return .timedOut(seconds: Double(SolverLimits().requestTimeoutSeconds))
        case 429:
            return .overloaded
        case 502, 503:
            return .challengeFailed(message)
        default:
            return .upstream(status: status, message: message)
        }
    }

    /// FastAPI возвращает `{"detail": "..."}`; собственный формат ошибок Byparr
    /// использует `message`. Принимаются оба варианта, чтобы UI никогда не
    /// показывал сырой JSON.
    private static func decodedMessage(from body: String) -> String? {
        guard let data = body.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        if let detail = json["detail"]?.stringValue, !detail.isEmpty { return detail }
        if let message = json["message"]?.stringValue, !message.isEmpty { return message }
        return nil
    }
}

/// Payload, принимаемый расширением фасада для ручных cookie.
struct ManualCookiePayload: Codable, Sendable, Equatable {
    var url: String
    var userAgent: String
    var cookies: [SolverCookie]
}

/// Результат интерактивного challenge, решённого в скрытом WKWebView.
struct ManualChallengeResult: Sendable, Equatable {
    var url: URL
    var cookies: [SolverCookie]
    var userAgent: String
    var html: String

    init(url: URL, cookies: [SolverCookie], userAgent: String, html: String = "") {
        self.url = url
        self.cookies = cookies
        self.userAgent = userAgent
        self.html = html
    }
}
