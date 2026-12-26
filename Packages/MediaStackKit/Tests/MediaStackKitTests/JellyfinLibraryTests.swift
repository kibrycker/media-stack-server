import Foundation
import XCTest
@testable import MediaStackKit

/// Считает создания виртуальных папок: ремонт не должен добавлять библиотеку
/// для папки, которую уже индексирует существующая.
private final class FolderCreations: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func record() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var total: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// Записывает папки, присоединённые к существующей библиотеке: после смены
/// каталога с медиа ремонт должен расширить библиотеку, сохраняющую старый путь,
/// вместо создания второй библиотеки с тем же именем.
private final class PathAdds: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [(name: String, path: String)] = []

    func record(_ body: String) {
        guard let data = body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
                  as? [String: Any],
              let name = object["name"] as? String,
              let path = object["path"] as? String else { return }
        lock.lock()
        records.append((name: name, path: path))
        lock.unlock()
    }

    var all: [(name: String, path: String)] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }
}

final class JellyfinLibraryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = try TestSupport.makeTemporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Покрытие

    func testLibraryCoversEqualAndNestedPaths() {
        XCTAssertTrue(JellyfinLibraryCoverage.covers(
            location: "/media/Movies",
            path: "/media/Movies"
        ))
        XCTAssertTrue(JellyfinLibraryCoverage.covers(
            location: "/media/Movies",
            path: "/media/Movies/Action"
        ))
        XCTAssertTrue(JellyfinLibraryCoverage.covers(
            location: "/media/Movies/",
            path: "/media/Movies"
        ), "a trailing slash must not change the meaning")
    }

    func testLibraryDoesNotCoverSiblingsOrUnrelatedPaths() {
        XCTAssertFalse(JellyfinLibraryCoverage.covers(
            location: "/media/Movies",
            path: "/media/Movies2"
        ), "a prefix that is not a path segment must not count")
        XCTAssertFalse(JellyfinLibraryCoverage.covers(
            location: "/media/Movies",
            path: "/media"
        ))
        XCTAssertFalse(JellyfinLibraryCoverage.covers(
            location: "",
            path: "/media/Movies"
        ))
        XCTAssertFalse(JellyfinLibraryCoverage.covers(
            locations: ["/media/TV"],
            path: "/media/Movies"
        ))
        XCTAssertTrue(JellyfinLibraryCoverage.covers(
            locations: ["/other", "/media/Movies"],
            path: "/media/Movies/Action"
        ))
    }

    // MARK: - Проверка подключения

    func testCheckAcceptsLibrariesNamedByTheUser() async throws {
        let media = mediaPath
        // Приложение ждёт <media>/Movies и <media>/TV, но пользователь назвал
        // библиотеки иначе — важны пути.
        let state = await checkState(libraries: [
            ["Name": "Фильмы", "Locations": ["\(media)/Movies"]],
            ["Name": "Сериалы", "Locations": ["\(media)/TV"]],
        ])
        XCTAssertEqual(state, .ok)
    }

    func testCheckAcceptsOneLibraryCoveringEveryExpectedFolder() async throws {
        let state = await checkState(libraries: [
            ["Name": "Всё сразу", "Locations": [mediaPath]],
        ])
        XCTAssertEqual(
            state,
            .ok,
            "a library that contains the expected folders indexes them too"
        )
    }

    func testCheckReportsTheFolderThatIsNotIndexed() async throws {
        let media = mediaPath
        let state = await checkState(libraries: [
            ["Name": "Фильмы", "Locations": ["\(media)/Movies"]],
        ])
        guard case let .broken(message) = state else {
            return XCTFail("Expected broken, got \(state)")
        }
        XCTAssertTrue(
            message.contains("\(media)/TV"),
            "the message must name the missing folder, got: \(message)"
        )
        XCTAssertTrue(
            message.contains("Фильмы"),
            "the message must list the libraries that exist, got: \(message)"
        )
    }

    func testCheckReportsMissingWhenJellyfinHasNoLibraries() async throws {
        let state = await checkState(libraries: [])
        guard case .broken = state else {
            return XCTFail("Expected broken, got \(state)")
        }
    }

    func testCheckSaysRepairCanRecreateTheKeyWhenThePasswordIsKnown() async throws {
        let state = await checkState(
            libraries: [],
            secrets: InMemorySecretStore(values: [
                ProvisioningSecretKey.jellyfinAdminPassword: "admin-password",
            ])
        )
        guard case let .broken(message) = state else {
            return XCTFail("Expected broken, got \(state)")
        }
        XCTAssertTrue(
            message.contains("Починить"),
            "the message must point at the repair action, got: \(message)"
        )
        XCTAssertFalse(
            message.contains("не найден"),
            "with the password present the key is recreatable, got: \(message)"
        )
    }

    func testCheckNamesTheMissingAdminPasswordWhenTheKeyCannotBeRecreated() async throws {
        let state = await checkState(libraries: [], secrets: InMemorySecretStore())
        guard case let .broken(message) = state else {
            return XCTFail("Expected broken, got \(state)")
        }
        XCTAssertTrue(
            message.contains("пароль администратора"),
            "the message must name the real blocker, got: \(message)"
        )
    }

    // MARK: - Ремонт

    func testRepairCreatesNothingForFoldersAlreadyIndexed() async throws {        let media = mediaPath
        let creations = FolderCreations()
        let outcome = await repair(
            existing: [
                ["Name": "Фильмы", "Locations": ["\(media)/Movies"]],
                ["Name": "Сериалы", "Locations": ["\(media)/TV"]],
            ],
            creations: creations
        )
        XCTAssertEqual(outcome, .completed(executed: 1))
        XCTAssertEqual(
            creations.total,
            0,
            "an existing library under another name must stop the duplicate"
        )
    }

    func testRepairCreatesOnlyTheFoldersNobodyIndexes() async throws {
        let media = mediaPath
        let creations = FolderCreations()
        let outcome = await repair(
            existing: [
                ["Name": "Фильмы", "Locations": ["\(media)/Movies"]],
            ],
            creations: creations
        )
        XCTAssertEqual(outcome, .completed(executed: 1))
        XCTAssertEqual(
            creations.total,
            1,
            "only the folder without a library may be created"
        )
    }

    /// Каталог с медиа изменился: библиотека с именем `Movies` всё ещё указывает
    /// на старую папку. Новая папка должна быть добавлена в эту библиотеку — не
    /// пропущена из-за совпадения имени и не обслужена второй `Movies`.
    func testRepairAddsTheFolderToTheLibraryWithTheSameName() async throws {
        let media = mediaPath
        let creations = FolderCreations()
        let adds = PathAdds()
        let outcome = await repair(
            existing: [
                ["Name": "Movies", "Locations": ["/previous/Movies"]],
                ["Name": "Сериалы", "Locations": ["\(media)/TV"]],
            ],
            creations: creations,
            pathAdds: adds
        )
        XCTAssertEqual(outcome, .completed(executed: 1))
        XCTAssertEqual(
            creations.total,
            0,
            "a library with this name already exists; a second one must not appear"
        )
        XCTAssertEqual(adds.all.count, 1, "the existing library gets the folder")
        XCTAssertEqual(adds.all.first?.name, "Movies")
        XCTAssertEqual(
            adds.all.first?.path,
            "\(media)/Movies",
            "the library must point at the new media directory"
        )
    }

    /// Состояние Mac, чьи данные Jellyfin были скопированы, а Keychain остался
    /// позади: сохранённый пароль администратора отклоняется, а голый
    /// `HTTP 401` ничего не объяснил бы пользователю о том, что делать.
    func testApiKeyStepExplainsThatTheStoredPasswordDoesNotMatch() async throws {
        let outcome = await repairAPIKey()
        guard case let .failed(step, message) = outcome else {
            return XCTFail("Expected a failed step, got \(outcome)")
        }
        XCTAssertEqual(step, "jellyfin.api-key")
        XCTAssertTrue(
            message.contains("не подходит"),
            "the message must name the wrong password, got: \(message)"
        )
        XCTAssertTrue(
            message.contains("настройках"),
            "the message must point at the settings field, got: \(message)"
        )
    }

    // MARK: - Вспомогательные методы

    private var mediaPath: String {
        root.appendingPathComponent("Media").path
    }

    private var layout: DataLayout {
        TestSupport.makeLayout(root: root)
    }

    private func makeSecrets() -> InMemorySecretStore {
        InMemorySecretStore(values: [
            ProvisioningSecretKey.jellyfinAPIKey: "test-token",
            ProvisioningSecretKey.jellyfinAdminPassword: "admin-password",
        ])
    }

    /// Запускает проверку `jellyfin.libraries` против заглушечного Jellyfin.
    private func checkState(
        libraries: [[String: Any]],
        secrets: InMemorySecretStore? = nil
    ) async -> IntegrationState {
        do {
            let body = Self.json(libraries)
            let server = try StubHTTPServer { method, path, _ in
                switch (method, path) {
                case ("GET", "/Library/VirtualFolders"):
                    return (200, body)
                default:
                    return (404, "")
                }
            }
            defer { server.stop() }
            let port = try server.start()
            let preparation = try makePreparation(
                port: port,
                secrets: secrets ?? makeSecrets()
            )
            let link = try XCTUnwrap(
                IntegrationMap().link(id: "jellyfin.libraries")
            )
            return await IntegrationInspector(preparation: preparation)
                .check(link)
        } catch {
            return .broken("test setup failed: \(error)")
        }
    }

    /// Запускает настоящий шаг provisioning против заглушечного Jellyfin и
    /// сообщает, сколько библиотек он попытался создать.
    private func repair(
        existing: [[String: Any]],
        creations: FolderCreations,
        pathAdds: PathAdds? = nil
    ) async -> ProvisioningOutcome {
        do {
            let body = Self.json(existing)
            let server = try StubHTTPServer(bodyHandler: { [creations, pathAdds] method, path, _, requestBody in
                switch (method, path) {
                case ("GET", "/System/Info"):
                    return (200, "{}")
                case ("GET", "/Library/VirtualFolders"):
                    return (200, body)
                case ("POST", "/Library/VirtualFolders"):
                    creations.record()
                    return (204, "")
                case ("POST", "/Library/VirtualFolders/Paths"):
                    pathAdds?.record(requestBody)
                    return (204, "")
                default:
                    return (404, "")
                }
            })
            defer { server.stop() }
            let port = try server.start()
            let secrets = makeSecrets()
            let preparation = try makePreparation(port: port, secrets: secrets)
            let layout = self.layout
            try layout.createBaseDirectories()
            let store = ProvisioningLedgerStore(
                fileURL: layout.stateDirectory
                    .appendingPathComponent("provisioning.json")
            )
            // Мастер и API-ключ уже выполнены на любой живой установке;
            // здесь проверяется только шаг библиотек.
            try store.save(ProvisioningLedger(components: [
                "jellyfin": ProvisioningProgress(
                    completedSteps: ["jellyfin.wizard", "jellyfin.api-key"]
                ),
            ]))
            let engine = try ProvisioningEngine(
                catalog: preparation.catalog,
                layout: layout,
                settings: preparation.settings,
                secrets: secrets,
                store: store,
                steps: ProvisioningPlan(preparation: preparation).steps()
            )
            return await engine.repair(
                steps: ["jellyfin.libraries"],
                of: ComponentID("jellyfin")
            )
        } catch {
            return .failed(step: "setup", message: "\(error)")
        }
    }

    /// Запускает шаг `jellyfin.api-key` против Jellyfin, который отклоняет
    /// сохранённый пароль администратора.
    private func repairAPIKey() async -> ProvisioningOutcome {
        do {
            let server = try StubHTTPServer { method, path, _ in
                switch (method, path) {
                case ("POST", "/Users/AuthenticateByName"):
                    return (401, "Error processing request.")
                default:
                    return (404, "")
                }
            }
            defer { server.stop() }
            let port = try server.start()
            // Нет API-ключа, поэтому шаг должен аутентифицироваться — а пароль
            // тот, который сервер больше не знает.
            let secrets = InMemorySecretStore(values: [
                ProvisioningSecretKey.jellyfinAdminPassword: "stale-password",
            ])
            let preparation = try makePreparation(port: port, secrets: secrets)
            let layout = self.layout
            try layout.createBaseDirectories()
            let store = ProvisioningLedgerStore(
                fileURL: layout.stateDirectory
                    .appendingPathComponent("provisioning.json")
            )
            try store.save(ProvisioningLedger(components: [
                "jellyfin": ProvisioningProgress(
                    completedSteps: ["jellyfin.wizard"]
                ),
            ]))
            let engine = try ProvisioningEngine(
                catalog: preparation.catalog,
                layout: layout,
                settings: preparation.settings,
                secrets: secrets,
                store: store,
                steps: ProvisioningPlan(preparation: preparation).steps()
            )
            return await engine.repair(
                steps: ["jellyfin.api-key"],
                of: ComponentID("jellyfin")
            )
        } catch {
            return .failed(step: "setup", message: "\(error)")
        }
    }

    private func makePreparation(
        port: Int,
        secrets: InMemorySecretStore
    ) throws -> ComponentPreparation {
        var settings = AppSettings.defaults()
        settings.mediaDirectories = [mediaPath]
        return ComponentPreparation(
            catalog: try TestSupport.makeCatalog([
                TestSupport.makeManifest(id: "jellyfin", port: port),
            ]),
            layout: layout,
            settings: settings,
            secrets: SecretProvisioner(store: secrets)
        )
    }

    private static func json(_ libraries: [[String: Any]]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: libraries)
        return String(data: data, encoding: .utf8)!
    }
}
