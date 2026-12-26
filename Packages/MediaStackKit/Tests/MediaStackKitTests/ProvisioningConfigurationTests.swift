import Foundation
import XCTest
@testable import MediaStackKit

final class ProvisioningConfigurationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = try TestSupport.makeTemporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testServarrBindAddressFollowsLANSettingAndKeepsOtherFields() throws {
        let data = root.appendingPathComponent("radarr", isDirectory: true)
        _ = try ServarrConfigFile.ensure(
            dataDirectory: data,
            values: .init(
                port: 7878,
                apiKey: "testkey",
                bindAddress: "127.0.0.1"
            )
        )

        let fileURL = ServarrConfigFile.url(in: data)
        let document = try XMLDocument(contentsOf: fileURL)
        let rootElement = try XCTUnwrap(document.rootElement())
        try XCTUnwrap(
            rootElement.elements(forName: "AuthenticationRequired").first
        ).stringValue = "Enabled"
        try XCTUnwrap(
            rootElement.elements(forName: "InstanceName").first
        ).stringValue = "Custom"
        try document.xmlData(options: [.nodePrettyPrint]).write(to: fileURL)

        _ = try ServarrConfigFile.ensure(
            dataDirectory: data,
            values: .init(
                port: 7878,
                apiKey: "testkey",
                bindAddress: "*"
            )
        )

        let updated = try XMLDocument(contentsOf: fileURL)
        let updatedRoot = try XCTUnwrap(updated.rootElement())
        XCTAssertEqual(
            updatedRoot.elements(forName: "BindAddress").first?.stringValue,
            "*"
        )
        XCTAssertEqual(
            updatedRoot.elements(forName: "AuthenticationRequired").first?.stringValue,
            "Enabled"
        )
        XCTAssertEqual(
            updatedRoot.elements(forName: "InstanceName").first?.stringValue,
            "Custom"
        )

