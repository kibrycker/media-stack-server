import XCTest
@testable import MediaStackKit

final class DataLayoutTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = try TestSupport.makeTemporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testCreatesBaseAndComponentDirectories() throws {
        let layout = TestSupport.makeLayout(root: root)
        try layout.createBaseDirectories()
        try layout.createComponentDirectories(ComponentID("sonarr"))

        let fileManager = FileManager.default
        XCTAssertTrue(fileManager.fileExists(atPath: layout.applicationSupport.path))
        XCTAssertTrue(fileManager.fileExists(atPath: layout.logs.path))
        XCTAssertTrue(fileManager.fileExists(atPath: layout.caches.path))
        XCTAssertTrue(
            fileManager.fileExists(atPath: layout.configDirectory(ComponentID("sonarr")).path)
        )
        XCTAssertTrue(
            fileManager.fileExists(atPath: layout.logFile(ComponentID("sonarr")).path)
                == false
        )
    }

    func testWritableDirectoryAcceptsTemporaryDirectory() throws {
        XCTAssertNoThrow(
            try DataLayout.validateWritableDirectory(root, createIfNeeded: false)
        )
    }

    func testReadOnlyDirectoryIsRejected() throws {
        let readOnly = root.appendingPathComponent("readonly", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnly, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: readOnly.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: readOnly.path
            )
        }

        XCTAssertThrowsError(
            try DataLayout.validateWritableDirectory(readOnly, createIfNeeded: false)
        ) { error in
            guard case MediaStackError.permissionDenied = error else {
                return XCTFail("Expected permissionDenied, got \(error)")
            }
        }
    }

    func testStateInsideBundleIsRejected() throws {
        let bundle = root.appendingPathComponent("MediaStack.app", isDirectory: true)
        let layout = DataLayout(
            applicationSupport: bundle.appendingPathComponent("Support"),
            logs: root.appendingPathComponent("Logs"),
            caches: root.appendingPathComponent("Caches")
        )

        XCTAssertThrowsError(
            try layout.validateStateIsOutsideBundle(bundleURL: bundle)
        )
    }

    func testSymlinkEscapingBundleIsNotTreatedAsInside() throws {
        let bundle = root.appendingPathComponent("MediaStack.app", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let link = bundle.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        let layout = TestSupport.makeLayout(root: root)
        XCTAssertFalse(layout.isInsideBundle(link, bundleURL: bundle))
    }

    func testPathsAreOutsideBundleForNormalLayout() throws {
        let layout = TestSupport.makeLayout(root: root)
        let bundle = root.appendingPathComponent("MediaStack.app", isDirectory: true)
        XCTAssertNoThrow(
            try layout.validateStateIsOutsideBundle(bundleURL: bundle)
        )
    }
}
