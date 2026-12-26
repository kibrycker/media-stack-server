import Foundation

/// Тело запроса, совместимое с FlareSolverr, которое использует Prowlarr.
///
/// Prowlarr отправляет только `cmd`, `url`, `maxTimeout` и иногда
/// `returnOnlyCookies`; остальные поля сохранены для совместимости с другими
/// клиентами того же API.
struct SolverRequest: Codable, Sendable, Equatable {
    var cmd: String
    var url: String
    /// Миллисекунды, как в FlareSolverr. Решатель также принимает секунды.
    var maxTimeout: Int
    var blockMedia: Bool?
    var returnOnlyCookies: Bool?

    init(
        url: String,
        cmd: String = "request.get",
        maxTimeout: Int = 60_000,
        blockMedia: Bool? = nil,
        returnOnlyCookies: Bool? = nil
    ) {
        self.url = url
        self.cmd = cmd
        self.maxTimeout = maxTimeout
        self.blockMedia = blockMedia
        self.returnOnlyCookies = returnOnlyCookies
    }
}

/// Формат cookie, возвращаемый решателем. Неизвестные поля игнорируются,
/// поэтому обновление решателя не сломает декодирование.
struct SolverCookie: Codable, Sendable, Equatable {
    var name: String
    var value: String
    var domain: String
    var path: String
    var expires: Double?
    var httpOnly: Bool?
    var secure: Bool?
    var sameSite: String?

    init(
        name: String,
        value: String,
        domain: String,
        path: String = "/",
        expires: Double? = nil,
        httpOnly: Bool? = nil,
        secure: Bool? = nil,
        sameSite: String? = nil
    ) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.expires = expires
        self.httpOnly = httpOnly
        self.secure = secure
        self.sameSite = sameSite
    }

    /// Playwright отклоняет значения `expires` из прошлого и cookie без домена,
    /// поэтому перед отправкой формируется очищенный payload.
    func normalized(at date: Date = Date()) -> SolverCookie? {
        guard !name.isEmpty, !domain.isEmpty else { return nil }
        var copy = self
        if let expires, expires > 0, expires < date.timeIntervalSince1970 {
            copy.expires = nil
        }
        return copy
    }
}

struct SolverSolution: Codable, Sendable, Equatable {
    var url: String
    var status: Int
    var cookies: [SolverCookie]
    var userAgent: String
    var headers: [String: String]
    var response: String
    var contentType: String?

    private enum CodingKeys: String, CodingKey {
        case url
        case status
        case cookies
        case userAgent
        case headers
        case response
        case contentType
    }

    init(
        url: String,
        status: Int,
        cookies: [SolverCookie] = [],
        userAgent: String = "",
        headers: [String: String] = [:],
        response: String = "",
        contentType: String? = nil
    ) {
        self.url = url
        self.status = status
        self.cookies = cookies
        self.userAgent = userAgent
        self.headers = headers
        self.response = response
        self.contentType = contentType
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        status = try container.decodeIfPresent(Int.self, forKey: .status) ?? 0
        cookies = try container.decodeIfPresent([SolverCookie].self, forKey: .cookies) ?? []
        userAgent = try container.decodeIfPresent(String.self, forKey: .userAgent) ?? ""
        headers = Self.decodeHeaders(container)
        response = try container.decodeIfPresent(String.self, forKey: .response) ?? ""
        contentType = try container.decodeIfPresent(String.self, forKey: .contentType)
    }

    private static func decodeHeaders(_ container: KeyedDecodingContainer<CodingKeys>) -> [String: String] {
        guard let raw = try? container.decodeIfPresent([String: JSONValue].self, forKey: .headers)
        else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in raw {
            switch value {
            case let .string(text): result[key] = text
            case let .number(number):
                result[key] = number.rounded() == number
                    ? String(Int(number))
                    : String(number)
            case let .bool(flag): result[key] = String(flag)
            default: continue
            }
        }
        return result
    }
}

struct SolverResponse: Codable, Sendable, Equatable {
    var status: String
    var message: String
    var solution: SolverSolution?
    var startTimestamp: Int?
    var endTimestamp: Int?
    var version: String?

