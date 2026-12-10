import XCTest
@testable import MediaStackKit

final class BrowserSelectionTests: XCTestCase {
    func testNormalizationRemovesDuplicatesAndSortsByName() {
        let candidates = [
            BrowserCandidate(
                bundleIdentifier: "com.example.zeta",
                displayName: "Zeta",
                applicationPath: "/Applications/Zeta.app"
            ),
            BrowserCandidate(
                bundleIdentifier: "com.example.alpha",
                displayName: "Alpha",
                applicationPath: "/Applications/Alpha.app"
            ),
            BrowserCandidate(
                bundleIdentifier: "com.example.zeta",
                displayName: "Zeta duplicate",
                applicationPath: "/Applications/Zeta Copy.app"
            ),
            BrowserCandidate(
                bundleIdentifier: "   ",
                displayName: "Broken",
                applicationPath: "/Applications/Broken.app"
            ),
        ]

        let normalized = BrowserList.normalized(candidates)

        XCTAssertEqual(normalized.count, 2)
        XCTAssertEqual(normalized[0].displayName, "Alpha")
        XCTAssertEqual(normalized[1].displayName, "Zeta")
        XCTAssertEqual(
            normalized[1].applicationPath,
            "/Applications/Zeta.app",
            "The first candidate must win when identifiers repeat"
        )
    }

    func testNormalizationHandlesEmptyInput() {
        XCTAssertTrue(BrowserList.normalized([]).isEmpty)
    }
}
