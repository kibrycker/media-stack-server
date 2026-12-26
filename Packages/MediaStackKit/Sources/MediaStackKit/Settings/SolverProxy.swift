import Darwin
import Foundation

/// Строит окружение, которое потребляет pydantic-настройки Byparr. Значения
/// применяются только к процессу солвера.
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

/// Стандартные переменные прокси, понимаемые .NET-компонентами (Jellyfin,
/// Radarr и Sonarr). В отличие от переменных солвера, они создаются только
/// когда пользователь явно выбрал компонент для метаданных через прокси.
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
            // Инструменты на Node читают строчное написание; .NET-компоненты
            // принимают оба, поэтому одного списка хватает всем рантаймам.
            "no_proxy": bypass,
        ]
    }

    /// Хосты, которые никогда не должны идти через прокси: loopback,
    /// link-local и частные диапазоны, а также все адреса локальных
    /// интерфейсов, чтобы вызовы между компонентами по локальной сети
    /// оставались прямыми, даже если рантайм игнорирует записи CIDR в
    /// `NO_PROXY`. `extra` дописывает собственные записи пользователя из
    /// `proxy.bypassHosts`.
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

    /// Разбирает свободный список пользователя по запятым, точкам с запятой
    /// и пробелам.
    static func parseExtraBypass(_ raw: String) -> [String] {
        raw.split { $0 == "," || $0 == ";" || $0.isWhitespace }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Адреса IPv4/IPv6, назначенные этой машине в данный момент.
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
            // Адрес wildcard для bind — это не адрес назначения.
            if host == "0.0.0.0" || host == "::" { continue }
            addresses.append(host)
        }
        return addresses
    }

    /// Подставляет учётные данные в настроенный адрес. `URLComponents`
    /// кодирует зарезервированные символы, поэтому пароли с `@` или `:`
    /// работают.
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
