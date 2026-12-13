import Foundation

/// Identifies one *arr application and the API version it speaks.
struct ServarrKind: Sendable, Hashable {
    let rawValue: String
    let apiVersion: String

    static let sonarr = ServarrKind(rawValue: "sonarr", apiVersion: "v3")
    static let radarr = ServarrKind(rawValue: "radarr", apiVersion: "v3")
    static let prowlarr = ServarrKind(rawValue: "prowlarr", apiVersion: "v1")

    var displayName: String {
        switch rawValue {
        case "sonarr": "Sonarr"
        case "radarr": "Radarr"
        case "prowlarr": "Prowlarr"
        default: rawValue.capitalized
        }
    }
}

enum ServarrConfigFileError: Error, LocalizedError {
    case unreadable(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case let .unreadable(path):
            return MSLocalization.text(
                "Не удалось прочитать конфигурацию \(path)",
                "Failed to read configuration \(path)"
            )
        case let .writeFailed(path):
            return MSLocalization.text(
                "Не удалось записать конфигурацию \(path)",
                "Failed to write configuration \(path)"
            )
        }
    }
}

/// Owns `config.xml` of a Servarr application.
///
/// The file must exist before the first start so the app controls the port and
/// the API key. On later starts only app-managed fields are refreshed; a user's
/// own changes to other fields are preserved.
enum ServarrConfigFile {
    static let fileName = "config.xml"

    /// The subset of `config.xml` that decides whether the web UI is protected.
    struct State: Sendable, Equatable {
        var bindAddress: String
        var authenticationMethod: String
        var authenticationRequired: String
    }

    struct Values: Sendable, Equatable {
        var port: Int
        var apiKey: String
        var bindAddress: String = "127.0.0.1"
        var urlBase: String = ""

        func matches(_ document: XMLDocument) -> Bool {
            let root = document.rootElement()
            return root?.elements(forName: "Port").first?.stringValue == String(port)
                && root?.elements(forName: "ApiKey").first?.stringValue == apiKey
                && root?.elements(forName: "BindAddress").first?.stringValue == bindAddress
                && (root?.elements(forName: "UrlBase").first?.stringValue ?? "") == urlBase
        }
    }

    static func url(in dataDirectory: URL) -> URL {
        dataDirectory.appendingPathComponent(fileName)
    }

    static func existingAPIKey(in dataDirectory: URL) -> String? {
        let fileURL = url(in: dataDirectory)
        guard let document = try? XMLDocument(
            contentsOf: fileURL,
            options: [.nodePreserveWhitespace]
        ) else { return nil }
        return document.rootElement()?
            .elements(forName: "ApiKey")
            .first?
            .stringValue
    }

    /// Reads the fields written when the component itself saves its host
    /// settings (the authentication form does this, for example).
    static func state(in dataDirectory: URL) -> State? {
        let fileURL = url(in: dataDirectory)
        guard let document = try? XMLDocument(
            contentsOf: fileURL,
            options: [.nodePreserveWhitespace]
        ), let root = document.rootElement() else {
            return nil
        }
        func value(_ name: String) -> String {
            root.elements(forName: name).first?.stringValue ?? ""
        }
        return State(
            bindAddress: value("BindAddress"),
            authenticationMethod: value("AuthenticationMethod"),
            authenticationRequired: value("AuthenticationRequired")
        )
    }

    /// `true` when the web UI demands a login from every client, including
    /// clients on the local network. Only then is binding to all interfaces
    /// safe.
    static func hasWorkingAuthentication(_ state: State) -> Bool {
        let method = state.authenticationMethod.lowercased()
        return (method == "forms" || method == "basic")
            && state.authenticationRequired.lowercased() == "enabled"
    }

    /// Creates or updates `config.xml` and returns the effective API key.
    @discardableResult
    static func ensure(
        dataDirectory: URL,
        values: Values
    ) throws -> String {
        let fileURL = url(in: dataDirectory)
        try FileManager.default.createDirectory(
            at: dataDirectory,
            withIntermediateDirectories: true
        )

        if FileManager.default.fileExists(atPath: fileURL.path) {
            guard let document = try? XMLDocument(
                contentsOf: fileURL,
                options: [.nodePreserveWhitespace]
            ), let root = document.rootElement() else {
                throw ServarrConfigFileError.unreadable(fileURL.path)
            }
            let effectiveKey = root.elements(forName: "ApiKey").first?.stringValue
                ?? values.apiKey
            let effective = Values(
                port: values.port,
                apiKey: effectiveKey,
                bindAddress: values.bindAddress,
                urlBase: values.urlBase
            )
            if effective.matches(document) {
                return effectiveKey
            }
            set(root, "Port", String(effective.port))
            set(root, "ApiKey", effective.apiKey)
            set(root, "BindAddress", effective.bindAddress)
            set(root, "UrlBase", effective.urlBase)
            set(root, "LaunchBrowser", "False")
            try write(document, to: fileURL)
            return effective.apiKey
        }

        let document = XMLDocument()
        let root = XMLElement(name: "Config")
        document.setRootElement(root)
        for (name, value) in [
            ("BindAddress", values.bindAddress),
            ("Port", String(values.port)),
            ("SslPort", String(values.port + 1)),
            ("EnableSsl", "False"),
            ("LaunchBrowser", "False"),
            ("ApiKey", values.apiKey),
            ("AuthenticationMethod", "None"),
            ("AuthenticationRequired", "DisabledForLocalAddresses"),
            ("Branch", "main"),
            ("LogLevel", "info"),
            ("SslCertPath", ""),
            ("SslCertPassword", ""),
            ("UrlBase", values.urlBase),
            ("InstanceName", ""),
        ] {
            root.addChild(XMLElement(name: name, stringValue: value))
        }
        try write(document, to: fileURL)
        return values.apiKey
    }

