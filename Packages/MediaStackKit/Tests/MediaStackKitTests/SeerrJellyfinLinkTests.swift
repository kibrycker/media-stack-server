import XCTest
@testable import MediaStackKit

/// Связь Seerr → Jellyfin должна сойтись после сброса данных Jellyfin: Seerr
/// хранит синтаксически валидный API-ключ, который перестроенный сервер
/// отклоняет с 401. Найдено при ручной приёмке `component-data-reset` — шаг
/// пропускал перенастройку, когда был задан `settings.jellyfin.ip`, а проверка
/// соединения смотрела только в файл настроек, поэтому связь оставалась
/// молча нерабочей.
final class SeerrJellyfinLinkTests: XCTestCase {
    private var root: URL!
    private var layout: DataLayout!

    override func setUpWithError() throws {
        root = try TestSupport.makeTemporaryDirectory()
        layout = TestSupport.makeLayout(root: root)
        try layout.createBaseDirectories()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Шаг provisioning

    /// Сброшенный Jellyfin отклоняет ключ, который всё ещё хранит Seerr.
    /// Ремонт должен сначала отвязать медиа-сервер (защита входа Seerr отклоняет
    /// повторный вход, пока настроен хост — та самая ошибка, замеченная при
    /// приёмке), войти заново без хоста, вернуть хост и пересобрать список
    /// библиотек с живого сервера.
    func testStepRebindsSeerrWhenStoredJellyfinKeyIsRejected() async throws {
        // Сброшенный Jellyfin отвечает 401 на ключ, который всё ещё хранит Seerr.
        let jellyfin = try StubHTTPServer { method, path, _ in
            (method, path) == ("GET", "/System/Info") ? (401, "") : (404, "")
        }
        defer { jellyfin.stop() }
        let jellyfinPort = try jellyfin.start()

        let log = RequestLog()
        let settingsURL = layout
            .dataDirectory(ComponentID("seerr"))
            .appendingPathComponent("settings.json")
        let seerr = try StubHTTPServer { method, path, _, body in
            log.record("\(method) \(path)")
            switch (method, path) {
            case ("POST", "/api/v1/auth/jellyfin"):
                // Ветка перенастройки Seerr очищает хост в своих настройках
                // (он не может прийти из тела, пока хост настроен), поэтому
                // шаг должен восстановить его после.
                log.record("AUTH no-hostname=\(!body.contains("\"hostname\""))")
                Self.clearJellyfinIP(at: settingsURL)
                return (200, "{}")
            case ("POST", "/api/v1/settings/jellyfin"):
                log.record(
                    "RESTORE host=\(body.contains("\"ip\":\"127.0.0.1\""))"
                )
                return (200, #"{"ip":"127.0.0.1"}"#)
            case ("GET", "/api/v1/settings/jellyfin"):
                // Свежий Jellyfin: новые id библиотек, ни одна ещё не включена.
                return (200, #"{"libraries":[{"id":"lib-1","enabled":false}]}"#)
            default:
                return (200, "{}")
            }
        }
        defer { seerr.stop() }
        let seerrPort = try seerr.start()

        try writeSeerrSettings(jellyfinKey: "dead-key")
        let step = try seerrStep(jellyfinPort: jellyfinPort, seerrPort: seerrPort)

        try await step.run(makeContext())

        XCTAssertTrue(
            log.contains("POST /api/v1/auth/jellyfin"),
            "a key rejected by Jellyfin must trigger a fresh login"
        )
        XCTAssertTrue(
            log.contains("POST /api/v1/settings/main"),
            "the media server must be detached so Seerr rewrites its key"
        )
        XCTAssertTrue(
            log.contains("AUTH no-hostname=true"),
            "the login must omit the host: Seerr rejects it while one is "
                + "configured (\"Jellyfin hostname already configured\")"
        )
        XCTAssertTrue(
            log.contains("RESTORE host=true"),
            "the host cleared by the reconfigure branch must be restored"
        )
        XCTAssertTrue(
            log.contains("POST /api/v1/settings/jellyfin/library/sync"),
            "library ids from the old Jellyfin database must be rebuilt"
        )
        XCTAssertTrue(
            log.contains("PUT /api/v1/settings/jellyfin/library/lib-1"),
            "the rebuilt libraries must be enabled"
        )
        XCTAssertTrue(
            log.contains("POST /api/v1/settings/initialize"),
            "setup must be marked complete"
        )
    }

