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
