import CryptoKit
import Foundation
import XCTest
@testable import MediaStackKit

final class UpdatesTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = try TestSupport.makeTemporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Appcast

    func testAppcastParsesSparkleNamespacesAndPicksLatest() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <title>MediaStack</title>
            <item>
              <title>1.1.0</title>
              <pubDate>Mon, 01 Dec 2026 10:00:00 +0000</pubDate>
              <sparkle:version>110</sparkle:version>
              <sparkle:shortVersionString>1.1.0</sparkle:shortVersionString>
              <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
              <sparkle:releaseNotesLink>https://example.com/notes</sparkle:releaseNotesLink>
              <enclosure url="https://example.com/MediaStack-1.1.0.dmg" length="1234" type="application/octet-stream" sparkle:edSignature="abc"/>
            </item>
            <item>
              <title>1.2.0-beta</title>
              <pubDate>Tue, 02 Dec 2026 10:00:00 +0000</pubDate>
              <sparkle:version>120</sparkle:version>
              <sparkle:shortVersionString>1.2.0-beta</sparkle:shortVersionString>
              <sparkle:channel>beta</sparkle:channel>
              <enclosure url="https://example.com/MediaStack-1.2.0-beta.dmg" length="4321" type="application/octet-stream"/>
            </item>
          </channel>
        </rss>
        """
        let items = try Appcast.parse(data: Data(xml.utf8))
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].shortVersion, "1.1.0")
        XCTAssertEqual(items[0].minimumSystemVersion, "14.0")
        XCTAssertEqual(items[0].downloadURL.absoluteString, "https://example.com/MediaStack-1.1.0.dmg")

        let stable = try XCTUnwrap(Appcast.latest(in: items, channel: .stable))
        XCTAssertEqual(stable.displayVersion, "1.1.0")
        let beta = try XCTUnwrap(Appcast.latest(in: items, channel: .beta))
        XCTAssertEqual(beta.displayVersion, "1.2.0-beta")
    }

    func testAppUpdateCheckerSkipsInstalledVersion() async throws {
        let xml = """
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
        <item><title>1.0.0</title><sparkle:version>100</sparkle:version>
        <sparkle:shortVersionString>1.0.0</sparkle:shortVersionString>
        <enclosure url="https://example.com/a.dmg"/></item></channel></rss>
        """
        let checker = AppUpdateChecker(
            feedURL: URL(string: "https://example.com/appcast.xml")!,
            installedVersion: "1.0.0",
            transport: { _ in Data(xml.utf8) }
        )
        let update = try await checker.check()
        XCTAssertNil(update)
    }

    // MARK: - Подписанный манифест

    func testSignedManifestVerificationAndTamperDetection() throws {
        let key = Curve25519.Signing.PrivateKey()
        let update = ComponentUpdate(
            id: "sonarr",
            version: "4.0.21",
            url: "https://example.com/sonarr.tar.gz",
            sha256: String(repeating: "a", count: 64),
            minimumAppVersion: "1.0.0",
            requires: ["radarr": ">=7.0.0"]
        )
        let manifest = ComponentUpdateManifest(components: [update])
        let signature = try key.signature(for: manifest.canonicalData())
        let envelope = SignedUpdateManifest(
            manifest: manifest,
            signature: signature.base64EncodedString(),
            keyID: "test"
        )
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()

        XCTAssertNoThrow(try UpdateSignature.verify(envelope, publicKeyBase64: publicKey))

        var tampered = manifest
        tampered.components[0].version = "9.9.9"
        let badEnvelope = SignedUpdateManifest(
            manifest: tampered,
            signature: signature.base64EncodedString(),
            keyID: "test"
        )
        XCTAssertThrowsError(try UpdateSignature.verify(badEnvelope, publicKeyBase64: publicKey)) {
            XCTAssertEqual($0 as? UpdateManifestError, .invalidSignature)
        }
    }

    func testManifestRejectsMalformedChecksum() throws {
        let key = Curve25519.Signing.PrivateKey()
        let manifest = ComponentUpdateManifest(components: [
            ComponentUpdate(
                id: "radarr",
                version: "7.0.4",
                url: "https://example.com/r.tar.gz",
                sha256: "not-a-sha"
            )
        ])
        let signature = try key.signature(for: manifest.canonicalData())
        let envelope = SignedUpdateManifest(
            manifest: manifest,
            signature: signature.base64EncodedString(),
            keyID: "test"
        )
        XCTAssertThrowsError(
            try UpdateSignature.verify(
                envelope,
                publicKeyBase64: key.publicKey.rawRepresentation.base64EncodedString()
            )
        ) {
            XCTAssertEqual($0 as? UpdateManifestError, .invalidSHA256("not-a-sha"))
        }
    }

    // MARK: - Совместимость

    func testVersionRange() throws {
        let range = try XCTUnwrap(VersionRange(">=4.0.0 <5.0.0"))
        XCTAssertTrue(range.allows(try XCTUnwrap(SemanticVersion("4.5.0"))))
        XCTAssertFalse(range.allows(try XCTUnwrap(SemanticVersion("5.0.0"))))
        XCTAssertFalse(range.allows(try XCTUnwrap(SemanticVersion("3.9.9"))))
        let exact = try XCTUnwrap(VersionRange("==7.0.3"))
        XCTAssertTrue(exact.allows(try XCTUnwrap(SemanticVersion("7.0.3"))))
        XCTAssertFalse(exact.allows(try XCTUnwrap(SemanticVersion("7.0.4"))))
    }

    func testPlannerAllowsCompatibleJointUpdate() throws {
        let manifest = ComponentUpdateManifest(components: [
            ComponentUpdate(
                id: "radarr",
                version: "5.0.0",
                url: "https://example.com/r.tar.gz",
                sha256: String(repeating: "b", count: 64),
                requires: ["sonarr": ">=4.1.0"]
            ),
            ComponentUpdate(
                id: "sonarr",
                version: "4.1.0",
                url: "https://example.com/s.tar.gz",
                sha256: String(repeating: "c", count: 64),
                requires: ["radarr": ">=5.0.0"]
            ),
            ComponentUpdate(
                id: "prowlarr",
                version: "2.0.0",
                url: "https://example.com/p.tar.gz",
                sha256: String(repeating: "d", count: 64),
                requires: ["radarr": ">=9.0.0"]
            ),
        ])
        let planner = UpdatePlanner(appVersion: "1.0.0")
        let plan = planner.plan(
            manifest: manifest,
            installedVersions: ["sonarr": "4.0.0", "radarr": "4.0.0", "prowlarr": "1.0.0"]
        )
        XCTAssertEqual(plan.updates.map(\.id), ["radarr", "sonarr"])
        XCTAssertEqual(plan.blocked.map(\.id), ["prowlarr"])
        XCTAssertTrue(plan.blocked[0].reasons.first?.contains("radarr") == true)
    }

    func testPlannerBlocksMinimumAppVersion() {
        let manifest = ComponentUpdateManifest(components: [
            ComponentUpdate(
                id: "sonarr",
                version: "9.0.0",
                url: "https://example.com/s.tar.gz",
                sha256: String(repeating: "e", count: 64),
                minimumAppVersion: "2.0.0"
            )
        ])
        let plan = UpdatePlanner(appVersion: "1.0.0").plan(
            manifest: manifest,
            installedVersions: ["sonarr": "8.0.0"]
        )
        XCTAssertTrue(plan.updates.isEmpty)
        XCTAssertEqual(plan.blocked.count, 1)
    }

    func testPlannerSkipsBetaOnStableChannel() {
        let manifest = ComponentUpdateManifest(components: [
            ComponentUpdate(
                id: "sonarr",
                version: "5.0.0-beta",
                url: "https://example.com/s.tar.gz",
                sha256: String(repeating: "f", count: 64),
                channel: .beta
            )
        ])
        let plan = UpdatePlanner(appVersion: "1.0.0", channel: .stable).plan(
            manifest: manifest,
            installedVersions: ["sonarr": "4.0.0"]
        )
        XCTAssertTrue(plan.updates.isEmpty)
    }

    // MARK: - Резервные копии

    func testBackupCreateRestoreAndPrune() throws {
        let layout = TestSupport.makeLayout(root: root)
        try layout.createBaseDirectories()
        let sonarr = ComponentID("sonarr")
        try layout.createComponentDirectories(sonarr)
        try "api-key".write(
            to: layout.configDirectory(sonarr).appendingPathComponent("config.xml"),
            atomically: true,
            encoding: .utf8
        )
        try "database".write(
            to: layout.dataDirectory(sonarr).appendingPathComponent("sonarr.db"),
            atomically: true,
            encoding: .utf8
        )

        let manager = BackupManager(layout: layout)
        let record = try manager.backup(
            components: [(sonarr, "4.0.0")],
            appVersion: "1.0.0",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.archiveURL.path))
        XCTAssertEqual(record.components, [BackupComponent(id: "sonarr", version: "4.0.0")])

        try "changed".write(
            to: layout.configDirectory(sonarr).appendingPathComponent("config.xml"),
            atomically: true,
            encoding: .utf8
        )
        try manager.restore(record)
        let restored = try String(
            contentsOf: layout.configDirectory(sonarr).appendingPathComponent("config.xml"),
            encoding: .utf8
        )
        XCTAssertEqual(restored, "api-key")

        var records = [record]
        for index in 0..<3 {
            records.append(
                try manager.backup(
                    components: [(sonarr, "4.0.0")],
                    appVersion: "1.0.0",
                    createdAt: Date(timeIntervalSince1970: 1_700_000_100 + Double(index))
                )
            )
        }
        let listed = try manager.list()
        XCTAssertEqual(listed.count, 4)
        let removed = try manager.prune(maxCount: 2)
        XCTAssertEqual(removed.count, 2)
        XCTAssertEqual(try manager.list().count, 2)
    }

    // MARK: - Журнал и координатор

    func testJournalAppendReplacesSameEntry() throws {
        let journal = UpdateJournal(fileURL: root.appendingPathComponent("journal.json"))
        var entry = UpdateJournalEntry(componentID: "sonarr", fromVersion: "4.0.0", toVersion: "4.0.1")
        try journal.append(entry)
        entry.finishedAt = Date()
        entry.result = .success
        try journal.append(entry)
        let entries = try journal.load()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].result, .success)
    }

    func testCoordinatorSuccessAndRollback() async throws {
        let operations = ScriptedUpdateOperations(root: root)
        let journal = UpdateJournal(fileURL: root.appendingPathComponent("journal.json"))
        let coordinator = UpdateCoordinator(
            operations: operations,
            journal: journal,
            healthTimeout: 0.2
        )

        var success = PlannedUpdate(
            update: ComponentUpdate(
                id: "sonarr",
                version: "4.0.1",
                url: "https://example.com/sonarr.tar.gz",
                sha256: ""
            ),
            fromVersion: "4.0.0"
        )
        let archive = root.appendingPathComponent("sonarr.tar.gz")
        try Data("payload".utf8).write(to: archive)
        success.update.sha256 = try UpdateSignature.sha256(fileURL: archive)
        await operations.setArchive(archive)
        let successEntry = await coordinator.apply(success)
        XCTAssertEqual(successEntry.result, .success)
        let sonarrVersion = await operations.currentVersion("sonarr")
        XCTAssertEqual(sonarrVersion, "4.0.1")

        await operations.setHealthy(false)
        let failing = PlannedUpdate(
            update: ComponentUpdate(
                id: "radarr",
                version: "7.0.4",
                url: "https://example.com/radarr.tar.gz",
                sha256: try UpdateSignature.sha256(fileURL: archive)
            ),
            fromVersion: "7.0.3"
        )
        let failedEntry = await coordinator.apply(failing)
        XCTAssertEqual(failedEntry.result, .rolledBack)
        let radarrVersion = await operations.currentVersion("radarr")
        XCTAssertEqual(radarrVersion, "7.0.3")
        let entries = try journal.load()
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries.contains { $0.result == .rolledBack })
    }
}

private final class ScriptedUpdateOperations: UpdateOperations, @unchecked Sendable {
    let root: URL
    private let queue = DispatchQueue(label: "ScriptedUpdateOperations")
    private var versions: [String: String] = ["sonarr": "4.0.0", "radarr": "7.0.3"]
    private var archive: URL = URL(fileURLWithPath: "/dev/null")
    private var healthy = true

    init(root: URL) {
        self.root = root
    }

    func setArchive(_ url: URL) {
        queue.sync { archive = url }
    }

    func setHealthy(_ value: Bool) {
        queue.sync { healthy = value }
    }

    func currentVersion(_ id: String) -> String? {
        queue.sync { versions[id] }
    }

    func installedVersion(_ id: ComponentID) async -> String? {
        currentVersion(id.rawValue)
    }

    func download(_ update: ComponentUpdate) async throws -> URL {
        queue.sync { archive }
    }

    func stop(_ id: ComponentID) async throws {}

    func start(_ id: ComponentID) async throws {}

    func isHealthy(_ id: ComponentID) async -> Bool {
        queue.sync { healthy }
    }

    func makeBackup(_ ids: [ComponentID]) async throws -> BackupRecord {
        queue.sync {
            BackupRecord(
                id: "backup",
                createdAt: Date(),
                archiveURL: root.appendingPathComponent("backup.zip"),
                components: ids.map {
                    BackupComponent(id: $0.rawValue, version: versions[$0.rawValue] ?? "?")
                },
                sizeBytes: 0
            )
        }
    }

    func install(_ update: ComponentUpdate, archive: URL) async throws {
        queue.sync { versions[update.id] = update.version }
    }

    func restore(_ backup: BackupRecord) async throws {
        queue.sync {
            for component in backup.components {
                versions[component.id] = component.version
            }
        }
    }

    func previousInstallation(_ id: ComponentID) async -> ManagedComponentInstallation? {
        guard let version = currentVersion(id.rawValue) else { return nil }
        return ManagedComponentInstallation(
            id: id.rawValue,
            version: version,
            directory: root.appendingPathComponent(version).path,
            executablePath: root.appendingPathComponent(version).path,
            installedAt: Date()
        )
    }

    func restoreInstallation(
        _ id: ComponentID,
        to installation: ManagedComponentInstallation?
    ) async throws {
        queue.sync {
            if let installation {
                versions[id.rawValue] = installation.version
            } else {
                versions.removeValue(forKey: id.rawValue)
            }
        }
    }

    func logPath(_ id: ComponentID) async -> URL? { root.appendingPathComponent("\(id.rawValue).log") }
}