    func testStepSkipsLoginWhenStoredKeyIsAccepted() async throws {
        let jellyfin = try StubHTTPServer { method, path, _ in
            (method, path) == ("GET", "/System/Info") ? (200, "{}") : (404, "")
        }
        defer { jellyfin.stop() }
        let jellyfinPort = try jellyfin.start()

        let log = RequestLog()
        let seerr = try StubHTTPServer { method, path, _ in
            log.record("\(method) \(path)")
            if path == "/api/v1/settings/jellyfin" {
                return (200, #"{"libraries":[{"id":"lib-1","enabled":true}]}"#)
            }
            return (200, "{}")
        }
        defer { seerr.stop() }
        let seerrPort = try seerr.start()

        try writeSeerrSettings(jellyfinKey: "live-key")
        let step = try seerrStep(jellyfinPort: jellyfinPort, seerrPort: seerrPort)

        try await step.run(makeContext())

        XCTAssertFalse(
            log.contains("POST /api/v1/auth/jellyfin"),
            "a healthy key must not be replaced"
        )
        XCTAssertFalse(
            log.contains("POST /api/v1/settings/main"),
            "a healthy link must not be detached"
        )
    }

    // MARK: - Проверка подключения

    func testCheckReportsRejectedKeyAsBroken() async throws {
        let jellyfin = try StubHTTPServer { method, path, _ in
            (method, path) == ("GET", "/System/Info") ? (401, "") : (404, "")
        }
        defer { jellyfin.stop() }
        let jellyfinPort = try jellyfin.start()

        let seerr = try StubHTTPServer { _, _, _ in (200, "{}") }
        defer { seerr.stop() }
        let seerrPort = try seerr.start()

        try writeSeerrSettings(jellyfinKey: "dead-key", jellyfinPort: jellyfinPort)
        let inspector = IntegrationInspector(
            preparation: try preparation(jellyfinPort: jellyfinPort, seerrPort: seerrPort)
        )
        let link = try XCTUnwrap(IntegrationMap().link(id: "seerr.jellyfin"))

        let state = await inspector.check(link)

        guard case .broken = state else {
            return XCTFail("a key the server rejects must be reported broken, got \(state)")
        }
    }

    func testCheckPassesWhenKeyIsAccepted() async throws {
        let jellyfin = try StubHTTPServer { method, path, _ in
            (method, path) == ("GET", "/System/Info") ? (200, "{}") : (404, "")
        }
        defer { jellyfin.stop() }
        let jellyfinPort = try jellyfin.start()

        let seerr = try StubHTTPServer { _, _, _ in (200, "{}") }
        defer { seerr.stop() }
        let seerrPort = try seerr.start()

        try writeSeerrSettings(jellyfinKey: "live-key", jellyfinPort: jellyfinPort)
        let inspector = IntegrationInspector(
            preparation: try preparation(jellyfinPort: jellyfinPort, seerrPort: seerrPort)
        )
        let link = try XCTUnwrap(IntegrationMap().link(id: "seerr.jellyfin"))

        let state = await inspector.check(link)

        guard case .ok = state else {
            return XCTFail("an accepted key must pass, got \(state)")
        }
    }

    // MARK: - Вспомогательные методы

    /// Имитирует ветку перенастройки Seerr, которая записывает `ip` обратно как
    /// пустую строку, потому что тело входа не может нести хост.
    private static func clearJellyfinIP(at url: URL) {
        guard let data = try? Data(contentsOf: url),
              var object = try? JSONSerialization.jsonObject(with: data)
                  as? [String: Any],
              var jellyfin = object["jellyfin"] as? [String: Any] else { return }
        jellyfin["ip"] = ""
        object["jellyfin"] = jellyfin
        guard let updated = try? JSONSerialization.data(withJSONObject: object)
        else { return }
        try? updated.write(to: url)
    }

    /// Настройки Seerr на диске: секция выглядит полностью настроенной —
    /// именно это и оставляет после себя сброшенный Jellyfin.
    private func writeSeerrSettings(
        jellyfinKey: String,
        jellyfinPort: Int = 8096
    ) throws {
        let directory = layout.dataDirectory(ComponentID("seerr"))
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let settings: JSONValue = .object([
            "main": .object(["apiKey": .string("seerr-api-key")]),
            "public": .object(["initialized": .bool(true)]),
            "jellyfin": .object([
                "ip": .string("127.0.0.1"),
                "port": .number(Double(jellyfinPort)),
                "apiKey": .string(jellyfinKey),
                "libraries": .array([
                    .object(["id": .string("lib-1"), "enabled": .bool(true)]),
                ]),
            ]),
        ])
        try JSONEncoder()
            .encode(settings)
            .write(to: directory.appendingPathComponent("settings.json"))
    }

    private func preparation(jellyfinPort: Int, seerrPort: Int) throws -> ComponentPreparation {
        let catalog = try TestSupport.makeCatalog([
            TestSupport.makeManifest(id: "jellyfin", port: jellyfinPort),
            TestSupport.makeManifest(id: "seerr", port: seerrPort),
        ])
        return ComponentPreparation(
            catalog: catalog,
            layout: layout,
            settings: .defaults(),
            secrets: SecretProvisioner(store: InMemorySecretStore(values: [
                ProvisioningSecretKey.jellyfinAdminPassword: "admin-password",
            ]))
        )
    }

    private func seerrStep(jellyfinPort: Int, seerrPort: Int) throws -> ProvisioningStep {
        let plan = ProvisioningPlan(
            preparation: try preparation(jellyfinPort: jellyfinPort, seerrPort: seerrPort)
        )
        let steps = plan.steps()[ComponentID("seerr")] ?? []
        return try XCTUnwrap(steps.first { $0.id == "seerr.jellyfin" })
    }

    private func makeContext() -> ProvisioningContext {
        ProvisioningContext(
            componentID: ComponentID("seerr"),
            layout: layout,
            settings: .defaults(),
            secrets: InMemorySecretStore()
        )
    }
}

/// Потокобезопасный регистратор запросов для обработчиков `StubHTTPServer`.
private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func record(_ entry: String) {
        lock.withLock { entries.append(entry) }
    }

    func contains(_ entry: String) -> Bool {
        lock.withLock { entries.contains(entry) }
    }
}
