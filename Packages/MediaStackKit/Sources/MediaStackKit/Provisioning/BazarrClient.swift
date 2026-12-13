import CryptoKit
import Foundation

/// Bazarr keeps its settings in `config/config.yaml` under the data directory.
/// Connections to Sonarr/Radarr are written *before* the first start so Bazarr
/// reads them during boot; only the language profile lives in Bazarr's database
/// and is created through the API.
struct BazarrConfigFile: Sendable {
    let fileURL: URL

    static func url(dataDirectory: URL) -> URL {
        dataDirectory
            .appendingPathComponent("config", isDirectory: true)
            .appendingPathComponent("config.yaml")
    }

    struct Arr: Sendable {
        var port: Int
        var apiKey: String
    }

    struct Auth: Sendable {
        var username: String
        var passwordHash: String
    }

    /// Bazarr stores the password as a lowercase MD5 hex digest.
    static func passwordHash(_ password: String) -> String {
        Insecure.MD5.hash(data: Data(password.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// Merges the app-managed keys into the existing YAML file. Every other key
    /// (providers, notifications, backup policy) is preserved verbatim.
    @discardableResult
    func ensure(
        apiKey: String,
        sonarr: Arr,
        radarr: Arr,
        ip: String = "127.0.0.1",
        auth: Auth? = nil,
        languageProfileID: Int = 1
    ) throws -> Bool {
        var text = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? "---\n"
        if !text.hasSuffix("\n") { text += "\n" }

        var authValues: [(String, String)] = [
            ("apikey", Self.scalar(apiKey)),
        ]
        if let auth {
            authValues.append(contentsOf: [
                ("type", "basic"),
                ("username", Self.scalar(auth.username)),
                ("password", Self.scalar(auth.passwordHash)),
            ])
        }

        let updates: [(String, [(String, String)])] = [
            ("auth", authValues),
            ("general", [
                ("ip", ip),
                ("use_sonarr", "true"),
                ("use_radarr", "true"),
                ("serie_default_enabled", "true"),
                ("serie_default_profile", "'\(languageProfileID)'"),
                ("movie_default_enabled", "true"),
                ("movie_default_profile", "'\(languageProfileID)'"),
            ]),
            ("sonarr", [
                ("ip", "127.0.0.1"),
                ("port", String(sonarr.port)),
                ("base_url", "''"),
                ("ssl", "false"),
                ("apikey", Self.scalar(sonarr.apiKey)),
            ]),
            ("radarr", [
                ("ip", "127.0.0.1"),
                ("port", String(radarr.port)),
                ("base_url", "''"),
                ("ssl", "false"),
                ("apikey", Self.scalar(radarr.apiKey)),
            ]),
        ]

        var changed = false
        for (section, values) in updates {
            let updated = Self.apply(section: section, values: values, to: text)
            if updated != text {
                changed = true
                text = updated
            }
        }

        guard changed else { return false }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: fileURL, options: .atomic)
        return true
    }

    private static func scalar(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }

    private static func apply(
        section: String,
        values: [(String, String)],
        to text: String
    ) -> String {
        var lines = text.components(separatedBy: "\n")
        guard let header = lines.firstIndex(where: {
            $0 == "\(section):" || $0 == "\(section): "
        }) else {
            while lines.last?.isEmpty == true { lines.removeLast() }
            lines.append("\(section):")
            lines.append(contentsOf: values.map { "  \($0.0): \($0.1)" })
            lines.append("")
            return lines.joined(separator: "\n")
        }

        var end = lines.count
        if header + 1 < lines.count {
            for index in (header + 1)..<lines.count {
                let line = lines[index]
                if line.isEmpty { continue }
                guard let first = line.first else { continue }
                if first != " " && first != "\t" && first != "#" {
                    end = index
                    break
                }
            }
        }

        for (key, value) in values {
            var replaced = false
            var index = header + 1
            while index < end {
                let line = lines[index]
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if !trimmed.hasPrefix("#"), trimmed.hasPrefix("\(key):") {
                    let indent = line.prefix { $0 == " " || $0 == "\t" }
                    lines[index] = "\(indent)\(key): \(value)"
                    replaced = true
                    break
                }
                index += 1
            }
            if !replaced {
                lines.insert("  \(key): \(value)", at: end)
                end += 1
            }
        }

        return lines.joined(separator: "\n")
    }
}

struct BazarrClient: Sendable {
    let client: HTTPClient
    let configURL: URL

    init(port: Int, dataDirectory: URL) {
        var http = HTTPClient(
            baseURL: URL(string: "http://127.0.0.1:\(port)")!,
            timeout: 60
        )
        http.defaultHeaders["Accept"] = "application/json"
        self.client = http
        self.configURL = BazarrConfigFile.url(dataDirectory: dataDirectory)
    }

    /// Reads the API key from Bazarr's own configuration file. The app writes
    /// the key before the first start, but reading it back lets a repaired or
    /// externally configured instance keep working.
    func apiKey() throws -> String? {
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else {
            return nil
        }
        var inAuth = false
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if !rawLine.hasPrefix(" ") && line == "auth:" {
                inAuth = true
                continue
            }
            if !rawLine.hasPrefix(" ") && !line.isEmpty {
                inAuth = false
            }
            if inAuth, line.hasPrefix("apikey:") {
                let value = line
                    .drop(while: { $0 != ":" })
                    .dropFirst()
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    func settings(apiKey: String) async throws -> JSONValue {
        try await get("/api/system/settings", apiKey: apiKey)
    }

    func health(apiKey: String) async throws -> [JSONValue] {
        try await get("/api/system/health", apiKey: apiKey)["data"]?.arrayValue ?? []
    }

    /// Returns the versions Bazarr itself reports for the connected *arr
    /// instances. A `nil` value means Bazarr has not contacted the instance yet.
    func arrVersions(apiKey: String) async throws -> (sonarr: String?, radarr: String?) {
        let data = try await get("/api/system/status", apiKey: apiKey)["data"]
        return (
            data?["sonarr_version"]?.stringValue,
            data?["radarr_version"]?.stringValue
        )
    }

    /// Applies only the fields the app manages. Used when repairing an instance
    /// that was reconfigured behind the app's back.
    func configureArrConnections(
        apiKey: String,
        sonarr: (port: Int, apiKey: String),
        radarr: (port: Int, apiKey: String),
        languages: [String]
    ) async throws {
        var fields: [(String, String)] = [
            ("settings-general-use_sonarr", "true"),
            ("settings-sonarr-ip", "127.0.0.1"),
            ("settings-sonarr-port", String(sonarr.port)),
            ("settings-sonarr-base_url", ""),
            ("settings-sonarr-ssl", "false"),
            ("settings-sonarr-apikey", sonarr.apiKey),
            ("settings-general-use_radarr", "true"),
            ("settings-radarr-ip", "127.0.0.1"),
            ("settings-radarr-port", String(radarr.port)),
            ("settings-radarr-base_url", ""),
            ("settings-radarr-ssl", "false"),
            ("settings-radarr-apikey", radarr.apiKey),
        ]
        fields.append(contentsOf: languages.map { ("languages-enabled", $0) })
        _ = try await client.postForm(
            "/api/system/settings",
            fields: fields,
            apiKey: apiKey
        )
    }

    /// Creates the default language profile used for new series and movies.
    /// Repeated calls replace the same profile id instead of adding another one.
    func ensureLanguageProfile(apiKey: String, languages: [String]) async throws {
        let profile: JSONValue = .array([
            .object([
                "profileId": .number(1),
                "name": .string("MediaStack"),
                "cutoff": .null,
                "items": .array(languages.enumerated().map { index, language in
                    .object([
                        "id": .number(Double(index + 1)),
                        "language": .string(language),
                        "audio_exclude": .string("False"),
                        "audio_only_include": .string("False"),
                        "hi": .string("False"),
                        "forced": .string("False"),
                    ])
                }),
                "mustContain": .array([]),
                "mustNotContain": .array([]),
                "originalFormat": .null,
                "tag": .null,
            ]),
        ])
        let text = String(data: try JSONEncoder().encode(profile), encoding: .utf8) ?? "[]"
        _ = try await client.postForm(
            "/api/system/settings",
            fields: [
                ("languages-profiles", text),
                ("settings-general-serie_default_enabled", "true"),
                ("settings-general-serie_default_profile", "1"),
                ("settings-general-movie_default_enabled", "true"),
                ("settings-general-movie_default_profile", "1"),
            ],
            apiKey: apiKey
        )
    }

    private func get(_ path: String, apiKey: String) async throws -> JSONValue {
        let result = try await client.request(
            "GET",
            path: path,
            headers: ["X-API-KEY": apiKey]
        )
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
        return try result.json()
    }
}

extension HTTPClient {
    func postForm(
        _ path: String,
        fields: [(String, String)],
        apiKey: String
    ) async throws -> HTTPResult {
        var components = URLComponents()
        components.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
        let body = Data((components.percentEncodedQuery ?? "").utf8)
        let result = try await request(
            "POST",
            path: path,
            headers: [
                "Content-Type": "application/x-www-form-urlencoded",
                "X-API-KEY": apiKey,
            ],
            body: body
        )
        guard result.isSuccess else {
            throw HTTPError.status(code: result.status, body: result.text())
        }
        return result
    }
}