        _ = try ServarrConfigFile.ensure(
            dataDirectory: data,
            values: .init(
                port: 7878,
                apiKey: "testkey",
                bindAddress: "127.0.0.1"
            )
        )
        let loopback = try XMLDocument(contentsOf: fileURL)
        XCTAssertEqual(
            loopback.rootElement()?
                .elements(forName: "BindAddress")
                .first?.stringValue,
            "127.0.0.1"
        )
    }

    func testTransmissionBindAddressFollowsLANSetting() throws {
        let config = root.appendingPathComponent("transmission", isDirectory: true)
        let fileURL = TransmissionSettingsFile.url(configDirectory: config)

        _ = try TransmissionSettingsFile(fileURL: fileURL).ensure(
            .init(
                rpcPort: 9091,
                peerPort: 51413,
                downloadDirectory: root.appendingPathComponent("Downloads").path,
                username: "mediastack",
                password: "secret",
                rpcBindAddress: "0.0.0.0"
            )
        )

        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL))
                as? [String: Any]
        )
        XCTAssertEqual(object["rpc-bind-address"] as? String, "0.0.0.0")
        XCTAssertEqual(object["rpc-authentication-required"] as? Bool, true)

        object["speed-limit-down"] = 500
        try JSONSerialization
            .data(withJSONObject: object, options: [.prettyPrinted])
            .write(to: fileURL)

        _ = try TransmissionSettingsFile(fileURL: fileURL).ensure(
            .init(
                rpcPort: 9091,
                peerPort: 51413,
                downloadDirectory: root.appendingPathComponent("Downloads").path,
                username: "mediastack",
                password: "secret",
                rpcBindAddress: "127.0.0.1"
            )
        )

        let updated = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL))
                as? [String: Any]
        )
        XCTAssertEqual(updated["rpc-bind-address"] as? String, "127.0.0.1")
        XCTAssertEqual(updated["speed-limit-down"] as? Int, 500)
    }

    func testBazarrWritesBindAddressAndBasicAuth() throws {
        let data = root.appendingPathComponent("bazarr", isDirectory: true)
        let fileURL = BazarrConfigFile.url(dataDirectory: data)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        ---
        general:
          port: 6767
          provider_order: ['opensubtitles']
        auth:
          apikey: oldkey
        """.write(to: fileURL, atomically: true, encoding: .utf8)

        let config = BazarrConfigFile(fileURL: fileURL)
        let hash = BazarrConfigFile.passwordHash("secret")
        let changed = try config.ensure(
            apiKey: "newkey",
            sonarr: .init(port: 8989, apiKey: "sonarr"),
            radarr: .init(port: 7878, apiKey: "radarr"),
            ip: "0.0.0.0",
            auth: .init(username: "admin", passwordHash: hash)
        )
        XCTAssertTrue(changed)

        let text = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(text.contains("  ip: 0.0.0.0"))
        XCTAssertTrue(text.contains("  type: basic"))
        XCTAssertTrue(text.contains("  username: 'admin'"))
        XCTAssertTrue(text.contains("  password: '\(hash)'"))
        XCTAssertTrue(text.contains("  provider_order: ['opensubtitles']"))

        XCTAssertFalse(
            try config.ensure(
                apiKey: "newkey",
                sonarr: .init(port: 8989, apiKey: "sonarr"),
                radarr: .init(port: 7878, apiKey: "radarr"),
                ip: "0.0.0.0",
                auth: .init(username: "admin", passwordHash: hash)
            )
        )
    }

    func testServarrStateReportsAuthentication() throws {
        let data = root.appendingPathComponent("sonarr", isDirectory: true)
        _ = try ServarrConfigFile.ensure(
            dataDirectory: data,
            values: .init(port: 8989, apiKey: "testkey")
        )

        var state = try XCTUnwrap(ServarrConfigFile.state(in: data))
        XCTAssertEqual(state.bindAddress, "127.0.0.1")
        XCTAssertFalse(ServarrConfigFile.hasWorkingAuthentication(state))

        let fileURL = ServarrConfigFile.url(in: data)
        let document = try XMLDocument(contentsOf: fileURL)
        let rootElement = try XCTUnwrap(document.rootElement())
        try XCTUnwrap(rootElement.elements(forName: "AuthenticationMethod").first)
            .stringValue = "Forms"
        try XCTUnwrap(rootElement.elements(forName: "AuthenticationRequired").first)
            .stringValue = "Enabled"
        try document.xmlData(options: [.nodePrettyPrint]).write(to: fileURL)

        state = try XCTUnwrap(ServarrConfigFile.state(in: data))
        XCTAssertTrue(ServarrConfigFile.hasWorkingAuthentication(state))
    }

    func testServarrBindAddressWaitsForAuthenticationWhenExposed() throws {
        let layout = TestSupport.makeLayout(root: root)
        var settings = AppSettings.defaults()
        settings.network.allowLANAccess = true
        settings.network.lanComponents = ["radarr"]
        let catalog = try TestSupport.makeCatalog([
            TestSupport.makeManifest(id: "radarr", port: 7878),
        ])
        let id = ComponentID("radarr")

        func preparation(_ settings: AppSettings) -> ComponentPreparation {
            ComponentPreparation(
                catalog: catalog,
                layout: layout,
                settings: settings,
                secrets: SecretProvisioner(store: InMemorySecretStore())
            )
        }

        // Экспортирован, но у компонента ещё нет входа в систему: оставляем локально.
        XCTAssertEqual(preparation(settings).servarrBindAddress(for: id), "127.0.0.1")

        let data = layout.dataDirectory(id)
        _ = try ServarrConfigFile.ensure(
            dataDirectory: data,
            values: .init(port: 7878, apiKey: "testkey")
        )
        XCTAssertEqual(preparation(settings).servarrBindAddress(for: id), "127.0.0.1")

        // Provisioning создаёт учётную запись через API; затем Servarr
        // сохраняет её в config.xml, что разблокирует привязку к LAN.
        let fileURL = ServarrConfigFile.url(in: data)
        let document = try XMLDocument(contentsOf: fileURL)
        let rootElement = try XCTUnwrap(document.rootElement())
        try XCTUnwrap(rootElement.elements(forName: "AuthenticationMethod").first)
            .stringValue = "Forms"
        try XCTUnwrap(rootElement.elements(forName: "AuthenticationRequired").first)
            .stringValue = "Enabled"
        try document.xmlData(options: [.nodePrettyPrint]).write(to: fileURL)
        XCTAssertEqual(preparation(settings).servarrBindAddress(for: id), "*")

        // Выключение доступа по LAN снова привязывает loopback.
        settings.network.allowLANAccess = false
        XCTAssertEqual(preparation(settings).servarrBindAddress(for: id), "127.0.0.1")
    }
}
