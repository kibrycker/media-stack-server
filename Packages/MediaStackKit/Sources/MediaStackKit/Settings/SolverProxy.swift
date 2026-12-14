import Darwin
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

/// Standard proxy variables understood by the .NET components (Jellyfin,
/// Radarr and Sonarr). Unlike the solver variables, these are only built when
/// the user explicitly selected a component for metadata through the proxy.
enum MetadataProxyEnvironment {
    static func make(
        proxy: ProxySettings,
        password: String?
    ) -> [String: String] {
        guard proxy.enabled, !proxy.metadataComponents.isEmpty else { return [:] }
        guard let address = authenticatedAddress(proxy: proxy, password: password) else {
            return [:]
        }
        let bypass = bypassList(extra: proxy.bypassHosts)
        return [
            "HTTPS_PROXY": address,
            "HTTP_PROXY": address,
            "ALL_PROXY": address,
            "NO_PROXY": bypass,
            // Node-based tools read the lowercase spelling; the .NET
            // components accept both, so one list serves every runtime.
            "no_proxy": bypass,
        ]
    }

    /// Hosts that must never go through the proxy: loopback, link-local and
    /// the private ranges, plus every address of the local interfaces so that
    /// component-to-component calls over the LAN stay direct even when a
    /// runtime ignores CIDR entries in `NO_PROXY`. `extra` appends the
    /// user's own entries from `proxy.bypassHosts`.
    static func bypassList(extra: String = "") -> String {
        var hosts: [String] = [
            "127.0.0.1",
            "localhost",
            "::1",
            "10.0.0.0/8",
            "172.16.0.0/12",
            "192.168.0.0/16",
            "169.254.0.0/16",
        ]
        hosts.append(contentsOf: localInterfaceAddresses())
        hosts.append(contentsOf: parseExtraBypass(extra))
        var seen = Set<String>()
        let unique = hosts.filter { seen.insert($0).inserted }
        return unique.joined(separator: ",")
    }

    /// Splits the user's free-form list on commas, semicolons and whitespace.
    static func parseExtraBypass(_ raw: String) -> [String] {
        raw.split { $0 == "," || $0 == ";" || $0.isWhitespace }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// IPv4/IPv6 addresses currently assigned to this machine.
    private static func localInterfaceAddresses() -> [String] {
        var addresses: [String] = []
        var ifaddrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrs) == 0, let first = ifaddrs else { return [] }
        defer { freeifaddrs(ifaddrs) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let info = pointer.pointee
            guard let sa = info.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET)
                || sa.pointee.sa_family == UInt8(AF_INET6) else {
                continue
            }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                sa,
                socklen_t(sa.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            ) == 0 else {
                continue
            }
            let host = String(
                decoding: hostname.prefix(while: { $0 != 0 }).map {
                    UInt8(bitPattern: $0)
                },
                as: UTF8.self
            )
            // The wildcard bind address is not a destination.
            if host == "0.0.0.0" || host == "::" { continue }
            addresses.append(host)
        }
        return addresses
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
