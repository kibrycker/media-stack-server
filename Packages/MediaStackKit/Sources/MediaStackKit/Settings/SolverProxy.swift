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
