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
        XCTAssertFalse(settings.proxy.enabled)
        XCTAssertTrue(settings.proxy.metadataComponents.isEmpty)
        XCTAssertNil(settings.browser.bundleIdentifier)
    }

    func testProxyValidationRejectsInvalidAddresses() throws {
        let catalog = try TestSupport.makeCatalog([
            TestSupport.makeManifest(id: "sonarr", port: 8989)
        ])
        var settings = AppSettings.defaults()
        settings.downloadDirectory = "/Users/test/Downloads"
        settings.proxy.enabled = true

        let invalid = [
            "",
            "proxy.example:8080",
            "ftp://proxy.example:8080",
            "http://proxy.example",
            "http://proxy.example:0",
            "http://user:secret@proxy.example:8080",
        ]
        for address in invalid {
            settings.proxy.server = address
            let issues = settings.validate(against: catalog)
            XCTAssertTrue(
                issues.contains { $0.field == "proxy.server" },
                "Expected proxy.server issue for \(address)"
            )
        }
    }

    func testProxyValidationAllowsDisabledEmptyAddress() throws {
        let catalog = try TestSupport.makeCatalog([
            TestSupport.makeManifest(id: "sonarr", port: 8989)
        ])
        var settings = AppSettings.defaults()
        settings.downloadDirectory = "/Users/test/Downloads"
        settings.proxy = ProxySettings(enabled: false, server: "")

        let issues = settings.validate(against: catalog)
        XCTAssertFalse(issues.contains { $0.field == "proxy.server" })
    }

    func testSolverProxyEnvironmentOnlyWhenEnabled() {
        let disabled = SolverProxyEnvironment.make(
            proxy: ProxySettings(enabled: false, server: "http://proxy.example:8080"),
            password: "secret"
        )
        XCTAssertTrue(disabled.isEmpty)

        let enabled = SolverProxyEnvironment.make(
            proxy: ProxySettings(
                enabled: true,
                server: "http://proxy.example:8080",
                username: "user"
            ),
            password: "secret"
        )
        XCTAssertEqual(enabled["PROXY_SERVER"], "http://proxy.example:8080")
        XCTAssertEqual(enabled["PROXY_USERNAME"], "user")
        XCTAssertEqual(enabled["PROXY_PASSWORD"], "secret")
    }

    func testMetadataProxyEnvironmentOnlyWhenSelected() {
        let unselected = MetadataProxyEnvironment.make(
            proxy: ProxySettings(
                enabled: true,
                server: "http://proxy.example:8080",
                metadataComponents: []
            ),
            password: "secret"
        )
        XCTAssertTrue(unselected.isEmpty)

        let proxyOff = MetadataProxyEnvironment.make(
            proxy: ProxySettings(
                enabled: false,
                server: "http://proxy.example:8080",
                metadataComponents: ["jellyfin"]
            ),
            password: "secret"
        )
        XCTAssertTrue(proxyOff.isEmpty)

        let selected = MetadataProxyEnvironment.make(
            proxy: ProxySettings(
                enabled: true,
                server: "http://proxy.example:8080",
                username: "user",
                metadataComponents: ["jellyfin"]
            ),
            password: "p@ss:word"
        )
        XCTAssertEqual(
            selected["HTTPS_PROXY"],
            "http://user:p%40ss%3Aword@proxy.example:8080"
        )
        XCTAssertEqual(selected["HTTP_PROXY"], selected["HTTPS_PROXY"])
        XCTAssertEqual(selected["ALL_PROXY"], selected["HTTPS_PROXY"])

        // Локальные и частные адреса всегда идут мимо прокси.
        let bypass = selected["NO_PROXY"] ?? ""
        XCTAssertTrue(bypass.contains("127.0.0.1"))
        XCTAssertTrue(bypass.contains("localhost"))
        XCTAssertTrue(bypass.contains("::1"))
        XCTAssertTrue(bypass.contains("192.168.0.0/16"))
        XCTAssertTrue(bypass.contains("10.0.0.0/8"))
        XCTAssertEqual(selected["no_proxy"], bypass)
    }

    func testMetadataProxyEnvironmentRejectsUnknownComponent() throws {
        var settings = AppSettings.defaults()
        settings.downloadDirectory = "/Users/test/Downloads"
        settings.proxy.enabled = true
        settings.proxy.server = "http://proxy.example:8080"
        settings.proxy.metadataComponents = ["solver"]

        let issues = settings.validate(against: try TestSupport.makeCatalog([
            TestSupport.makeManifest(id: "solver", port: 8191),
        ]))
        XCTAssertTrue(issues.contains { $0.field == "proxy.metadataComponents" })
    }

    func testExtraBypassHostsAppendedToGeneratedList() {
        let base = MetadataProxyEnvironment.bypassList()
        XCTAssertTrue(base.contains("127.0.0.1"))
        XCTAssertFalse(base.contains("media.example"))

        let combined = MetadataProxyEnvironment.bypassList(
            extra: "media.example, 10.1.0.0/24 ; nas.local"
        )
        XCTAssertTrue(combined.hasPrefix(base))
        XCTAssertTrue(combined.contains("media.example"))
        XCTAssertTrue(combined.contains("10.1.0.0/24"))
        XCTAssertTrue(combined.contains("nas.local"))
        // Сгенерированные записи никогда не теряются и не дублируются.
        XCTAssertEqual(
            MetadataProxyEnvironment.bypassList(extra: "localhost"),
            base,
            "a duplicate of a generated entry must be dropped"
        )
    }

    func testMetadataEnvironmentIncludesExtraBypassHosts() {
        let env = MetadataProxyEnvironment.make(
            proxy: ProxySettings(
                enabled: true,
                server: "http://proxy.example:8080",
                metadataComponents: ["jellyfin"],
                bypassHosts: "nas.local"
            ),
            password: "secret"
        )
        XCTAssertEqual(env["NO_PROXY"], env["no_proxy"])
        XCTAssertTrue(env["NO_PROXY"]?.contains("nas.local") == true)
    }

    func testParseExtraBypassSplitsOnSeparators() {
        XCTAssertEqual(
            MetadataProxyEnvironment.parseExtraBypass("a.example, b.example;c.example d.example"),
            ["a.example", "b.example", "c.example", "d.example"]
        )
        XCTAssertEqual(MetadataProxyEnvironment.parseExtraBypass("  , ; "), [])
        XCTAssertEqual(MetadataProxyEnvironment.parseExtraBypass(""), [])
    }

    func testSaveAndLoadRoundTrip() throws {
        var settings = AppSettings.defaults()
        settings.downloadDirectory = "/Users/test/Downloads"
        settings.mediaDirectories = ["/Users/test/Movies"]
        settings.ports = ["jellyfin": 8096]
        settings.logging.level = .debug
        settings.network.allowLANAccess = true
        settings.browser.bundleIdentifier = "org.mozilla.firefox"

        try store.save(settings)
        let loaded = try store.load()

        XCTAssertEqual(loaded, settings)
        XCTAssertEqual(loaded.schemaVersion, AppSettings.currentSchemaVersion)
        XCTAssertEqual(loaded.browser.bundleIdentifier, "org.mozilla.firefox")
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

        XCTAssertEqual(loaded.schemaVersion, AppSettings.currentSchemaVersion)
        XCTAssertEqual(loaded.mediaDirectories, ["/Users/test/Series"])
        XCTAssertEqual(loaded.downloadDirectory, "/Users/test/Downloads")
        XCTAssertEqual(loaded.ports["sonarr"], 8989)
        XCTAssertFalse(loaded.network.allowLANAccess)
        XCTAssertFalse(loaded.proxy.enabled)
        XCTAssertEqual(loaded.proxy.server, "")
        XCTAssertTrue(loaded.proxy.metadataComponents.isEmpty)
        XCTAssertNil(loaded.browser.bundleIdentifier)

        let backup = root.appendingPathComponent("settings.v1.bak")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))

        // Миграция сохраняется следующей записью, а не молча только в памяти.
        try store.save(loaded)
        let reloaded = try store.load()
        XCTAssertEqual(reloaded, loaded)
    }

    func testDefaultLogLevelIsWarning() {
        XCTAssertEqual(LoggingSettings().level, .warning)
        XCTAssertEqual(AppSettings.defaults().logging.level, .warning)
    }

    func testMigrationChangesInfoToWarningAndKeepsOtherFields() throws {
        let v4 = makeSettingsFile(version: 4, level: "info")
        let data = try JSONSerialization.data(withJSONObject: v4, options: [.prettyPrinted])
        try data.write(to: store.fileURL)

        let loaded = try store.load()

        XCTAssertEqual(loaded.schemaVersion, AppSettings.currentSchemaVersion)
        XCTAssertEqual(loaded.logging.level, .warning)
        XCTAssertEqual(loaded.downloadDirectory, "/Users/test/Downloads")
        XCTAssertEqual(loaded.mediaDirectories, ["/Users/test/Series"])
        XCTAssertEqual(loaded.ports["sonarr"], 8989)
        XCTAssertTrue(loaded.updates.checkAutomatically)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("settings.v4.bak").path
            )
        )
    }

    func testMigrationKeepsExplicitErrorAndDebugLevels() throws {
        for level in ["error", "debug", "warning"] {
            let fileURL = root.appendingPathComponent("settings-\(level).json")
            let store = SettingsStore(fileURL: fileURL)
            let v4 = makeSettingsFile(version: 4, level: level)
            let data = try JSONSerialization.data(withJSONObject: v4)
            try data.write(to: fileURL)

            let loaded = try store.load()
            XCTAssertEqual(
                loaded.logging.level.rawValue,
                level,
                "The migration must not rewrite an explicit \(level) level"
            )
        }
    }

    func testReturningToInfoAfterMigrationIsPreserved() throws {
        let v4 = makeSettingsFile(version: 4, level: "info")
        try JSONSerialization.data(withJSONObject: v4).write(to: store.fileURL)

        var loaded = try store.load()
        XCTAssertEqual(loaded.logging.level, .warning)

        // Пользователь явно выбирает INFO снова после миграции.
        loaded.logging.level = .info
        try store.save(loaded)

        let reloaded = try store.load()
        XCTAssertEqual(reloaded.schemaVersion, AppSettings.currentSchemaVersion)
        XCTAssertEqual(reloaded.logging.level, .info)
    }

    private func makeSettingsFile(version: Int, level: String) -> [String: Any] {
        [
            "schemaVersion": version,
            "mediaDirectories": ["/Users/test/Series"],
            "downloadDirectory": "/Users/test/Downloads",
            "componentConfigDirectories": [String: String](),
            "ports": ["sonarr": 8989],
            "autoStart": ["sonarr": true],
            "logging": [
                "level": level,
                "maxFileSizeBytes": 10_485_760,
                "maxFiles": 5,
                "redactSecrets": true,
            ],
            "updates": [
                "checkAutomatically": true,
                "channel": "stable",
                "autoUpdateComponents": [String](),
            ],
            "network": [
                "allowLANAccess": false,
                "lanComponents": ["jellyfin", "seerr"],
            ],
            "proxy": [
                "enabled": false,
                "server": "",
                "username": "",
            ],
            "browser": [String: Any](),
        ]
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
        XCTAssertEqual(loaded.schemaVersion, AppSettings.currentSchemaVersion)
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

    func testValidationAllowsUserFacingComponentsInLAN() throws {
        let catalog = try TestSupport.makeCatalog([
            TestSupport.makeManifest(id: "sonarr", port: 8989),
            TestSupport.makeManifest(id: "radarr", port: 7878),
            TestSupport.makeManifest(id: "prowlarr", port: 9696),
            TestSupport.makeManifest(id: "transmission", port: 9091),
            TestSupport.makeManifest(id: "bazarr", port: 6767),
        ])
        var settings = AppSettings.defaults()
        settings.downloadDirectory = "/Users/test/Downloads"
        settings.network.lanComponents = [
            "sonarr", "radarr", "prowlarr", "transmission", "bazarr",
        ]

        let issues = settings.validate(against: catalog)
        XCTAssertFalse(issues.contains { $0.field == "network.lanComponents" })
    }

    func testValidationRejectsSolverInLAN() throws {
        var solver = TestSupport.makeManifest(id: "solver", port: 8191)
        solver.webPath = nil
        let catalog = try TestSupport.makeCatalog([solver])
        var settings = AppSettings.defaults()
        settings.downloadDirectory = "/Users/test/Downloads"
        settings.network.lanComponents = ["solver"]

        let issues = settings.validate(against: catalog)
        XCTAssertTrue(issues.contains { $0.field == "network.lanComponents" })
    }

    func testMigrationV5AddsMetadataProxyFlag() throws {
        let v5 = makeSettingsFile(version: 5, level: "warning")
        try JSONSerialization.data(withJSONObject: v5).write(to: store.fileURL)

        let loaded = try store.load()

        XCTAssertEqual(loaded.schemaVersion, AppSettings.currentSchemaVersion)
        XCTAssertTrue(loaded.proxy.metadataComponents.isEmpty)
        XCTAssertEqual(loaded.network.lanComponents, ["jellyfin", "seerr"])
        XCTAssertEqual(loaded.logging.level, .warning)
    }

    func testMigrationV6SplitsMetadataFlagIntoComponents() throws {
        // Установка v6, включившая эту опцию, сохраняет те же компоненты.
        var optedIn = makeSettingsFile(version: 6, level: "warning")
        optedIn["proxy"] = [
            "enabled": true,
            "server": "http://proxy.example:8080",
            "username": "user",
            "useForMetadata": true,
        ]
        try JSONSerialization.data(withJSONObject: optedIn).write(to: store.fileURL)
        let loadedOptedIn = try store.load()
        XCTAssertEqual(loadedOptedIn.schemaVersion, AppSettings.currentSchemaVersion)
        XCTAssertEqual(
            loadedOptedIn.proxy.metadataComponents,
            ProxySettings.metadataComponentIDs
        )
        // Миграция сохраняется следующей записью.
        try store.save(loadedOptedIn)
        let saved = try JSONSerialization.jsonObject(
            with: Data(contentsOf: store.fileURL)
        ) as? [String: Any]
        let savedProxy = saved?["proxy"] as? [String: Any]
        XCTAssertNil(
            savedProxy?["useForMetadata"],
            "the flag must not survive the migration"
        )

        // Установка v6 без этого флага остаётся прямым подключением.
        var notOptedIn = makeSettingsFile(version: 6, level: "warning")
        notOptedIn["proxy"] = [
            "enabled": false,
            "server": "",
            "username": "",
            "useForMetadata": false,
        ]
        try JSONSerialization.data(withJSONObject: notOptedIn).write(to: store.fileURL)
        let loadedPlain = try store.load()
        XCTAssertTrue(loadedPlain.proxy.metadataComponents.isEmpty)
    }

    func testMigrationV7AddsBypassHostsAndKeepsSelection() throws {
        var v7 = makeSettingsFile(version: 7, level: "warning")
        v7["proxy"] = [
            "enabled": true,
            "server": "http://proxy.example:8080",
            "username": "user",
            "metadataComponents": ["jellyfin", "sonarr"],
        ]
        try JSONSerialization.data(withJSONObject: v7).write(to: store.fileURL)

        let loaded = try store.load()
        XCTAssertEqual(loaded.schemaVersion, AppSettings.currentSchemaVersion)
        XCTAssertEqual(loaded.proxy.metadataComponents, ["jellyfin", "sonarr"])
        XCTAssertEqual(loaded.proxy.bypassHosts, "")

        // Поле переживает цикл «запись → чтение» через сохранение.
        var editable = loaded
        editable.proxy.bypassHosts = "nas.local"
        try store.save(editable)
        let reloaded = try store.load()
        XCTAssertEqual(reloaded.proxy.bypassHosts, "nas.local")
    }

    func testMigrationV9AddsLaunchSettingsAndKeepsValues() throws {
        var v8 = makeSettingsFile(version: 8, level: "warning")
        // Настоящий файл v8 уже содержит поля, добавленные в v6/v7.
        v8["proxy"] = [
            "enabled": false,
            "server": "",
            "username": "",
            "metadataComponents": [String](),
            "bypassHosts": "",
        ]
        try JSONSerialization.data(withJSONObject: v8).write(to: store.fileURL)

        let loaded = try store.load()
        XCTAssertEqual(loaded.schemaVersion, AppSettings.currentSchemaVersion)
        XCTAssertTrue(loaded.startComponentsAtLaunch)
        XCTAssertFalse(loaded.launchAtLogin)
        XCTAssertEqual(loaded.mediaDirectories, ["/Users/test/Series"])
        XCTAssertEqual(loaded.ports, ["sonarr": 8989])

        // Оба поля переживают цикл «запись → чтение» через сохранение, а намерение
        // входа в систему хранится простым флагом — состояние регистрации в системе
        // никогда не попадает в файл.
        var editable = loaded
        editable.startComponentsAtLaunch = false
        editable.launchAtLogin = true
        try store.save(editable)

        let object = try JSONSerialization.jsonObject(
            with: Data(contentsOf: store.fileURL)
        ) as? [String: Any]
        XCTAssertEqual(object?["launchAtLogin"] as? Bool, true)
        XCTAssertNil(object?["launchAtLoginStatus"])

        let reloaded = try store.load()
        XCTAssertFalse(reloaded.startComponentsAtLaunch)
        XCTAssertTrue(reloaded.launchAtLogin)
    }

    func testStartsComponentsOnLaunchFollowsSettingAfterOnboarding() {
        var settings = AppSettings.defaults()
        settings.startComponentsAtLaunch = true
        XCTAssertTrue(settings.startsComponentsOnLaunch(onboardingCompleted: true))
        XCTAssertTrue(settings.startsComponentsOnLaunch(onboardingCompleted: false))

        settings.startComponentsAtLaunch = false
        XCTAssertFalse(settings.startsComponentsOnLaunch(onboardingCompleted: true))
        // Первый запуск всегда запускает их: онбординг заканчивается показом
        // работающих серверов, что бы ни говорила настройка.
        XCTAssertTrue(settings.startsComponentsOnLaunch(onboardingCompleted: false))
    }

    func testSavingLaunchAtLoginKeepsSystemStateOutOfTheFile() throws {
        // Файл до v9 по-прежнему загружается после сохранения намерения.
        var v8 = makeSettingsFile(version: 8, level: "warning")
        v8["proxy"] = [
            "enabled": false,
            "server": "",
            "username": "",
            "metadataComponents": [String](),
            "bypassHosts": "",
        ]
        try JSONSerialization.data(withJSONObject: v8).write(to: store.fileURL)
        var settings = try store.load()

        settings.launchAtLogin = true
        try store.save(settings)

        // Сохраняется только намерение: состояние регистрации принадлежит
        // SMAppService и никогда не должно попадать в settings.json, иначе оно
        // устареет и солгёт после переезда приложения или отказа пользователя.
        let object = try JSONSerialization.jsonObject(
            with: Data(contentsOf: store.fileURL)
        ) as? [String: Any]
        XCTAssertEqual(object?["launchAtLogin"] as? Bool, true)
        XCTAssertNil(object?["launchAtLoginStatus"])
        XCTAssertNil(object?["loginItemStatus"])

        let reloaded = try store.load()
        XCTAssertEqual(reloaded.schemaVersion, AppSettings.currentSchemaVersion)
        XCTAssertTrue(reloaded.launchAtLogin)
        XCTAssertEqual(reloaded.mediaDirectories, ["/Users/test/Series"])
    }

    func testInterfaceModeDefaultsToDock() {
        XCTAssertEqual(AppSettings.defaults().interfaceMode, .dock)
        XCTAssertEqual(InterfaceMode.default, .dock)
        XCTAssertEqual(InterfaceMode.allCases, [.dock, .menuBar])
    }

    func testMigrationV10AddsInterfaceModeAndKeepsValues() throws {
        // Настоящий файл v9 содержит поля, добавленные в v9.
        var v9 = makeSettingsFile(version: 9, level: "warning")
        v9["startComponentsAtLaunch"] = false
        v9["launchAtLogin"] = true
        v9["proxy"] = [
            "enabled": false,
            "server": "",
            "username": "",
            "metadataComponents": [String](),
            "bypassHosts": "",
        ]
        try JSONSerialization.data(withJSONObject: v9).write(to: store.fileURL)

        let loaded = try store.load()
        XCTAssertEqual(loaded.schemaVersion, AppSettings.currentSchemaVersion)
        XCTAssertEqual(loaded.interfaceMode, .dock)
        // Пользовательские значения из v9 переживают миграцию без изменений.
        XCTAssertFalse(loaded.startComponentsAtLaunch)
        XCTAssertTrue(loaded.launchAtLogin)
        XCTAssertEqual(loaded.mediaDirectories, ["/Users/test/Series"])
        XCTAssertEqual(loaded.ports, ["sonarr": 8989])

        // Выбор переживает цикл «запись → чтение» через сохранение.
        var editable = loaded
        editable.interfaceMode = .menuBar
        try store.save(editable)
        let reloaded = try store.load()
        XCTAssertEqual(reloaded.interfaceMode, .menuBar)
    }

    func testUnknownInterfaceModeFallsBackToDock() throws {
        var v10 = makeSettingsFile(version: 10, level: "warning")
        // Поля, добавленные в v9, присутствуют в любом настоящем файле v10.
        v10["startComponentsAtLaunch"] = true
        v10["launchAtLogin"] = false
        v10["interfaceMode"] = "floatingHud"
        v10["proxy"] = [
            "enabled": false,
            "server": "",
            "username": "",
            "metadataComponents": [String](),
            "bypassHosts": "",
        ]
        try JSONSerialization.data(withJSONObject: v10).write(to: store.fileURL)

        // Значение, записанное более новым приложением, не должно ломать загрузку:
        // классическое поведение Dock — безопасная интерпретация.
        let loaded = try store.load()
        XCTAssertEqual(loaded.interfaceMode, .dock)
        XCTAssertEqual(loaded.mediaDirectories, ["/Users/test/Series"])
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
