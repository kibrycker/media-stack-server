import Darwin
import Foundation
import XCTest
@testable import MediaStackKit

enum TestSupport {
    static func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaStackTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func makeLayout(root: URL) -> DataLayout {
        DataLayout(
            applicationSupport: root.appendingPathComponent("Support", isDirectory: true),
            logs: root.appendingPathComponent("Logs", isDirectory: true),
            caches: root.appendingPathComponent("Caches", isDirectory: true)
        )
    }

    static func makeManifest(
        id: String,
        port: Int,
        dependsOn: [String] = [],
        health: HealthCheck? = nil
    ) -> ComponentManifest {
        ComponentManifest(
            id: id,
            displayName: id.capitalized,
            version: "1.0.0",
            directory: "\(id)/1.0.0",
            executable: id,
            defaultPort: port,
            health: health ?? HealthCheck(
                kind: .http,
                path: "/health",
                timeoutSeconds: 5,
                intervalSeconds: 0.2
            ),
            webPath: "/",
            dependsOn: dependsOn,
            license: "MIT"
        )
    }

    static func makeCatalog(_ manifests: [ComponentManifest]) throws -> ComponentCatalog {
        try ComponentCatalog(file: ComponentCatalogFile(components: manifests))
    }

    static func freePort(excluding: Set<Int> = []) -> Int {
        for port in 21000...28000
        where !excluding.contains(port) && PortChecker.isFree(port: port) {
            return port
        }
        fatalError("No free test port")
    }

    /// Привязывается и слушает `port`, моделируя чужой слушатель; вызывающий
    /// владеет возвращённым дескриптором. Слушатели IPv6 работают в
    /// двухрежимном режиме — так приложения Servarr привязывают свой wildcard-адрес.
    static func occupy(
        port: Int,
        family: Int32 = AF_INET,
        host: String = "127.0.0.1"
    ) throws -> Int32 {
        let descriptor = socket(family, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw MediaStackError.invalidPort(port)
        }
        var reuse: Int32 = 1
        setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reuse,
            socklen_t(MemoryLayout<Int32>.size)
        )

        if family == AF_INET6 {
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = in_port_t(UInt16(port).bigEndian)
            var onlyV6: Int32 = 0
            setsockopt(
                descriptor,
                IPPROTO_IPV6,
                IPV6_V6ONLY,
                &onlyV6,
                socklen_t(MemoryLayout<Int32>.size)
            )
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(
                        descriptor,
                        $0,
                        socklen_t(MemoryLayout<sockaddr_in6>.size)
                    )
                }
            }
            guard bound == 0, listen(descriptor, 1) == 0 else {
                close(descriptor)
                throw MediaStackError.portInUse(component: "test", port: port)
            }
            return descriptor
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
            close(descriptor)
            throw MediaStackError.invalidPort(port)
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(
                    descriptor,
                    $0,
                    socklen_t(MemoryLayout<sockaddr_in>.size)
                )
            }
        }
        guard bound == 0, listen(descriptor, 1) == 0 else {
            close(descriptor)
            throw MediaStackError.portInUse(component: "test", port: port)
        }
        return descriptor
    }

    @discardableResult
    static func writeScript(
        directory: URL,
        name: String,
        content: String
    ) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try content.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: url.path
        )
        return url
    }

    static func waitUntil(
        timeout: TimeInterval = 5,
        interval: TimeInterval = 0.05,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .seconds(interval))
        }
        return await condition()
    }

    static func pidExists(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0
    }

    static func makeSupervisor(
        manifests: [ComponentManifest],
        executables: [String: URL],
        root: URL,
        ports: [String: Int] = [:],
        autoStart: [String: Bool] = [:],
        autoRestart: [String: Bool] = [:],
        environment: [String: String] = [:],
        componentEnvironment: [String: [String: String]] = [:],
        portReleaseTimeout: Duration = .seconds(2),
        policy: RestartPolicy = RestartPolicy(
            maxAttempts: 3,
            initialDelaySeconds: 0.1,
            multiplier: 1
        )
    ) throws -> ProcessSupervisor {
        let catalog = try makeCatalog(manifests)
        let configuration = SupervisorConfiguration(
            catalog: catalog,
            layout: makeLayout(root: root),
            executables: Dictionary(
                uniqueKeysWithValues: executables.map { (ComponentID($0.key), $0.value) }
            ),
            ports: Dictionary(
                uniqueKeysWithValues: ports.map { (ComponentID($0.key), $0.value) }
            ),
            environment: environment,
            componentEnvironment: Dictionary(
                uniqueKeysWithValues: componentEnvironment.map {
                    (ComponentID($0.key), $0.value)
                }
            ),
            autoStart: Dictionary(
                uniqueKeysWithValues: autoStart.map { (ComponentID($0.key), $0.value) }
            ),
            autoRestart: Dictionary(
                uniqueKeysWithValues: autoRestart.map { (ComponentID($0.key), $0.value) }
            ),
            restartPolicy: policy,
            stopTimeout: .seconds(2),
            portReleaseTimeout: portReleaseTimeout,
            healthChecker: HealthChecker(),
            logRotator: LogRotator(maxBytes: 10 * 1024 * 1024, maxFiles: 3),
            shimURL: nil
        )
        return ProcessSupervisor(configuration: configuration)
    }
}
