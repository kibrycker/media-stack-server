import Foundation
import XCTest
@testable import MediaStackKit

/// Counts creations of virtual folders: the repair must not add a library for
/// a folder an existing one already indexes.
private final class FolderCreations: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func record() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var total: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// Records folders attached to an existing library: after the media directory
/// changes, the repair must extend the library that keeps the old path instead
/// of creating a second library with the same name.
private final class PathAdds: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [(name: String, path: String)] = []

    func record(_ body: String) {
        guard let data = body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
                  as? [String: Any],
              let name = object["name"] as? String,
              let path = object["path"] as? String else { return }
        lock.lock()
        records.append((name: name, path: path))
        lock.unlock()
    }

    var all: [(name: String, path: String)] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }
}

final class JellyfinLibraryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = try TestSupport.makeTemporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Coverage

    func testLibraryCoversEqualAndNestedPaths() {
        XCTAssertTrue(JellyfinLibraryCoverage.covers(
            location: "/media/Movies",
            path: "/media/Movies"
        ))
        XCTAssertTrue(JellyfinLibraryCoverage.covers(
            location: "/media/Movies",
            path: "/media/Movies/Action"
        ))
        XCTAssertTrue(JellyfinLibraryCoverage.covers(
            location: "/media/Movies/",
            path: "/media/Movies"
        ), "a trailing slash must not change the meaning")
    }

    func testLibraryDoesNotCoverSiblingsOrUnrelatedPaths() {
        XCTAssertFalse(JellyfinLibraryCoverage.covers(
            location: "/media/Movies",
            path: "/media/Movies2"
        ), "a prefix that is not a path segment must not count")
        XCTAssertFalse(JellyfinLibraryCoverage.covers(
            location: "/media/Movies",
            path: "/media"
        ))
        XCTAssertFalse(JellyfinLibraryCoverage.covers(
            location: "",
            path: "/media/Movies"
        ))
        XCTAssertFalse(JellyfinLibraryCoverage.covers(
            locations: ["/media/TV"],
            path: "/media/Movies"
        ))
        XCTAssertTrue(JellyfinLibraryCoverage.covers(
            locations: ["/other", "/media/Movies"],
            path: "/media/Movies/Action"
        ))
    }

    // MARK: - Connection check

    func testCheckAcceptsLibrariesNamedByTheUser() async throws {
        let media = mediaPath
        // The app expects <media>/Movies and <media>/TV, but the user named
        // the libraries differently — the paths are what matters.
        let state = await checkState(libraries: [
            ["Name": "Фильмы", "Locations": ["\(media)/Movies"]],
            ["Name": "Сериалы", "Locations": ["\(media)/TV"]],
        ])
        XCTAssertEqual(state, .ok)
    }

    func testCheckAcceptsOneLibraryCoveringEveryExpectedFolder() async throws {
        let state = await checkState(libraries: [
            ["Name": "Всё сразу", "Locations": [mediaPath]],
        ])
        XCTAssertEqual(
            state,
            .ok,
            "a library that contains the expected folders indexes them too"
        )
    }

    func testCheckReportsTheFolderThatIsNotIndexed() async throws {
        let media = mediaPath
        let state = await checkState(libraries: [
            ["Name": "Фильмы", "Locations": ["\(media)/Movies"]],
        ])
        guard case let .broken(message) = state else {
            return XCTFail("Expected broken, got \(state)")
        }
        XCTAssertTrue(
            message.contains("\(media)/TV"),
            "the message must name the missing folder, got: \(message)"
        )
        XCTAssertTrue(
            message.contains("Фильмы"),
            "the message must list the libraries that exist, got: \(message)"
        )
    }

    func testCheckReportsMissingWhenJellyfinHasNoLibraries() async throws {
        let state = await checkState(libraries: [])
        guard case .broken = state else {
            return XCTFail("Expected broken, got \(state)")
        }
    }

    func testCheckSaysRepairCanRecreateTheKeyWhenThePasswordIsKnown() async throws {
        let state = await checkState(
            libraries: [],
            secrets: InMemorySecretStore(values: [
                ProvisioningSecretKey.jellyfinAdminPassword: "admin-password",
            ])
        )
        guard case let .broken(message) = state else {
            return XCTFail("Expected broken, got \(state)")
        }
        XCTAssertTrue(
            message.contains("Починить"),
            "the message must point at the repair action, got: \(message)"
        )
        XCTAssertFalse(
            message.contains("не найден"),
            "with the password present the key is recreatable, got: \(message)"
        )
    }

    func testCheckNamesTheMissingAdminPasswordWhenTheKeyCannotBeRecreated() async throws {
        let state = await checkState(libraries: [], secrets: InMemorySecretStore())
        guard case let .broken(message) = state else {
            return XCTFail("Expected broken, got \(state)")
        }
        XCTAssertTrue(
            message.contains("пароль администратора"),
            "the message must name the real blocker, got: \(message)"
        )
    }

    // MARK: - Repair

    func testRepairCreatesNothingForFoldersAlreadyIndexed() async throws {        let media = mediaPath
        let creations = FolderCreations()
        let outcome = await repair(
            existing: [
                ["Name": "Фильмы", "Locations": ["\(media)/Movies"]],
                ["Name": "Сериалы", "Locations": ["\(media)/TV"]],
            ],
            creations: creations
        )
        XCTAssertEqual(outcome, .completed(executed: 1))
        XCTAssertEqual(
            creations.total,
            0,
            "an existing library under another name must stop the duplicate"
        )
    }

    func testRepairCreatesOnlyTheFoldersNobodyIndexes() async throws {
        let media = mediaPath
        let creations = FolderCreations()
        let outcome = await repair(
            existing: [
                ["Name": "Фильмы", "Locations": ["\(media)/Movies"]],
            ],
            creations: creations
        )
        XCTAssertEqual(outcome, .completed(executed: 1))
        XCTAssertEqual(
            creations.total,
            1,
            "only the folder without a library may be created"
        )
    }

    /// The media directory changed: the library named `Movies` still points at
    /// the old folder. The new folder must be added to that library — not
    /// skipped because the name exists, and not served by a second `Movies`.
    func testRepairAddsTheFolderToTheLibraryWithTheSameName() async throws {
        let media = mediaPath
        let creations = FolderCreations()
        let adds = PathAdds()
        let outcome = await repair(
            existing: [
                ["Name": "Movies", "Locations": ["/previous/Movies"]],
                ["Name": "Сериалы", "Locations": ["\(media)/TV"]],
            ],
            creations: creations,
            pathAdds: adds
        )
        XCTAssertEqual(outcome, .completed(executed: 1))
        XCTAssertEqual(
            creations.total,
            0,
            "a library with this name already exists; a second one must not appear"
        )
        XCTAssertEqual(adds.all.count, 1, "the existing library gets the folder")
        XCTAssertEqual(adds.all.first?.name, "Movies")
        XCTAssertEqual(
            adds.all.first?.path,
            "\(media)/Movies",
            "the library must point at the new media directory"
        )
    }

    /// The state of a Mac whose Jellyfin data was copied over while the
    /// Keychain stayed behind: the stored admin password is rejected, and a
    /// bare `HTTP 401` would tell the user nothing about what to do.
    func testApiKeyStepExplainsThatTheStoredPasswordDoesNotMatch() async throws {
        let outcome = await repairAPIKey()
        guard case let .failed(step, message) = outcome else {
            return XCTFail("Expected a failed step, got \(outcome)")
        }
        XCTAssertEqual(step, "jellyfin.api-key")
        XCTAssertTrue(
            message.contains("не подходит"),
            "the message must name the wrong password, got: \(message)"
        )
        XCTAssertTrue(
            message.contains("настройках"),
            "the message must point at the settings field, got: \(message)"
        )
    }

    // MARK: - Helpers

    private var mediaPath: String {
        root.appendingPathComponent("Media").path
    }

    private var layout: DataLayout {
        TestSupport.makeLayout(root: root)
    }

    private func makeSecrets() -> InMemorySecretStore {
        InMemorySecretStore(values: [
            ProvisioningSecretKey.jellyfinAPIKey: "test-token",
            ProvisioningSecretKey.jellyfinAdminPassword: "admin-password",
        ])
    }

    /// Runs the `jellyfin.libraries` check against a stub Jellyfin.
    private func checkState(
        libraries: [[String: Any]],
        secrets: InMemorySecretStore? = nil
    ) async -> IntegrationState {
        do {
            let body = Self.json(libraries)
            let server = try StubHTTPServer { method, path, _ in
                switch (method, path) {
                case ("GET", "/Library/VirtualFolders"):
                    return (200, body)
                default:
                    return (404, "")
                }
            }
            defer { server.stop() }
            let port = try server.start()
            let preparation = try makePreparation(
                port: port,
                secrets: secrets ?? makeSecrets()
            )
            let link = try XCTUnwrap(
                IntegrationMap().link(id: "jellyfin.libraries")
            )
            return await IntegrationInspector(preparation: preparation)
                .check(link)
        } catch {
            return .broken("test setup failed: \(error)")
        }
    }

    /// Runs the real provisioning step against a stub Jellyfin and reports
    /// how many libraries it tried to create.
    private func repair(
        existing: [[String: Any]],
        creations: FolderCreations,
        pathAdds: PathAdds? = nil
    ) async -> ProvisioningOutcome {
        do {
            let body = Self.json(existing)
            let server = try StubHTTPServer(bodyHandler: { [creations, pathAdds] method, path, _, requestBody in
                switch (method, path) {
                case ("GET", "/System/Info"):
                    return (200, "{}")
                case ("GET", "/Library/VirtualFolders"):
                    return (200, body)
                case ("POST", "/Library/VirtualFolders"):
                    creations.record()
                    return (204, "")
                case ("POST", "/Library/VirtualFolders/Paths"):
                    pathAdds?.record(requestBody)
                    return (204, "")
                default:
                    return (404, "")
                }
            })
            defer { server.stop() }
            let port = try server.start()
            let secrets = makeSecrets()
            let preparation = try makePreparation(port: port, secrets: secrets)
            let layout = self.layout
            try layout.createBaseDirectories()
            let store = ProvisioningLedgerStore(
                fileURL: layout.stateDirectory
                    .appendingPathComponent("provisioning.json")
            )
            // The wizard and the API key are already done on any live install;
            // only the libraries step is under test here.
            try store.save(ProvisioningLedger(components: [
                "jellyfin": ProvisioningProgress(
                    completedSteps: ["jellyfin.wizard", "jellyfin.api-key"]
                ),
            ]))
            let engine = try ProvisioningEngine(
                catalog: preparation.catalog,
                layout: layout,
                settings: preparation.settings,
                secrets: secrets,
                store: store,
                steps: ProvisioningPlan(preparation: preparation).steps()
            )
            return await engine.repair(
                steps: ["jellyfin.libraries"],
                of: ComponentID("jellyfin")
            )
        } catch {
            return .failed(step: "setup", message: "\(error)")
        }
    }

    /// Runs the `jellyfin.api-key` step against a Jellyfin that refuses the
    /// stored admin password.
    private func repairAPIKey() async -> ProvisioningOutcome {
        do {
            let server = try StubHTTPServer { method, path, _ in
                switch (method, path) {
                case ("POST", "/Users/AuthenticateByName"):
                    return (401, "Error processing request.")
                default:
                    return (404, "")
                }
            }
            defer { server.stop() }
            let port = try server.start()
            // No API key, so the step has to authenticate — and the password
            // is the one the server no longer knows.
            let secrets = InMemorySecretStore(values: [
                ProvisioningSecretKey.jellyfinAdminPassword: "stale-password",
            ])
            let preparation = try makePreparation(port: port, secrets: secrets)
            let layout = self.layout
            try layout.createBaseDirectories()
            let store = ProvisioningLedgerStore(
                fileURL: layout.stateDirectory
                    .appendingPathComponent("provisioning.json")
            )
            try store.save(ProvisioningLedger(components: [
                "jellyfin": ProvisioningProgress(
                    completedSteps: ["jellyfin.wizard"]
                ),
            ]))
            let engine = try ProvisioningEngine(
                catalog: preparation.catalog,
                layout: layout,
                settings: preparation.settings,
                secrets: secrets,
                store: store,
                steps: ProvisioningPlan(preparation: preparation).steps()
            )
            return await engine.repair(
                steps: ["jellyfin.api-key"],
                of: ComponentID("jellyfin")
            )
        } catch {
            return .failed(step: "setup", message: "\(error)")
        }
    }

    private func makePreparation(
        port: Int,
        secrets: InMemorySecretStore
    ) throws -> ComponentPreparation {
        var settings = AppSettings.defaults()
        settings.mediaDirectories = [mediaPath]
        return ComponentPreparation(
            catalog: try TestSupport.makeCatalog([
                TestSupport.makeManifest(id: "jellyfin", port: port),
            ]),
            layout: layout,
            settings: settings,
            secrets: SecretProvisioner(store: secrets)
        )
    }

    private static func json(_ libraries: [[String: Any]]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: libraries)
        return String(data: data, encoding: .utf8)!
    }
}
