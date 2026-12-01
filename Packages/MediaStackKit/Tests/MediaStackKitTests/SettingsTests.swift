import Foundation
import XCTest
@testable import MediaStackKit

final class SettingsTests: XCTestCase {
    private var root: URL!
    private var store: SettingsStore!

    override func setUpWithError() throws {
        root = try TestSupport.makeTemporaryDirectory()
        store = SettingsStore(fileURL: root.appendingPathComponent("settings.json"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testMissingFileYieldsDefaults() throws {
        let settings = try store.load()
        XCTAssertEqual(settings.schemaVersion, AppSettings.currentSchemaVersion)
        XCTAssertTrue(settings.mediaDirectories.isEmpty)
        XCTAssertTrue(settings.ports.isEmpty)
    }

    func testSaveAndLoadRoundTrip() throws {
        var settings = AppSettings.defaults()
        settings.downloadDirectory = "/Users/test/Downloads"
        settings.mediaDirectories = ["/Users/test/Movies"]
        settings.ports = ["jellyfin": 8096]
        settings.logging.level = .debug
        settings.network.allowLANAccess = true

        try store.save(settings)
        let loaded = try store.load()

        XCTAssertEqual(loaded, settings)
        XCTAssertEqual(loaded.schemaVersion, AppSettings.currentSchemaVersion)
    }

    func testMigrationV1ToV2PreservesValuesAndCreatesBackup() throws {
        let v1: [String: Any] = [
            "schemaVersion": 1,
            "mediaDirectories": ["/Users/test/Series"],
            "downloadDirectory": "/Users/test/Downloads",
            "componentConfigDirectories": [String: String](),
            "ports": ["sonarr": 8989],
            "autoStart": ["sonarr": true],
            "logging": [
                "level": "info",
                "maxFileSizeBytes": 10_485_760,
                "maxFiles": 5,
                "redactSecrets": true,
            ],
            "updates": [
                "checkAutomatically": true,
                "channel": "stable",
                "autoUpdateComponents": [String](),
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: v1, options: [.prettyPrinted])
        try data.write(to: store.fileURL)

        let loaded = try store.load()

        XCTAssertEqual(loaded.schemaVersion, 2)
        XCTAssertEqual(loaded.mediaDirectories, ["/Users/test/Series"])
        XCTAssertEqual(loaded.downloadDirectory, "/Users/test/Downloads")
        XCTAssertEqual(loaded.ports["sonarr"], 8989)
        XCTAssertFalse(loaded.network.allowLANAccess)

        let backup = root.appendingPathComponent("settings.v1.bak")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))

        // The migration is persisted by the next save, not silently in memory only.
        try store.save(loaded)
        let reloaded = try store.load()
        XCTAssertEqual(reloaded, loaded)
    }

    func testMigrationFromFileWithoutSchemaVersion() throws {
        let legacy: [String: Any] = [
            "mediaDirectories": [String](),
            "downloadDirectory": "/Users/test/Downloads",
            "componentConfigDirectories": [String: String](),
            "ports": [String: Int](),
            "autoStart": [String: Bool](),
            "logging": [
                "level": "info",
                "maxFileSizeBytes": 10_485_760,
                "maxFiles": 5,
                "redactSecrets": true,
            ],
            "updates": [
                "checkAutomatically": true,
                "channel": "stable",
                "autoUpdateComponents": [String](),
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: legacy)
        try data.write(to: store.fileURL)

        let loaded = try store.load()
        XCTAssertEqual(loaded.schemaVersion, 2)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("settings.v0.bak").path
            )
        )
    }

    func testFutureSchemaIsRejected() throws {
        let future: [String: Any] = ["schemaVersion": 99, "mediaDirectories": [String]()]
        let data = try JSONSerialization.data(withJSONObject: future)
        try data.write(to: store.fileURL)

        XCTAssertThrowsError(try store.load()) { error in
            guard case SettingsError.unsupportedSchema(99) = error else {
                return XCTFail("Expected unsupportedSchema, got \(error)")
            }
        }
    }

    func testMissingMigrationIsReported() throws {
        let store = SettingsStore(
            fileURL: self.store.fileURL,
            migrations: []
        )
        let v1: [String: Any] = ["schemaVersion": 1]
        try JSONSerialization.data(withJSONObject: v1).write(to: store.fileURL)

        XCTAssertThrowsError(try store.load()) { error in
            guard case SettingsError.migrationMissing(1) = error else {
                return XCTFail("Expected migrationMissing, got \(error)")
            }
        }
    }

    func testValidationRejectsDuplicatePorts() throws {
        let catalog = try TestSupport.makeCatalog([
            TestSupport.makeManifest(id: "sonarr", port: 8989),
            TestSupport.makeManifest(id: "radarr", port: 7878),
        ])
        var settings = AppSettings.defaults()
        settings.downloadDirectory = "/Users/test/Downloads"
        settings.ports = ["sonarr": 9000, "radarr": 9000]

        let issues = settings.validate(against: catalog)
        XCTAssertTrue(issues.contains { $0.message.contains("уже назначен") })
    }

    func testValidationRejectsUnknownComponentAndRelativePath() throws {
        let catalog = try TestSupport.makeCatalog([
            TestSupport.makeManifest(id: "sonarr", port: 8989)
        ])
        var settings = AppSettings.defaults()
        settings.downloadDirectory = "Downloads"
        settings.mediaDirectories = ["relative/path"]
        settings.ports = ["unknown": 1234]

        let issues = settings.validate(against: catalog)
        XCTAssertTrue(issues.contains { $0.field == "downloadDirectory" })
        XCTAssertTrue(issues.contains { $0.field == "mediaDirectories[0]" })
        XCTAssertTrue(issues.contains { $0.field == "ports.unknown" })
    }

    func testValidationRejectsExposingInternalComponentToLAN() throws {
        let catalog = try TestSupport.makeCatalog([
            TestSupport.makeManifest(id: "sonarr", port: 8989)
        ])
        var settings = AppSettings.defaults()
        settings.downloadDirectory = "/Users/test/Downloads"
        settings.network.lanComponents = ["sonarr"]

        let issues = settings.validate(against: catalog)
        XCTAssertTrue(issues.contains { $0.field == "network.lanComponents" })
    }

    func testValidatePathsRejectsMissingDirectoryWhenCreationDisabled() {
        var settings = AppSettings.defaults()
        settings.downloadDirectory = root
            .appendingPathComponent("does-not-exist", isDirectory: true)
            .path

        XCTAssertThrowsError(
            try settings.validatePaths(createIfNeeded: false)
        ) { error in
            guard case MediaStackError.permissionDenied = error else {
                return XCTFail("Expected permissionDenied, got \(error)")
            }
        }
    }

    func testValidatePathsCreatesDirectoryWhenAllowed() throws {
        var settings = AppSettings.defaults()
        let target = root.appendingPathComponent("created/Downloads", isDirectory: true)
        settings.downloadDirectory = target.path

        try settings.validatePaths(createIfNeeded: true)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory)
        )
        XCTAssertTrue(isDirectory.boolValue)
    }

    func testSecretsStayOutOfSettingsFile() throws {
        let secrets = InMemorySecretStore()
        try secrets.setSecret("super-secret-api-key", for: "sonarr.apiKey")
        try secrets.setSecret("hunter2", for: "transmission.password")

        var settings = AppSettings.defaults()
        settings.downloadDirectory = "/Users/test/Downloads"
        try store.save(settings)

        let text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains("super-secret-api-key"))
        XCTAssertFalse(text.contains("hunter2"))
        XCTAssertEqual(try secrets.secret(for: "sonarr.apiKey"), "super-secret-api-key")

        try secrets.removeSecret(for: "sonarr.apiKey")
        XCTAssertNil(try secrets.secret(for: "sonarr.apiKey"))
    }
}
