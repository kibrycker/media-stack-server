import Foundation
import XCTest
@testable import MediaStackKit

final class CatalogResourceTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MediaStackKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // MediaStackKit
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // MediaStackServer
    }

    func testShippedManifestIsValid() throws {
        let url = repositoryRoot.appendingPathComponent("Resources/components.lock.json")
        let catalog = try ComponentCatalog.load(from: url)

        XCTAssertEqual(
            Set(catalog.ids.map(\.rawValue)),
            [
                "jellyfin", "sonarr", "radarr", "transmission",
                "prowlarr", "bazarr", "seerr", "solver",
            ]
        )

        let order = catalog.startOrder.map(\.rawValue)
        for manifest in catalog.components {
            guard let ownIndex = order.firstIndex(of: manifest.id) else {
                return XCTFail("\(manifest.id) missing from start order")
            }
            for dependency in manifest.dependsOn {
                let dependencyIndex = try XCTUnwrap(
                    order.firstIndex(of: dependency),
                    "unknown dependency \(dependency)"
                )
                XCTAssertLessThan(
                    dependencyIndex,
                    ownIndex,
                    "\(dependency) must start before \(manifest.id)"
                )
            }
            XCTAssertFalse(manifest.license.isEmpty)
            XCTAssertFalse(manifest.version.isEmpty)
        }
    }

    func testShippedSchemaIsValidJSON() throws {
        let url = repositoryRoot.appendingPathComponent("Resources/components.schema.json")
        let data = try Data(contentsOf: url)
        let object = try JSONSerialization.jsonObject(with: data)
        let schema = try XCTUnwrap(object as? [String: Any])
        XCTAssertEqual(schema["$schema"] as? String, "https://json-schema.org/draft/2020-12/schema")
        XCTAssertNotNil(schema["$defs"])
    }

    func testManifestWithMissingRequiredFieldIsRejected() {
        let json = """
        {
          "schemaVersion": 1,
          "components": [
            {
              "id": "broken",
              "displayName": "Broken",
              "version": "1.0.0",
              "directory": "broken/1.0.0",
              "executable": "broken",
              "defaultPort": 12345,
              "health": { "kind": "tcp" }
            }
          ]
        }
        """
        XCTAssertThrowsError(
            try ComponentCatalog.decode(Data(json.utf8))
        ) { error in
            guard let validation = error as? CatalogValidationError else {
                return XCTFail("Expected CatalogValidationError, got \(error)")
            }
            XCTAssertTrue(
                validation.localizedDescription.contains("license"),
                validation.localizedDescription
            )
        }
    }

    func testManifestWithDuplicatePortsIsRejected() {
        let json = """
        {
          "schemaVersion": 1,
          "components": [
            {
              "id": "one", "displayName": "One", "version": "1.0.0",
              "directory": "one", "executable": "one", "defaultPort": 9000,
              "health": { "kind": "tcp" }, "license": "MIT"
            },
            {
              "id": "two", "displayName": "Two", "version": "1.0.0",
              "directory": "two", "executable": "two", "defaultPort": 9000,
              "health": { "kind": "tcp" }, "license": "MIT"
            }
          ]
        }
        """
        XCTAssertThrowsError(try ComponentCatalog.decode(Data(json.utf8))) { error in
            guard let validation = error as? CatalogValidationError else {
                return XCTFail("Expected CatalogValidationError, got \(error)")
            }
            XCTAssertTrue(
                validation.issues.contains { $0.message.contains("уже занят") }
            )
        }
    }
}
