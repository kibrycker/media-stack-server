import Foundation

/// Вносит управляемые приложением значения в `settings.json` Transmission,
/// не отбрасывая пользовательские настройки (ограничения скорости,
/// чёрные списки и так далее).
struct TransmissionSettingsFile: Sendable {
    let fileURL: URL

    static func url(configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent("settings.json")
    }

    struct Required: Sendable, Equatable {
        var rpcPort: Int
        var peerPort: Int
        var downloadDirectory: String
        var username: String
        var password: String
        var rpcBindAddress: String = "127.0.0.1"
    }

    /// Записывает обязательные значения. Существующие посторонние ключи
    /// остаются нетронутыми.
    @discardableResult
    func ensure(_ required: Required) throws -> Bool {
        var object: [String: Any] = [:]
        if let data = try? Data(contentsOf: fileURL),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            object = existing
        }

        let managed: [String: Any] = [
            "rpc-enabled": true,
            "rpc-port": required.rpcPort,
            "rpc-bind-address": required.rpcBindAddress,
            "rpc-whitelist-enabled": false,
            "rpc-authentication-required": true,
            "rpc-username": required.username,
            "rpc-password": required.password,
            "download-dir": required.downloadDirectory,
            "incomplete-dir-enabled": false,
            "peer-port": required.peerPort,
            "peer-port-random-on-start": false,
            "port-forwarding-enabled": false,
            "dht-enabled": true,
            "pex-enabled": true,
            "lpd-enabled": false,
            "utp-enabled": true,
            "start-added-torrents": true,
            "rename-partial-files": true,
        ]

        var changed = false
        for (key, value) in managed {
            if !Self.equal(object[key], value) {
                object[key] = value
                changed = true
            }
        }
        guard changed else { return false }

        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(to: fileURL, options: .atomic)
        return true
    }

    private static func equal(_ lhs: Any?, _ rhs: Any) -> Bool {
        switch (lhs, rhs) {
        case let (lhs as String, rhs as String): return lhs == rhs
        case let (lhs as Int, rhs as Int): return lhs == rhs
        case let (lhs as Bool, rhs as Bool): return lhs == rhs
        case let (lhs as Double, rhs as Int): return lhs == Double(rhs)
        default: return false
        }
    }
}

/// Минимальный RPC-клиент Transmission с рукопожатием CSRF session-id.
final class TransmissionClient: @unchecked Sendable {
    private let baseURL: URL
    private let username: String
    private let password: String
    private let lock = NSLock()
    private var sessionID: String?

    init(port: Int, username: String, password: String) {
        self.baseURL = URL(string: "http://127.0.0.1:\(port)/transmission/rpc")!
        self.username = username
        self.password = password
    }

    func sessionGet() async throws -> JSONValue {
        try await call(method: "session-get")
    }

    func sessionSet(_ arguments: [String: JSONValue]) async throws {
        _ = try await call(method: "session-set", arguments: arguments)
    }

    private func call(
        method: String,
        arguments: [String: JSONValue] = [:]
    ) async throws -> JSONValue {
        let payload: JSONValue = .object([
            "method": .string(method),
            "arguments": .object(arguments),
        ])
        let body = try JSONEncoder().encode(payload)

        for attempt in 0..<2 {
            var request = URLRequest(url: baseURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 30
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let credentials = Data("\(username):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
            if let sessionID = currentSessionID() {
                request.setValue(sessionID, forHTTPHeaderField: "X-Transmission-Session-Id")
            }

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw HTTPError.transport(MSLocalization.text(
                    "Transmission вернул не HTTP-ответ",
                    "Transmission returned a non-HTTP response"
                ))
            }
            if http.statusCode == 409, attempt == 0,
               let id = http.value(forHTTPHeaderField: "X-Transmission-Session-Id") {
                setSessionID(id)
                continue
            }
            guard (200..<300).contains(http.statusCode) else {
                throw HTTPError.status(
                    code: http.statusCode,
                    body: String(data: data, encoding: .utf8) ?? ""
                )
            }
            let json = try JSONDecoder().decode(JSONValue.self, from: data)
            if json["result"]?.stringValue != "success" {
                throw HTTPError.decoding(
                    "Transmission: \(json["result"]?.stringValue ?? "unknown error")"
                )
            }
            return json["arguments"] ?? .null
        }
        throw HTTPError.transport(MSLocalization.text(
                "Transmission не принял RPC-сессию",
                "Transmission did not accept the RPC session"
            ))
    }

    private func currentSessionID() -> String? {
        lock.withLock { sessionID }
    }

    private func setSessionID(_ value: String) {
        lock.withLock { sessionID = value }
    }
}