    var isOK: Bool { status.lowercased() == "ok" && solution != nil }
}

/// Ошибки намеренно отделены от HTTP-ошибок, чтобы UI мог объяснить
/// смысл сбоя индексатора, не раскрывая stack trace.
enum SolverError: Error, Equatable, Sendable, LocalizedError {
    case notLoopback(String)
    case unsupportedCommand(String)
    case invalidURL(String)
    case unavailable(String)
    case timedOut(seconds: Double)
    case overloaded
    case upstream(status: Int, message: String)
    case challengeFailed(String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case let .notLoopback(url):
            return MSLocalization.text(
                "Решатель должен работать только на loopback-адресе, получен \(url).",
                "The solver must listen on a loopback address only, got \(url)."
            )
        case let .unsupportedCommand(command):
            return MSLocalization.text(
                "Решатель не поддерживает команду «\(command)».",
                "The solver does not support the “\(command)” command."
            )
        case let .invalidURL(url):
            return MSLocalization.text(
                "Некорректный URL для решения challenge: \(url)",
                "Invalid URL for challenge solving: \(url)"
            )
        case let .unavailable(message):
            return MSLocalization.text(
                "Решатель недоступен: \(message)",
                "The solver is unavailable: \(message)"
            )
        case let .timedOut(seconds):
            return MSLocalization.text(
                "Challenge не решён за \(Int(seconds)) с.",
                "The challenge was not solved within \(Int(seconds)) s."
            )
        case .overloaded:
            return MSLocalization.text(
                "Решатель занят: превышен лимит одновременных запросов.",
                "The solver is busy: the concurrency limit was exceeded."
            )
        case let .upstream(status, message):
            return MSLocalization.text(
                "Решатель вернул ошибку HTTP \(status): \(message)",
                "The solver returned HTTP \(status): \(message)"
            )
        case let .challengeFailed(message):
            return MSLocalization.text(
                "Cloudflare не пройден: \(message)",
                "Cloudflare was not passed: \(message)"
            )
        case let .invalidResponse(message):
            return MSLocalization.text(
                "Некорректный ответ решателя: \(message)",
                "Invalid solver response: \(message)"
            )
        }
    }
}

/// Ограничения для процесса решателя. Значения передаются как переменные
/// окружения и применяются внутри встроенного решателя.
struct SolverLimits: Codable, Sendable, Equatable {
    var maxConcurrency: Int
    var requestTimeoutSeconds: Int
    var sessionIdleSeconds: Int
    var memoryLimitMB: Int
    var queueTimeoutSeconds: Int

    init(
        maxConcurrency: Int = 2,
        requestTimeoutSeconds: Int = 120,
        sessionIdleSeconds: Int = 90,
        memoryLimitMB: Int = 1024,
        queueTimeoutSeconds: Int = 30
    ) {
        self.maxConcurrency = max(1, maxConcurrency)
        self.requestTimeoutSeconds = max(5, requestTimeoutSeconds)
        self.sessionIdleSeconds = max(10, sessionIdleSeconds)
        self.memoryLimitMB = max(128, memoryLimitMB)
        self.queueTimeoutSeconds = max(1, queueTimeoutSeconds)
    }

    var environment: [String: String] {
        [
            "MAX_CONCURRENCY": String(maxConcurrency),
            "REQUEST_TIMEOUT_SECONDS": String(requestTimeoutSeconds),
            "SESSION_IDLE_SECONDS": String(sessionIdleSeconds),
            "MAX_MEMORY_MB": String(memoryLimitMB),
            "QUEUE_TIMEOUT_SECONDS": String(queueTimeoutSeconds),
        ]
    }

    /// Жёсткий предел одного запроса, ограниченный настроенным максимумом.
    func clampMaxTimeout(milliseconds: Int) -> Int {
        let requested = milliseconds > 0 ? milliseconds : requestTimeoutSeconds * 1000
        return min(requested, requestTimeoutSeconds * 1000)
    }
}
