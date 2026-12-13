import Foundation
import XCTest
@testable import MediaStackKit

private enum ProvisioningTestError: Error {
    case boom
}

/// Records step executions and can fail a given step once.
private actor StepLog {
    private(set) var entries: [String] = []
    private var failOnce: Set<String> = []

    func failNext(_ step: String) {
        failOnce.insert(step)
    }

    func record(_ step: String) throws {
        if failOnce.remove(step) != nil {
            throw ProvisioningTestError.boom
        }
        entries.append(step)
    }

    func snapshot() -> [String] { entries }
}

final class ProvisioningTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = try TestSupport.makeTemporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testProvisioningIsIdempotent() async throws {
        let log = StepLog()
        let engine = try makeEngine(
            manifests: [TestSupport.makeManifest(id: "jellyfin", port: 8096)],
            steps: [
                ComponentID("jellyfin"): [
                    step("create-admin", log),
                    step("create-libraries", log),
                ],
            ]
        )

        let first = await engine.provision(ComponentID("jellyfin"))
        XCTAssertEqual(first, .completed(executed: 2))
        let afterFirst = await log.snapshot()
        XCTAssertEqual(afterFirst, ["create-admin", "create-libraries"])

        let second = await engine.provision(ComponentID("jellyfin"))
        XCTAssertEqual(second, .completed(executed: 0))
        let afterSecond = await log.snapshot()
        XCTAssertEqual(afterSecond, afterFirst, "completed steps must not run twice")

