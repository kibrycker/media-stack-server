import Foundation

/// Small client for the Jellyfin server API used by first-run provisioning.
///
/// The wizard is deliberately driven through the official startup endpoints so
/// the server ends in exactly the state a user would produce with the web
/// wizard, only without showing it.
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

    /// Waits until the full Jellyfin API is serving requests.
    ///
    /// Jellyfin 12 first exposes a small setup app on the same port. Its
    /// `/System/Info/Public` response uses camelCase keys and disappears while
    /// the main server takes over; the real server answers with PascalCase.
    /// Requiring the `StartupWizardCompleted` key avoids starting the wizard
    /// during that handoff.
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

    /// Completes the wizard only when it has not been completed before.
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
        // Jellyfin 12 creates the first user lazily. `POST /Startup/User`
        // returns 404 until `GET /Startup/User` has initialized that user.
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

    /// Returns the first key owned by this app, creating it when absent.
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

    /// Checks whether a stored token still belongs to a live server key.
    ///
    /// Jellyfin answers `401` for unknown tokens, which is the case after the
    /// server database is recreated or the key is deleted in the web UI. A
    /// reachable server that rejects the token is a definitive answer; any
    /// other error is surfaced so provisioning does not throw away a key just
    /// because the server was briefly unavailable.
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

    /// Adds a library unless one of the requested paths is already indexed by
    /// an existing library. When a library with this name exists but does not
    /// index the folder — the media directory changed while the old library
    /// keeps its old path — the folder is added to that library instead of
    /// creating a second library with the same name. Repeating the call is a
    /// no-op on the server side as well.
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
            // A library under another name already serves this folder; adding
            // one more would only duplicate the content in the Jellyfin UI.
            return false
        }
        if existing.contains(where: { $0["Name"]?.stringValue == name }) {
            // Same name, new folder: point the existing library at the folder
            // rather than creating a duplicate-named library. The server adds
            // the path unconditionally, so the coverage check above must have
            // ruled out that any library already indexes it.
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

    /// Points an existing virtual folder at one more folder. Jellyfin appends
    /// the path even when it is already there, so the caller must have checked
    /// that the library does not index it yet.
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
    /// The `Locations` array of a `/Library/VirtualFolders` entry.
    var libraryLocations: [String] {
        self["Locations"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }
}

/// Decides whether an existing Jellyfin library already indexes a folder.
///
/// Shared by the connection check and by provisioning so the two can never
/// disagree: the check must not report a missing library while provisioning
/// refuses to create a duplicate for the very same path.
enum JellyfinLibraryCoverage {
    static func covers(locations: [String], path: String) -> Bool {
        locations.contains { covers(location: $0, path: path) }
    }

    /// A library at `location` indexes `path` when they are the same folder or
    /// `path` lives inside it — Jellyfin scans subfolders recursively. A
    /// sibling such as `/media/Movies2` is not covered by `/media/Movies`.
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
