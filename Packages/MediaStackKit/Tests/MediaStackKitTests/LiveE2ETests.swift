import Foundation
import XCTest
@testable import MediaStackKit

/// Сквозная проверка против поставляемого стека. Пропускается, если не включена
/// явно, потому что запускает восемь реальных серверов и требует доступа в сеть
/// к TMDB:
///
///     MEDIASTACK_E2E=1 swift test --filter LiveE2ETests
private enum E2EError: Error, CustomStringConvertible {
    case timeout(String)

    var description: String {
        switch self {
        case let .timeout(what): "Timed out waiting for \(what)"
        }
    }
}

final class LiveE2ETests: XCTestCase {
    override func setUpWithError() throws {
        executionTimeAllowance = 900
    }

    func testSeerrRequestAndProwlarrRepair() async throws {
        guard ProcessInfo.processInfo.environment["MEDIASTACK_E2E"] == "1" else {
            throw XCTSkip("Set MEDIASTACK_E2E=1 to run the live stack test")
        }

        let repo = try Self.repositoryRoot()
        let vendor = repo.appendingPathComponent("Vendor/components", isDirectory: true)
        guard FileManager.default.fileExists(atPath: vendor.path) else {
            throw XCTSkip("Vendor tree is missing; run Scripts/vendor-all.sh first")
        }

        let catalog = try ComponentCatalog.load(
            from: repo.appendingPathComponent("Resources/components.lock.json")
        )

        var settings = AppSettings.defaults()
        var ports: [ComponentID: Int] = [:]
        var usedPorts: Set<Int> = []
        for manifest in catalog.components {
            let port = TestSupport.freePort(excluding: usedPorts)
            usedPorts.insert(port)
            ports[manifest.componentID] = port
            settings.ports[manifest.id] = port
        }

        var executables: [ComponentID: URL] = [:]
        for manifest in catalog.components {
            let executable = vendor
                .appendingPathComponent(manifest.directory, isDirectory: true)
                .appendingPathComponent(manifest.executable)
            guard FileManager.default.isExecutableFile(atPath: executable.path) else {
                throw XCTSkip("Missing vendored executable \(executable.path)")
            }
            executables[manifest.componentID] = executable
        }

        let root = try TestSupport.makeTemporaryDirectory()
        let keepArtifacts = ProcessInfo.processInfo.environment["MEDIASTACK_E2E_KEEP"] == "1"
        defer {
            if keepArtifacts {
                print("E2E artifacts kept at \(root.path)")
            } else {
                try? FileManager.default.removeItem(at: root)
            }
        }
        let layout = TestSupport.makeLayout(root: root)
        try layout.createBaseDirectories()

        let secrets = InMemorySecretStore()
        let preparation = ComponentPreparation(
            catalog: catalog,
            layout: layout,
            settings: settings,
            secrets: SecretProvisioner(store: secrets)
        )

        let ffmpeg = try Self.ffmpeg(in: repo)
        let supervisor = ProcessSupervisor(
            configuration: SupervisorConfiguration(
                catalog: catalog,
                layout: layout,
                executables: executables,
                ports: ports,
                autoStart: [:],
                autoRestart: [:],
                stopTimeout: .seconds(10),
                shimURL: repo.appendingPathComponent(
                    "Resources/MediaStackSupervisorShim"
                ),
                toolPaths: ["ffmpeg": ffmpeg.path],
                prepare: { id, port in
                    try preparation.prepare(id, port: port)
                }
            )
        )

        let engine = try ProvisioningEngine(
            catalog: catalog,
            layout: layout,
            settings: settings,
            secrets: secrets,
            store: ProvisioningLedgerStore(
                fileURL: layout.stateDirectory.appendingPathComponent("provisioning.json")
            ),
            steps: ProvisioningPlan(preparation: preparation).steps()
        )

        do {
            await supervisor.startAll()
            let outcomes = await engine.provisionAll { id in
                await supervisor.status(for: id).state.isRunning
            }
            for (id, outcome) in outcomes.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                print("provision \(id.rawValue): \(outcome)")
                if case let .failed(step, message) = outcome {
                    XCTFail("\(id.rawValue) failed at \(step): \(message)")
                }
            }
            for status in await supervisor.allStatuses() {
                print(
                    "status \(status.id.rawValue): \(status.state)"
                        + (status.error.map { " — \($0)" } ?? "")
                )
            }

            // 5.7: поиск в Seerr -> запрос -> фильм в Radarr.
            let seerrKey = try XCTUnwrap(
                try secrets.secret(for: ProvisioningSecretKey.seerrAPIKey)
            )
            let seerr = HTTPClient(
                baseURL: URL(string: "http://127.0.0.1:\(ports[ComponentID("seerr")]!)")!,
                defaultHeaders: ["X-API-Key": seerrKey],
                timeout: 60
            )
            let seerrMovieID = try await Self.waitForSeerrMovie(seerr)
            print("seerr selected tmdb id \(seerrMovieID)")

            let requestBody = try JSONEncoder().encode(
                JSONValue.object([
                    "mediaType": .string("movie"),
                    "mediaId": .number(Double(seerrMovieID)),
                    "seasons": .array([]),
                    "is4k": .bool(false),
                ])
            )
            let requestResult = try await seerr.request(
                "POST",
                path: "/api/v1/request",
                headers: ["Content-Type": "application/json"],
                body: requestBody
            )
            XCTAssertTrue(requestResult.isSuccess, requestResult.text())

            let radarrKey = try XCTUnwrap(
                try secrets.secret(for: ProvisioningSecretKey.radarrAPIKey)
            )
            let radarr = HTTPClient(
                baseURL: URL(string: "http://127.0.0.1:\(ports[ComponentID("radarr")]!)")!,
                defaultHeaders: ["X-Api-Key": radarrKey],
                timeout: 60
            )
            try await Self.waitUntil("Radarr movie \(seerrMovieID)") {
                let movies = try await radarr.getJSON("/api/v3/movie").arrayValue ?? []
                return movies.contains { $0["tmdbId"]?.intValue == seerrMovieID }
            }

            // 5.9: удалить приложения Prowlarr, обнаружить сломанные связи и починить.
            let prowlarrKey = try XCTUnwrap(
                try secrets.secret(for: ProvisioningSecretKey.prowlarrAPIKey)
            )
            let prowlarr = HTTPClient(
                baseURL: URL(string: "http://127.0.0.1:\(ports[ComponentID("prowlarr")]!)")!,
                defaultHeaders: ["X-Api-Key": prowlarrKey],
                timeout: 60
            )
            let applications = try await prowlarr.getJSON("/api/v1/applications").arrayValue ?? []
            XCTAssertFalse(applications.isEmpty)
            for application in applications {
                guard let id = application["id"]?.intValue else { continue }
                let deleted = try await prowlarr.request(
                    "DELETE",
                    path: "/api/v1/applications/\(id)"
                )
                XCTAssertTrue(deleted.isSuccess, deleted.text())
            }

            let inspector = IntegrationInspector(preparation: preparation)
            let map = IntegrationMap()
            for linkID in ["prowlarr.sonarr", "prowlarr.radarr"] {
                let link = try XCTUnwrap(map.link(id: linkID))
                let state = await inspector.check(link)
                XCTAssertTrue(state.isBroken, "\(linkID) should be broken, got \(state)")
            }

            let repair = await engine.repair(
                steps: ["prowlarr.applications"],
                of: ComponentID("prowlarr"),
                isReady: { id in await supervisor.status(for: id).state.isRunning }
            )
            XCTAssertEqual(repair, .completed(executed: 1), "repair returned \(repair)")

            for linkID in ["prowlarr.sonarr", "prowlarr.radarr"] {
                let link = try XCTUnwrap(map.link(id: linkID))
                try await Self.waitUntil(linkID) {
                    await inspector.check(link) == .ok
                }
            }
        } catch {
            await supervisor.shutdown(totalDeadline: .seconds(30))
            throw error
        }

