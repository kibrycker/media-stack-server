import Foundation

/// Builds the environment consumed by Byparr's pydantic settings. The values are
/// applied only to the solver process.
enum SolverProxyEnvironment {
    static func make(
        proxy: ProxySettings,
        password: String?
    ) -> [String: String] {
        guard proxy.enabled else { return [:] }
        var environment = [
            "PROXY_SERVER": proxy.server.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
        let username = proxy.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !username.isEmpty {
            environment["PROXY_USERNAME"] = username
        }
        if let password, !password.isEmpty {
            environment["PROXY_PASSWORD"] = password
        }
        return environment
    }
}

/// Standard proxy variables understood by the .NET components (Jellyfin and
/// Radarr). Unlike the solver variables, these are only built when the user
/// explicitly allowed metadata requests through the proxy.
enum MetadataProxyEnvironment {
    static func make(
        proxy: ProxySettings,
        password: String?
    ) -> [String: String] {
        guard proxy.enabled, proxy.useForMetadata else { return [:] }
        guard let address = authenticatedAddress(proxy: proxy, password: password) else {
            return [:]
        }
        return [
            "HTTPS_PROXY": address,
            "HTTP_PROXY": address,
            "ALL_PROXY": address,
            "NO_PROXY": "127.0.0.1,localhost,::1",
        ]
    }

    /// Injects the credentials into the configured address. `URLComponents`
    /// percent-encodes reserved characters, so passwords with `@` or `:` work.
    static func authenticatedAddress(
        proxy: ProxySettings,
        password: String?
    ) -> String? {
        let raw = proxy.server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, var components = URLComponents(string: raw),
              components.host != nil else {
            return nil
        }
        let username = proxy.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !username.isEmpty {
            components.user = username
        }
        if let password, !password.isEmpty {
            components.password = password
        }
        return components.string
    }
}

enum SolverProxyError: Error, LocalizedError, Sendable {
    case applyFailed(String)

    var errorDescription: String? {
        switch self {
        case let .applyFailed(reason):
            return MSLocalization.text(
                "Не удалось применить прокси Solver: \(reason)",
                "Failed to apply the solver proxy: \(reason)"
            )
        }
    }
}
