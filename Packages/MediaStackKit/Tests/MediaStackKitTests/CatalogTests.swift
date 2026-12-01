import XCTest
@testable import MediaStackKit

final class CatalogTests: XCTestCase {
    func testStartOrderRespectsDependencies() throws {
        let catalog = try TestSupport.makeCatalog([
            TestSupport.makeManifest(id: "seerr", port: 5055, dependsOn: ["jellyfin", "sonarr"]),
            TestSupport.makeManifest(id: "sonarr", port: 8989),
            TestSupport.makeManifest(id: "jellyfin", port: 8096),
        ])

        let order = catalog.startOrder.map(\.rawValue)
        XCTAssertLessThan(
            try XCTUnwrap(order.firstIndex(of: "jellyfin")),
            try XCTUnwrap(order.firstIndex(of: "seerr"))
        )
        XCTAssertLessThan(
            try XCTUnwrap(order.firstIndex(of: "sonarr")),
            try XCTUnwrap(order.firstIndex(of: "seerr"))
        )
        XCTAssertEqual(catalog.stopOrder.map(\.rawValue).first, "seerr")
    }

    func testTransitiveDependents() throws {
        let catalog = try TestSupport.makeCatalog([
            TestSupport.makeManifest(id: "jellyfin", port: 8096),
            TestSupport.makeManifest(id: "seerr", port: 5055, dependsOn: ["jellyfin"]),
            TestSupport.makeManifest(id: "bazarr", port: 6767, dependsOn: ["seerr"]),
        ])
        let dependents = Set(
            catalog.transitiveDependents(of: ComponentID("jellyfin")).map(\.rawValue)
        )
        XCTAssertEqual(dependents, ["seerr", "bazarr"])
    }

    func testUnknownDependencyIsRejected() {
        XCTAssertThrowsError(
            try TestSupport.makeCatalog([
                TestSupport.makeManifest(id: "sonarr", port: 8989, dependsOn: ["missing"])
            ])
        ) { error in
            let validation = error as? CatalogValidationError
            XCTAssertTrue(
                validation?.issues.contains { $0.message.contains("Неизвестная зависимость") } == true
            )
        }
    }

    func testCycleIsRejected() {
        XCTAssertThrowsError(
            try TestSupport.makeCatalog([
                TestSupport.makeManifest(id: "a", port: 21001, dependsOn: ["b"]),
                TestSupport.makeManifest(id: "b", port: 21002, dependsOn: ["a"]),
            ])
        ) { error in
            let validation = error as? CatalogValidationError
            XCTAssertTrue(
                validation?.issues.contains { $0.message.contains("Циклическая") } == true
            )
        }
    }

    func testDuplicatePortIsRejected() {
        XCTAssertThrowsError(
            try TestSupport.makeCatalog([
                TestSupport.makeManifest(id: "sonarr", port: 8989),
                TestSupport.makeManifest(id: "radarr", port: 8989),
            ])
        ) { error in
            let validation = error as? CatalogValidationError
            XCTAssertTrue(
                validation?.issues.contains { $0.message.contains("уже занят") } == true
            )
        }
    }

    func testDuplicateIDIsRejectedWithoutCrash() {
        XCTAssertThrowsError(
            try TestSupport.makeCatalog([
                TestSupport.makeManifest(id: "sonarr", port: 8989),
                TestSupport.makeManifest(id: "sonarr", port: 7878),
            ])
        ) { error in
            let validation = error as? CatalogValidationError
            XCTAssertTrue(
                validation?.issues.contains { $0.message.contains("Повторяющийся id") } == true
            )
        }
    }

    func testInvalidHealthPathIsRejected() {
        XCTAssertThrowsError(
            try TestSupport.makeCatalog([
                TestSupport.makeManifest(
                    id: "sonarr",
                    port: 8989,
                    health: HealthCheck(kind: .http, path: "health")
                )
            ])
        )
    }

    func testInvalidPortIsRejected() {
        XCTAssertThrowsError(
            try TestSupport.makeCatalog([
                TestSupport.makeManifest(id: "sonarr", port: 70000)
            ])
        )
    }

    func testEncodeDecodeRoundTrip() throws {
        let file = ComponentCatalogFile(components: [
            TestSupport.makeManifest(id: "jellyfin", port: 8096)
        ])
        let data = try JSONEncoder().encode(file)
        let catalog = try ComponentCatalog.decode(data)
        XCTAssertEqual(catalog.components.count, 1)
        XCTAssertEqual(catalog.components.first?.id, "jellyfin")
    }

    func testSemanticVersionComparison() {
        XCTAssertLessThan(
            try XCTUnwrap(SemanticVersion("1.9.0")),
            try XCTUnwrap(SemanticVersion("1.10.0"))
        )
        XCTAssertLessThan(
            try XCTUnwrap(SemanticVersion("2.0.0-beta")),
            try XCTUnwrap(SemanticVersion("2.0.0"))
        )
        XCTAssertEqual(SemanticVersion("v1.2.3"), SemanticVersion("1.2.3"))
    }
}