        let progress = await engine.progress(for: ComponentID("jellyfin"))
        XCTAssertTrue(progress.isComplete)
        XCTAssertEqual(progress.completedSteps, ["create-admin", "create-libraries"])
    }

    func testProvisioningResumesAfterFailure() async throws {
        let log = StepLog()
        await log.failNext("b")
        let engine = try makeEngine(
            manifests: [TestSupport.makeManifest(id: "sonarr", port: 8989)],
            steps: [
                ComponentID("sonarr"): [step("a", log), step("b", log), step("c", log)],
            ]
        )

        let failed = await engine.provision(ComponentID("sonarr"))
        guard case let .failed(step, _) = failed else {
            return XCTFail("Expected failure, got \(failed)")
        }
        XCTAssertEqual(step, "b")
        var entries = await log.snapshot()
        XCTAssertEqual(entries, ["a"], "only the steps before the failure ran")

        let progressAfterFailure = await engine.progress(for: ComponentID("sonarr"))
        XCTAssertEqual(progressAfterFailure.completedSteps, ["a"])
        XCTAssertFalse(progressAfterFailure.isComplete)
        XCTAssertNotNil(progressAfterFailure.lastError)

        let resumed = await engine.provision(ComponentID("sonarr"))
        XCTAssertEqual(resumed, .completed(executed: 2))
        entries = await log.snapshot()
        XCTAssertEqual(entries, ["a", "b", "c"], "the failed step and the rest run next time")

        let done = await engine.provision(ComponentID("sonarr"))
        XCTAssertEqual(done, .completed(executed: 0))
    }

    func testProvisioningWaitsForReadiness() async throws {
        let log = StepLog()
        let engine = try makeEngine(
            manifests: [TestSupport.makeManifest(id: "radarr", port: 7878)],
            steps: [ComponentID("radarr"): [step("configure", log)]]
        )

        let outcome = await engine.provision(ComponentID("radarr")) { _ in false }
        guard case .skipped = outcome else {
            return XCTFail("Expected skipped, got \(outcome)")
        }
        let entries = await log.snapshot()
        XCTAssertTrue(entries.isEmpty, "no API calls before readiness")
    }

    func testProvisionAllHonoursDependencies() async throws {
        let log = StepLog()
        await log.failNext("jellyfin")
        let engine = try makeEngine(
            manifests: [
                TestSupport.makeManifest(id: "jellyfin", port: 8096),
                TestSupport.makeManifest(
                    id: "sonarr",
                    port: 8989,
                    dependsOn: ["jellyfin"]
                ),
            ],
            steps: [
                ComponentID("jellyfin"): [step("jellyfin", log)],
                ComponentID("sonarr"): [step("sonarr", log)],
            ]
        )

        let first = await engine.provisionAll()
        guard case .failed = first[ComponentID("jellyfin")] else {
            return XCTFail("Expected jellyfin to fail")
        }
        guard case let .skipped(reason) = first[ComponentID("sonarr")] else {
            return XCTFail("Expected sonarr to be skipped")
        }
        XCTAssertTrue(reason.contains("jellyfin"))
        var entries = await log.snapshot()
        XCTAssertEqual(entries, [], "dependent must not run before its dependency")

        let second = await engine.provisionAll()
        XCTAssertEqual(second[ComponentID("jellyfin")], .completed(executed: 1))
        XCTAssertEqual(second[ComponentID("sonarr")], .completed(executed: 1))
        entries = await log.snapshot()
        XCTAssertEqual(entries, ["jellyfin", "sonarr"])
    }

    func testNewStepRunsWhenLegacyStepsAreAlreadyCompleted() async throws {
        let log = StepLog()
        let layout = TestSupport.makeLayout(root: root)
        let store = ProvisioningLedgerStore(
            fileURL: layout.stateDirectory.appendingPathComponent("provisioning.json")
        )
        try store.save(ProvisioningLedger(components: [
            "seerr": ProvisioningProgress(
                completedSteps: ["seerr.jellyfin"],
                completedAt: Date()
            ),
        ]))
        let engine = try ProvisioningEngine(
            catalog: try TestSupport.makeCatalog([
                TestSupport.makeManifest(id: "seerr", port: 5055),
            ]),
            layout: layout,
            settings: .defaults(),
            secrets: InMemorySecretStore(),
            store: store,
            steps: [
                ComponentID("seerr"): [
                    step("seerr.jellyfin", log),
                    step("seerr.setup", log),
                ],
            ]
        )

        let outcome = await engine.provision(ComponentID("seerr"))
        XCTAssertEqual(outcome, .completed(executed: 1))
        let entries = await log.snapshot()
        XCTAssertEqual(entries, ["seerr.setup"])
    }

    // MARK: - Schema templates

    func testSchemaTemplateSelectsOnlyMatchingImplementation() throws {
        let schema: JSONValue = .array([
            .object([
                "implementation": .string("LazyLibrarian"),
                "fields": .array([
                    .object(["name": .string("baseUrl"), "value": .string("http://localhost:5299")]),
                ]),
            ]),
            .object([
                "implementation": .string("Sonarr"),
                "fields": .array([
                    .object(["name": .string("baseUrl"), "value": .string("http://localhost:8989")]),
                    .object(["name": .string("apiKey"), "value": .null]),
                ]),
            ]),
        ])

        let templates = (schema.arrayValue ?? [])
            .compactMap { APISchemaTemplate($0, implementation: "Sonarr") }
        XCTAssertEqual(templates.count, 1)
        XCTAssertEqual(templates.first?.implementation, "Sonarr")

        let rendered = try XCTUnwrap(templates.first).rendered([
            "baseUrl": .string("http://127.0.0.1:9000"),
            "apiKey": .string("secret"),
        ])
        let fields = rendered["fields"]?.arrayValue ?? []
        XCTAssertEqual(
            fields.first(where: { $0["name"]?.stringValue == "baseUrl" })?["value"]?.stringValue,
            "http://127.0.0.1:9000"
        )
        XCTAssertEqual(
            fields.first(where: { $0["name"]?.stringValue == "apiKey" })?["value"]?.stringValue,
            "secret"
        )
    }

    // MARK: - Jellyfin network.xml

    func testJellyfinNetworkFileWritesAndMergesPort() throws {
        let config = root.appendingPathComponent("jellyfin/config", isDirectory: true)
        let file = JellyfinNetworkFile(fileURL: JellyfinNetworkFile.url(in: config))

        XCTAssertTrue(try file.ensure(port: 8096))
        let document = try XMLDocument(contentsOf: file.fileURL)
        XCTAssertEqual(
            document.rootElement()?.elements(forName: "InternalHttpPort").first?.stringValue,
            "8096"
        )

        XCTAssertFalse(try file.ensure(port: 8096), "same port must not rewrite the file")

        let merged = try XMLDocument(contentsOf: file.fileURL)
        let rootElement = try XCTUnwrap(merged.rootElement())
        rootElement.elements(forName: "BaseUrl").first?.stringValue = "/jellyfin"
        rootElement.elements(forName: "EnableHttps").first?.stringValue = "true"
        try merged.xmlData().write(to: file.fileURL)

        XCTAssertTrue(try file.ensure(port: 9000))
        let updated = try XMLDocument(contentsOf: file.fileURL)
        let updatedRoot = try XCTUnwrap(updated.rootElement())
        XCTAssertEqual(
            updatedRoot.elements(forName: "InternalHttpPort").first?.stringValue,
            "9000"
        )
        XCTAssertEqual(updatedRoot.elements(forName: "BaseUrl").first?.stringValue, "/jellyfin")
        XCTAssertEqual(updatedRoot.elements(forName: "EnableHttps").first?.stringValue, "true")
    }

    // MARK: - Jellyfin key recovery

    func testJellyfinLibrariesRepairReplacesRejectedAPIKey() async throws {
        let stale = "stale-token"
        let fresh = "fresh-token"
        let adminToken = "admin-token"
        let server = try StubHTTPServer { method, path, headers in
            let token = Self.bearerToken(headers["authorization"])
            switch (method, path) {
            case ("GET", "/System/Info"):
                return token == fresh ? (200, "{}") : (401, "")
            case ("POST", "/Users/AuthenticateByName"):
                return (200, #"{"AccessToken":"\#(adminToken)"}"#)
            case ("GET", "/Auth/Keys"):
                guard token == adminToken else { return (401, "") }
                return (
                    200,
                    #"{"Items":[{"AppName":"MediaStack","AccessToken":"\#(fresh)"}]}"#
                )
            case ("GET", "/Library/VirtualFolders"):
                return token == fresh ? (200, "[]") : (401, "")
            case ("POST", "/Library/VirtualFolders"):
                return token == fresh ? (204, "") : (401, "")
            default:
                return (404, "")
            }
        }
        defer { server.stop() }
        let port = try server.start()

        let catalog = try TestSupport.makeCatalog([
            TestSupport.makeManifest(id: "jellyfin", port: port),
        ])
        let layout = TestSupport.makeLayout(root: root)
        try layout.createBaseDirectories()
        let secrets = InMemorySecretStore(values: [
            ProvisioningSecretKey.jellyfinAdminPassword: "admin-password",
            ProvisioningSecretKey.jellyfinAPIKey: stale,
        ])
        let store = ProvisioningLedgerStore(
            fileURL: layout.stateDirectory.appendingPathComponent("provisioning.json")
        )
        // Simulate a ledger written by the current release: the key step is
        // marked done, so a link repair runs only the libraries step.
        try store.save(ProvisioningLedger(components: [
            "jellyfin": ProvisioningProgress(
                completedSteps: ["jellyfin.wizard", "jellyfin.api-key"]
            ),
        ]))
        let settings = AppSettings.defaults()
        let preparation = ComponentPreparation(
            catalog: catalog,
            layout: layout,
            settings: settings,
            secrets: SecretProvisioner(store: secrets)
        )
        let engine = try ProvisioningEngine(
            catalog: catalog,
            layout: layout,
            settings: settings,
            secrets: secrets,
            store: store,
            steps: ProvisioningPlan(preparation: preparation).steps()
        )

        let outcome = await engine.repair(
            steps: ["jellyfin.libraries"],
            of: ComponentID("jellyfin")
        )
        XCTAssertEqual(outcome, .completed(executed: 1))
        XCTAssertEqual(
            try secrets.secret(for: ProvisioningSecretKey.jellyfinAPIKey),
            fresh
        )
    }

    private static func bearerToken(_ authorization: String?) -> String? {
        guard let authorization,
              let range = authorization.range(of: "Token=\"") else { return nil }
        let rest = authorization[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }

    // MARK: - Helpers

    private func step(_ name: String, _ log: StepLog) -> ProvisioningStep {
        ProvisioningStep(id: name) { _ in
            try await log.record(name)
        }
    }

    // MARK: - Seerr setup

    func testSeerrEnablesOnlyDisabledLibraries() {
        let settings: JSONValue = .object([
            "libraries": .array([
                .object(["id": .string("a"), "enabled": .bool(false)]),
                .object(["id": .string("b"), "enabled": .bool(true)]),
                .object(["id": .string("c")]),
                .object(["enabled": .bool(false)]),
            ]),
        ])

        XCTAssertEqual(SeerrClient.libraryIDsToEnable(in: settings), ["a", "c"])
    }

    func testSeerrReadsInitializedFlagAndEnabledLibraryCount() throws {
        let dataDirectory = root.appendingPathComponent("seerr", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dataDirectory,
            withIntermediateDirectories: true
        )
        let settings: JSONValue = .object([
            "public": .object(["initialized": .bool(true)]),
            "jellyfin": .object([
                "libraries": .array([
                    .object(["id": .string("a"), "enabled": .bool(true)]),
                    .object(["id": .string("b"), "enabled": .bool(false)]),
                ]),
            ]),
        ])
        try JSONEncoder().encode(settings).write(
            to: dataDirectory.appendingPathComponent("settings.json")
        )

        let client = SeerrClient(port: 5055, dataDirectory: dataDirectory)
        XCTAssertTrue(client.isInitialized())
        XCTAssertEqual(client.enabledJellyfinLibraryCount(), 1)
    }

    func testSeerrWithoutSettingsFileIsNotInitialized() {
        let client = SeerrClient(
            port: 5055,
            dataDirectory: root.appendingPathComponent("missing", isDirectory: true)
        )
        XCTAssertFalse(client.isInitialized())
        XCTAssertEqual(client.enabledJellyfinLibraryCount(), 0)
    }

    func testWebAccessExposesOnlyLoginComponents() {
        let transmission = ProvisioningAccount.webAccess(for: ComponentID("transmission"))
        XCTAssertEqual(transmission?.username, "mediastack")
        XCTAssertEqual(transmission?.secretKey, ProvisioningSecretKey.transmissionPassword)

        let jellyfin = ProvisioningAccount.webAccess(for: ComponentID("jellyfin"))
        XCTAssertEqual(jellyfin?.username, "admin")
        XCTAssertEqual(jellyfin?.secretKey, ProvisioningSecretKey.jellyfinAdminPassword)

        let radarr = ProvisioningAccount.webAccess(for: ComponentID("radarr"))
        XCTAssertEqual(radarr?.username, "admin")
        XCTAssertEqual(radarr?.secretKey, ProvisioningSecretKey.servarrPassword)
        XCTAssertEqual(
            ProvisioningAccount.webAccess(for: ComponentID("prowlarr"))?.secretKey,
            ProvisioningSecretKey.servarrPassword
        )

        XCTAssertNil(ProvisioningAccount.webAccess(for: ComponentID("solver")))
    }

    private func makeEngine(
        manifests: [ComponentManifest],
        steps: [ComponentID: [ProvisioningStep]]
    ) throws -> ProvisioningEngine {
        let catalog = try TestSupport.makeCatalog(manifests)
        let layout = TestSupport.makeLayout(root: root)
        return try ProvisioningEngine(
            catalog: catalog,
            layout: layout,
            settings: .defaults(),
            secrets: InMemorySecretStore(),
            store: ProvisioningLedgerStore(
                fileURL: layout.stateDirectory.appendingPathComponent("provisioning.json")
            ),
            steps: steps
        )
    }
}
