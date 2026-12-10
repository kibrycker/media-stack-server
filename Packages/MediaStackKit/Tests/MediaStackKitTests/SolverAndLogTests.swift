import Foundation
import XCTest
@testable import MediaStackKit

final class SolverTests: XCTestCase {
    func testRequestEncodesProwlarrShape() throws {
        let request = SolverRequest(
            url: "https://indexer.example/search?q=test",
            maxTimeout: 60_000
        )
        let data = try JSONEncoder().encode(request)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(object["cmd"] as? String, "request.get")
        XCTAssertEqual(object["maxTimeout"] as? Int, 60_000)
        XCTAssertEqual(object["url"] as? String, "https://indexer.example/search?q=test")
    }

    func testResponseDecodesByparrPayload() throws {
        let json = """
        {
          "status": "ok",
          "message": "Success",
          "solution": {
            "url": "https://indexer.example/",
            "status": 200,
            "cookies": [
              {"name":"cf_clearance","value":"token","domain":".example","path":"/",
               "expires": 1900000000.5, "httpOnly": true, "secure": true, "sameSite": "None"}
            ],
            "userAgent": "Mozilla/5.0 Chrome/140",
            "headers": {"content-type":"text/html", "content-length": 42},
            "response": "<html>ok</html>",
            "contentType": "text/html"
          },
          "startTimestamp": 1,
          "endTimestamp": 2,
          "version": "3.1.1"
        }
        """
        let response = try JSONDecoder().decode(SolverResponse.self, from: Data(json.utf8))
        XCTAssertTrue(response.isOK)
        let solution = try XCTUnwrap(response.solution)
        XCTAssertEqual(solution.status, 200)
        XCTAssertEqual(solution.cookies.first?.name, "cf_clearance")
        XCTAssertEqual(solution.headers["content-length"], "42")
        XCTAssertEqual(solution.userAgent, "Mozilla/5.0 Chrome/140")
    }

    func testLimitsClampTimeoutAndExposeEnvironment() {
        let limits = SolverLimits(
            maxConcurrency: 3,
            requestTimeoutSeconds: 30,
            sessionIdleSeconds: 45,
            memoryLimitMB: 512,
            queueTimeoutSeconds: 5
        )
        XCTAssertEqual(limits.clampMaxTimeout(milliseconds: 90_000), 30_000)
        XCTAssertEqual(limits.clampMaxTimeout(milliseconds: 1_000), 1_000)
        XCTAssertEqual(limits.environment["MAX_CONCURRENCY"], "3")
        XCTAssertEqual(limits.environment["REQUEST_TIMEOUT_SECONDS"], "30")
        XCTAssertEqual(limits.environment["MAX_MEMORY_MB"], "512")
    }

    func testClientRejectsRemoteHost() {
        XCTAssertThrowsError(
            try SolverClient(baseURL: URL(string: "http://192.168.1.10:8191")!)
        ) {
            XCTAssertEqual(
                $0 as? SolverError,
                .notLoopback("http://192.168.1.10:8191")
            )
        }
        XCTAssertNoThrow(try SolverClient(baseURL: URL(string: "http://localhost:8191")!))
    }

    func testClientRejectsUnsupportedCommandAsynchronously() async throws {
        let client = try SolverClient(port: 65530)
        do {
            _ = try await client.solve(
                SolverRequest(url: "https://example.com", cmd: "request.post")
            )
            XCTFail("expected unsupported command")
        } catch {
            XCTAssertEqual(error as? SolverError, .unsupportedCommand("request.post"))
        }
    }

    func testManualPayloadRoundTrip() throws {
        let payload = ManualCookiePayload(
            url: "https://indexer.example/",
            userAgent: "UA",
            cookies: [SolverCookie(name: "cf_clearance", value: "v", domain: ".example")]
        )
        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(ManualCookiePayload.self, from: data)
        XCTAssertEqual(decoded, payload)
    }
}

final class LogReaderTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = try TestSupport.makeTemporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testDetectsLevelsFromComponentFormats() {
        XCTAssertEqual(
            LogReader.detectLevel("[20:53:49.534] [ERR] [4] Failed"),
            .error
        )
        XCTAssertEqual(
            LogReader.detectLevel("2026-12-01 20:53:49.5|Warn|Something"),
            .warning
        )
        XCTAssertEqual(
            LogReader.detectLevel("[20:53:49.534] [INF] [4] Started"),
            .info
        )
    }

    func testVisibleLevelsFollowConfiguredThreshold() {
        XCTAssertEqual(LogLevel.visible(upTo: .error), [.error])
        XCTAssertEqual(LogLevel.visible(upTo: .warning), [.error, .warning])
        XCTAssertEqual(LogLevel.visible(upTo: .info), [.error, .warning, .info])
        XCTAssertEqual(
            LogLevel.visible(upTo: .debug),
            Set(LogLevel.allCases)
        )
    }

    func testWarningThresholdHidesInfoEntries() {
        let filter = LogFilter(levels: LogLevel.visible(upTo: .warning))
        func entry(_ level: LogLevel?) -> LogEntry {
            LogEntry(
                lineNumber: 1,
                component: "sonarr",
                level: level,
                timestamp: nil,
                text: "line"
            )
        }

        XCTAssertTrue(filter.matches(entry(.error)))
        XCTAssertTrue(filter.matches(entry(.warning)))
        XCTAssertFalse(filter.matches(entry(.info)))
        XCTAssertFalse(filter.matches(entry(.debug)))
        XCTAssertTrue(
            filter.matches(entry(nil)),
            "Unclassified lines have no level and must stay visible"
        )
    }

    func testTailKeepsLastLinesAndFiltering() throws {
        let file = root.appendingPathComponent("sonarr.log")
        var text = ""
        for index in 1...200 {
            text += "2026-12-01 20:00:\(String(format: "%02d", index % 60))|Info|line \(index)\n"
        }
        text += "2026-12-01 20:59:00|Error|boom\n"
        try text.write(to: file, atomically: true, encoding: .utf8)

        let entries = try LogReader.read(
            url: file,
            component: "sonarr",
            filter: LogFilter(levels: [.error]),
            maxLines: 20
        )
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.text, "2026-12-01 20:59:00|Error|boom")
        XCTAssertEqual(entries.first?.level, .error)
    }

    func testSearchIsCaseInsensitiveAndBounded() throws {
        let file = root.appendingPathComponent("radarr.log")
        try "one\nTwo\nthree\n".write(to: file, atomically: true, encoding: .utf8)
        let entries = try LogReader.read(
            url: file,
            component: "radarr",
            filter: LogFilter(query: "two")
        )
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.text, "Two")
    }

    func testOnboardingResumesAtFirstUnfinishedStep() throws {
        let store = OnboardingStore(fileURL: root.appendingPathComponent("onboarding.json"))
        var state = try store.load()
        XCTAssertEqual(state.currentStep, .welcome)
        state.complete(.welcome)
        try store.save(state)

        let loaded = try store.load()
        XCTAssertEqual(loaded.currentStep, .compatibility)
        XCTAssertFalse(loaded.isCompleted)
    }

    func testCompatibilityRejectsIntelAndOldMacOS() {
        let report = CompatibilityChecker.check(
            architecture: "x86_64",
            operatingSystemVersion: OperatingSystemVersion(
                majorVersion: 13,
                minorVersion: 6,
                patchVersion: 0
            )
        )
        XCTAssertFalse(report.isSupported)
        XCTAssertEqual(report.issues.count, 2)
    }
}
