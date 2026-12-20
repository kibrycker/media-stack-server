import XCTest
@testable import MediaStackKit

/// Covers the data-reset operation (proposal.md): the secret whitelist, the
/// directory removal with path validation, the operation order and the
/// dependent-step map.
final class ComponentResetTests: XCTestCase {
    private var root: URL!
    private var layout: DataLayout!
    private var secrets: InMemorySecretStore!

    override func setUpWithError() throws {
        root = try TestSupport.makeTemporaryDirectory()
        layout = TestSupport.makeLayout(root: root)
        try layout.createBaseDirectories()
        secrets = InMemorySecretStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - 1.1 Secret whitelist

    func testOwnedSecretsAreAWhitelistForJellyfinOnly() {
        XCTAssertEqual(
            ProvisioningSecretKey.owned(by: ComponentID("jellyfin")),
            [
                ProvisioningSecretKey.jellyfinAdminPassword,
                ProvisioningSecretKey.jellyfinAPIKey,
            ]
        )

        // Shared keys belong to neighbours and must never be returned.
        let jellyfinKeys = ProvisioningSecretKey.owned(by: ComponentID("jellyfin"))
        XCTAssertFalse(jellyfinKeys.contains(ProvisioningSecretKey.servarrPassword))
        XCTAssertFalse(jellyfinKeys.contains(ProvisioningSecretKey.solverProxyPassword))

        // Components without their own disposable secrets return nothing —
        // nothing outside the whitelist is deleted by their reset.
        for id in ["sonarr", "radarr", "prowlarr", "transmission", "bazarr", "seerr", "solver"] {
            XCTAssertEqual(
                ProvisioningSecretKey.owned(by: ComponentID(id)),
                [],
                "unexpected secrets owned by \(id)"
            )
        }
    }

    // MARK: - 1.2 Directories and path validation

    func testResetEmptiesComponentDirectoriesAndKeepsTheNeighbour() async throws {
        let jellyfin = ComponentID("jellyfin")
        let radarr = ComponentID("radarr")
        try layout.createComponentDirectories(jellyfin)
        try layout.createComponentDirectories(radarr)

        try "system.xml".write(
            to: layout.configDirectory(jellyfin).appendingPathComponent("system.xml"),
            atomically: true,
            encoding: .utf8
        )
        try "db".write(
            to: layout.dataDirectory(jellyfin).appendingPathComponent("library.db"),
            atomically: true,
            encoding: .utf8
        )
        try "img".write(
            to: layout.cacheDirectory(jellyfin).appendingPathComponent("image.jpg"),
            atomically: true,
            encoding: .utf8
        )
        let neighbourFile = layout.dataDirectory(radarr).appendingPathComponent("radarr.db")
        try "neighbour".write(to: neighbourFile, atomically: true, encoding: .utf8)

        try await makeResetter(engine: makeEngine()).reset(jellyfin)

        for directory in [
            layout.configDirectory(jellyfin),
            layout.dataDirectory(jellyfin),
            layout.cacheDirectory(jellyfin),
        ] {
            var isDirectory: ObjCBool = false
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                "directory must be recreated: \(directory.path)"
            )
            XCTAssertTrue(isDirectory.boolValue)
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(atPath: directory.path),
                [],
                "directory must be empty: \(directory.path)"
            )
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: neighbourFile.path))
    }

    func testResetRejectsPathOutsideTheComponentAndDeletesNothing() async throws {
        let jellyfin = ComponentID("jellyfin")
        try layout.createComponentDirectories(jellyfin)
        try "keep".write(
            to: layout.dataDirectory(jellyfin).appendingPathComponent("library.db"),
            atomically: true,
            encoding: .utf8
        )
        try secrets.setSecret("pw", for: ProvisioningSecretKey.jellyfinAdminPassword)
        let resetter = makeResetter(engine: try makeEngine())

        for crafted in ["../shared", "jellyfin/config", ".."] {
            do {
                try await resetter.reset(ComponentID(crafted))
                XCTFail("reset must reject \(crafted)")
            } catch let error as ComponentResetError {
                guard case .pathOutsideComponent = error else {
                    return XCTFail("unexpected error for \(crafted): \(error)")
                }
            }
        }

        // Validation runs before anything is removed.
        XCTAssertEqual(
            try secrets.secret(for: ProvisioningSecretKey.jellyfinAdminPassword),
            "pw"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: layout.dataDirectory(jellyfin).appendingPathComponent("library.db").path
            )
        )
    }

    // MARK: - 1.3 Operation order: secrets → ledger → directories

    func testResetRemovesOwnedSecretsAndLedgerButKeepsNeighbours() async throws {
        let jellyfin = ComponentID("jellyfin")
        let radarr = ComponentID("radarr")
        try secrets.setSecret("jellyfin-pw", for: ProvisioningSecretKey.jellyfinAdminPassword)
        try secrets.setSecret("jellyfin-key", for: ProvisioningSecretKey.jellyfinAPIKey)
        try secrets.setSecret("radarr-key", for: ProvisioningSecretKey.radarrAPIKey)
        try secrets.setSecret("servarr-pw", for: ProvisioningSecretKey.servarrPassword)

        // The engine reads the ledger at init, so it must exist beforehand.
        var ledger = ProvisioningLedger()
        ledger.components[jellyfin.rawValue] = ProvisioningProgress(
            completedSteps: ["jellyfin.wizard", "jellyfin.api-key"]
        )
        ledger.components[radarr.rawValue] = ProvisioningProgress(
            completedSteps: ["radarr.config"]
        )
        try store.save(ledger)
        let engine = try makeEngine()

        try await makeResetter(engine: engine).reset(jellyfin)

        XCTAssertNil(try secrets.secret(for: ProvisioningSecretKey.jellyfinAdminPassword))
        XCTAssertNil(try secrets.secret(for: ProvisioningSecretKey.jellyfinAPIKey))
        XCTAssertEqual(
            try secrets.secret(for: ProvisioningSecretKey.radarrAPIKey),
            "radarr-key",
            "the neighbour's own key must survive"
        )
        XCTAssertEqual(
            try secrets.secret(for: ProvisioningSecretKey.servarrPassword),
            "servarr-pw",
            "shared *arr key must survive"
        )

        let jellyfinProgress = await engine.progress(for: jellyfin)
        XCTAssertEqual(jellyfinProgress.completedSteps, [])
        XCTAssertNil(jellyfinProgress.completedAt)
        let radarrProgress = await engine.progress(for: radarr)
        XCTAssertEqual(radarrProgress.completedSteps, ["radarr.config"])
    }

    // MARK: - 1.4 Dependent steps

    func testResettingJellyfinRequeuesOnlyTheSeerrJellyfinStep() async throws {
        let jellyfin = ComponentID("jellyfin")
        let seerr = ComponentID("seerr")

        var ledger = ProvisioningLedger()
        ledger.components[seerr.rawValue] = ProvisioningProgress(
            completedSteps: ["seerr.jellyfin", "seerr.setup", "seerr.arrServers"],
            completedAt: Date()
        )
        try store.save(ledger)
        let engine = try makeEngine()

        try await makeResetter(engine: engine).reset(jellyfin)

        let seerrProgress = await engine.progress(for: seerr)
        XCTAssertEqual(
            seerrProgress.completedSteps,
            ["seerr.setup", "seerr.arrServers"],
            "only the step configured from Jellyfin's data goes back into the queue"
        )
        XCTAssertNil(seerrProgress.completedAt)
    }

    // MARK: - Helpers

    private var store: ProvisioningLedgerStore {
        ProvisioningLedgerStore(
            fileURL: layout.stateDirectory.appendingPathComponent("provisioning.json")
        )
    }

    private func makeEngine() throws -> ProvisioningEngine {
        let catalog = try TestSupport.makeCatalog([
            TestSupport.makeManifest(id: "jellyfin", port: 8096),
            TestSupport.makeManifest(id: "seerr", port: 5055),
            TestSupport.makeManifest(id: "radarr", port: 7878),
        ])
        return try ProvisioningEngine(
            catalog: catalog,
            layout: layout,
            settings: .defaults(),
            secrets: secrets,
            store: store,
            steps: [:]
        )
    }

    private func makeResetter(engine: ProvisioningEngine) -> ComponentResetter {
        ComponentResetter(
            layout: layout,
            secrets: secrets,
            ledger: engine,
            bundleURL: root.appendingPathComponent("Fake.app")
        )
    }
}
