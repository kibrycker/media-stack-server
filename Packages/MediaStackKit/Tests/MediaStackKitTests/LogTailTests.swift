import Foundation
import XCTest
@testable import MediaStackKit

final class LogTailTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = try TestSupport.makeTemporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testMissingFileReturnsEmptyString() {
        let missing = root.appendingPathComponent("absent.log")
        XCTAssertEqual(LogTail.read(at: missing), "")
    }

    func testReturnsOnlyTheLastLines() throws {
        let log = root.appendingPathComponent("bazarr.log")
        let text = (1...20).map { "line \($0)" }.joined(separator: "\n")
        try Data(text.utf8).write(to: log)

        let tail = LogTail.read(at: log, maxLines: 3)
        XCTAssertEqual(tail, "line 18\nline 19\nline 20")
    }

    func testDropsPartialFirstLineWhenTruncating() throws {
        let log = root.appendingPathComponent("truncated.log")
        // 4 КБ заполнителя, затем перевод строки, затем важное сообщение.
        let filler = String(repeating: "x", count: 4096)
        let text = filler + "\nImportError: numpy is not installed\n"
        try Data(text.utf8).write(to: log)

        let tail = LogTail.read(at: log, maxBytes: 128, maxLines: 5)
        XCTAssertEqual(tail, "ImportError: numpy is not installed")
    }

    func testClipsVeryLongLines() throws {
        let log = root.appendingPathComponent("long.log")
        let text = String(repeating: "a", count: 1000) + "\nshort\n"
        try Data(text.utf8).write(to: log)

        let tail = LogTail.read(at: log, maxLines: 5)
        let lines = tail.split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0].count, LogTail.maxLineLength + 1)
        XCTAssertTrue(lines[0].hasSuffix("…"))
        XCTAssertEqual(lines[1], "short")
    }

    func testSkipsBlankLines() throws {
        let log = root.appendingPathComponent("blank.log")
        try Data("first\n\n\n  \nsecond\n".utf8).write(to: log)

        XCTAssertEqual(LogTail.read(at: log, maxLines: 5), "first\nsecond")
    }
}