    private static func set(_ root: XMLElement, _ name: String, _ value: String) {
        if let element = root.elements(forName: name).first {
            element.stringValue = value
        } else {
            root.addChild(XMLElement(name: name, stringValue: value))
        }
    }

    private static func write(_ document: XMLDocument, to url: URL) throws {
        let data = document.xmlData(options: [.nodePrettyPrint])
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw ServarrConfigFileError.writeFailed(url.path)
        }
    }
}

/// Client for the Sonarr/Radarr/Prowlarr HTTP API.
struct ServarrClient: Sendable {
    let kind: ServarrKind
    let client: HTTPClient

    init(kind: ServarrKind, port: Int, apiKey: String) {
        self.kind = kind
        var client = HTTPClient(
            baseURL: URL(string: "http://127.0.0.1:\(port)")!,
            defaultHeaders: ["X-Api-Key": apiKey],
            timeout: 60
        )
        client.defaultHeaders["Accept"] = "application/json"
        self.client = client
    }

    private var prefix: String { "/api/\(kind.apiVersion)" }

    func systemStatus() async throws -> JSONValue {
        try await client.getJSON("\(prefix)/system/status")
    }

    func hostConfig() async throws -> JSONValue {
        try await client.getJSON("\(prefix)/config/host")
    }

    @discardableResult
    func updateHostConfig(_ value: JSONValue) async throws -> JSONValue {
        try await client.putJSON("\(prefix)/config/host", value)
    }

    func rootFolders() async throws -> [JSONValue] {
        (try await client.getJSON("\(prefix)/rootfolder")).arrayValue ?? []
    }

    /// Adds a root folder unless one with the same path exists.
    @discardableResult
    func ensureRootFolder(path: String) async throws -> JSONValue? {
        let existing = try await rootFolders()
        if let match = existing.first(where: {
            $0["path"]?.stringValue?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                == path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }) {
            return match
        }
        return try await client.postJSON("\(prefix)/rootfolder", ["path": .string(path)])
    }

    func downloadClients() async throws -> [JSONValue] {
        (try await client.getJSON("\(prefix)/downloadclient")).arrayValue ?? []
    }

    func downloadClientSchema() async throws -> [JSONValue] {
        (try await client.getJSON("\(prefix)/downloadclient/schema")).arrayValue ?? []
    }

    func qualityProfiles() async throws -> [JSONValue] {
        (try await client.getJSON("\(prefix)/qualityprofile")).arrayValue ?? []
    }

    func applications() async throws -> [JSONValue] {
        (try await client.getJSON("\(prefix)/applications")).arrayValue ?? []
    }

    func applicationSchema() async throws -> [JSONValue] {
        (try await client.getJSON("\(prefix)/applications/schema")).arrayValue ?? []
    }

    func indexerProxies() async throws -> [JSONValue] {
        (try await client.getJSON("\(prefix)/indexerproxy")).arrayValue ?? []
    }

    func indexerProxySchema() async throws -> [JSONValue] {
        (try await client.getJSON("\(prefix)/indexerproxy/schema")).arrayValue ?? []
    }

    @discardableResult
    func createDownloadClient(
        template: APISchemaTemplate,
        name: String,
        overrides: [String: JSONValue]
    ) async throws -> JSONValue {
        var resource = template.rendered(overrides)
        resource["name"] = .string(name)
        if resource["enable"] == nil { resource["enable"] = .bool(true) }
        if resource["protocol"] == nil { resource["protocol"] = .string("torrent") }
        if resource["priority"] == nil { resource["priority"] = .number(1) }
        if resource["tags"] == nil { resource["tags"] = .array([]) }
        return try await client.postJSON("\(prefix)/downloadclient", resource)
    }

    @discardableResult
    func createApplication(
        template: APISchemaTemplate,
        name: String,
        overrides: [String: JSONValue]
    ) async throws -> JSONValue {
        var resource = template.rendered(overrides)
        resource["name"] = .string(name)
        if resource["syncLevel"] == nil { resource["syncLevel"] = .string("fullSync") }
        if resource["tags"] == nil { resource["tags"] = .array([]) }
        return try await client.postJSON("\(prefix)/applications", resource)
    }

    @discardableResult
    func createIndexerProxy(
        template: APISchemaTemplate,
        name: String,
        overrides: [String: JSONValue]
    ) async throws -> JSONValue {
        var resource = template.rendered(overrides)
        resource["name"] = .string(name)
        if resource["tags"] == nil { resource["tags"] = .array([]) }
        return try await client.postJSON("\(prefix)/indexerproxy", resource)
    }
}