        await supervisor.shutdown(totalDeadline: .seconds(30))
        let stillRunning = await supervisor.isAnyProcessRunning()
        XCTAssertFalse(stillRunning, "processes survived shutdown")
        for port in ports.values {
            try await Self.waitUntil("port \(port) to be released", timeout: 10) {
                PortChecker.isFree(port: port)
            }
        }
    }

    // MARK: - Вспомогательные методы

    private static func repositoryRoot() throws -> URL {
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while url.path != "/" {
            let manifest = url.appendingPathComponent("Resources/components.lock.json")
            if FileManager.default.fileExists(atPath: manifest.path) {
                return url
            }
            url.deleteLastPathComponent()
        }
        throw XCTSkip("Could not locate repository root from \(#filePath)")
    }

    private static func ffmpeg(in repo: URL) throws -> URL {
        let base = repo.appendingPathComponent("Vendor/tools/ffmpeg", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: base,
            includingPropertiesForKeys: nil
        ) else {
            throw XCTSkip("ffmpeg tree is missing at \(base.path)")
        }
        for case let url as URL in enumerator
        where url.lastPathComponent == "ffmpeg"
            && FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        throw XCTSkip("ffmpeg executable not found under \(base.path)")
    }

    private static func waitForSeerrMovie(_ seerr: HTTPClient) async throws -> Int {
        var lastError: String?
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            do {
                let result = try await seerr.getJSON(
                    "/api/v1/search",
                    query: [
                        URLQueryItem(name: "query", value: "Fight Club"),
                        URLQueryItem(name: "page", value: "1"),
                    ]
                )
                let results = result["results"]?.arrayValue ?? []
                if let movie = results.first(where: {
                    $0["mediaType"]?.stringValue == "movie"
                }), let id = movie["id"]?.intValue {
                    return id
                }
            } catch {
                lastError = error.localizedDescription
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw E2EError.timeout(
            "Seerr TMDB search" + (lastError.map { " (last error: \($0))" } ?? "")
        )
    }

    private static func waitUntil(
        _ what: String,
        timeout: TimeInterval = 120,
        _ condition: () async throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .seconds(2))
        }
        if try await condition() { return }
        throw E2EError.timeout(what)
    }
}
