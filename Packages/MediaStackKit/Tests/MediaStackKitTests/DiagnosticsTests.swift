import Foundation
import XCTest
@testable import MediaStackKit

final class DiagnosticsTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = try TestSupport.makeTemporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testRotationCreatesGenerationAndKeepsWriting() throws {
        let log = root.appendingPathComponent("sonarr.log")
        try Data(repeating: 0x41, count: 512).write(to: log)

        let rotator = LogRotator(maxBytes: 256, maxFiles: 3)
        XCTAssertTrue(try rotator.rotateIfNeeded(log))

        let first = log.appendingPathExtension("1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertEqual(try Data(contentsOf: first).count, 512)
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.path))
        XCTAssertEqual(try Data(contentsOf: log).count, 0)

        try Data("after rotation".utf8).write(to: log)
        XCTAssertEqual(
            try String(contentsOf: log, encoding: .utf8),
            "after rotation"
        )
    }

    func testRotationDoesNothingBelowLimit() throws {
        let log = root.appendingPathComponent("radarr.log")
        try Data(repeating: 0x41, count: 64).write(to: log)

        let rotator = LogRotator(maxBytes: 1024, maxFiles: 3)
        XCTAssertFalse(try rotator.rotateIfNeeded(log))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: log.appendingPathExtension("1").path
            )
        )
    }

    func testRotationKeepsConfiguredNumberOfGenerations() throws {
        let log = root.appendingPathComponent("prowlarr.log")
        let rotator = LogRotator(maxBytes: 16, maxFiles: 2)

        for generation in 0..<5 {
            try Data(repeating: UInt8(0x41 + generation), count: 32).write(to: log)
            try rotator.rotateIfNeeded(log)
        }

        let fileManager = FileManager.default
        XCTAssertTrue(fileManager.fileExists(atPath: log.appendingPathExtension("1").path))
        XCTAssertTrue(fileManager.fileExists(atPath: log.appendingPathExtension("2").path))
        XCTAssertFalse(fileManager.fileExists(atPath: log.appendingPathExtension("3").path))
    }

    func testRedactorRemovesKnownSecrets() {
        let redactor = SecretRedactor(secrets: ["abc123", "p@ssw0rd"])
        let output = redactor.redact("key=abc123 password=p@ssw0rd")
        XCTAssertFalse(output.contains("abc123"))
        XCTAssertFalse(output.contains("p@ssw0rd"))
        XCTAssertTrue(output.contains("***"))
    }

    func testSolverProxyPasswordIsInSecretInventory() {
        XCTAssertTrue(
            ProvisioningSecretKey.all.contains(
                ProvisioningSecretKey.solverProxyPassword
            )
        )
    }

    func testRedactorRemovesCredentialPatterns() {
        let redactor = SecretRedactor()
        let samples = [
            "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.token",
            "X-Api-Key: 0123456789abcdef",
            "https://example.test/api?apikey=deadbeef&x=1",
            "{\"password\": \"hunter2\"}",
            "api_key=secret-value",
        ]
        for sample in samples {
            let output = redactor.redact(sample)
            XCTAssertFalse(output.contains("eyJhbGciOiJIUzI1NiJ9.token"), output)
            XCTAssertFalse(output.contains("0123456789abcdef"), output)
            XCTAssertFalse(output.contains("deadbeef"), output)
            XCTAssertFalse(output.contains("hunter2"), output)
            XCTAssertFalse(output.contains("secret-value"), output)
        }
    }

    func testExportCreatesArchiveWithoutSecrets() throws {
        let logs = root.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let log = logs.appendingPathComponent("sonarr.log")
        try """
        Starting Sonarr
        Authorization: Bearer super-secret-token
        api_key=another-secret
        Done
        """.write(to: log, atomically: true, encoding: .utf8)

        let exporter = DiagnosticsExporter(
            redactor: SecretRedactor(secrets: ["super-secret-token"])
        )
        let archive = try exporter.export(
            logFiles: [log],
            metadata: ["appVersion": "1.0.0"],
            destinationDirectory: root
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertGreaterThan(
            (try FileManager.default.attributesOfItem(atPath: archive.path)[.size]
                as? NSNumber)?.intValue ?? 0,
            0
        )

        let unpacked = root.appendingPathComponent("unpacked", isDirectory: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, unpacked.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let extracted = try XCTUnwrap(
            FileManager.default.enumerator(at: unpacked, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }
                .first { $0.lastPathComponent == "sonarr.log" }
        )
        let text = try String(contentsOf: extracted, encoding: .utf8)
        XCTAssertFalse(text.contains("super-secret-token"))
        XCTAssertFalse(text.contains("another-secret"))
        XCTAssertTrue(text.contains("Done"))
    }
}
