import AppKit
import Darwin
import Foundation
import ServiceManagement

/// Состояние регистрации пункта входа, всегда читаемое из системы, чтобы
/// изменение, сделанное мимо приложения (Системные настройки, обновление,
/// переместившее бандл), оставалось видимым, а не скрывалось сохранённым
/// намерением.
enum LoginItemState: Equatable {
    case enabled
    case notRegistered
    case requiresApproval
    case notFound
}

/// Владеет супервизором процессов и состоянием provisioning на всё время
/// жизни приложения.
///
/// Каталог загружает `AppModel`; этот тип превращает его в конкретную
/// конфигурацию супервизора и предоставляет контракт завершения, используемый
/// в `applicationShouldTerminate`.
@MainActor
final class ApplicationRuntime {
    static let shared = ApplicationRuntime()

    private(set) var supervisor: ProcessSupervisor?
    private(set) var configurationError: String?
    private(set) var settings: AppSettings = .defaults()
    /// Последняя ошибка регистрации пункта входа, показываемая в настройках
    /// дословно. Сбрасывается следующей успешной попыткой.
    private(set) var loginItemError: String?
    private(set) var preparation: ComponentPreparation?
    private(set) var provisioning: ProvisioningEngine?
    private(set) var lastOutcomes: [ComponentID: ProvisioningOutcome] = [:]
    private(set) var layout: DataLayout?
    private(set) var managedRegistry: ManagedComponentRegistry?
    private var configuredCatalog: ComponentCatalog?
    private var bundle: Bundle = .main
    private var settingsStore: SettingsStore?
    private let secrets = KeychainSecretStore()

    /// Присутствие в строке меню: создаётся лениво, чтобы статус-пункт
    /// существовал лишь когда приложение настраивает себя, а не при
    /// статической инициализации.
    lazy var menuBarController = MenuBarController()

    private init() {}

    var isConfigured: Bool { supervisor != nil }

    var appVersion: String {
        bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    /// Строит супервизор один раз. Последующие вызовы игнорируются, чтобы
    /// перезагрузка каталога не оставила двух владельцев одних и тех же
    /// процессов.
    @discardableResult
    func configure(
        catalog: ComponentCatalog,
        bundle: Bundle = .main
    ) -> Bool {
        if let configuredCatalog, configuredCatalog.schemaVersion == catalog.schemaVersion,
           supervisor != nil {
            return true
        }
        guard supervisor == nil else { return true }
        return build(catalog: catalog, bundle: bundle)
    }

    private func build(catalog: ComponentCatalog, bundle: Bundle) -> Bool {
        self.bundle = bundle
        do {
            let layout = DataLayout.standard()
            try layout.createBaseDirectories()
            try layout.validateStateIsOutsideBundle(bundleURL: bundle.bundleURL)

            let store = SettingsStore(fileURL: layout.settingsFile)
            let loaded = try? store.load()
            let settings = loaded ?? .defaults()
            self.settingsStore = store
            self.settings = settings
            self.layout = layout
            // Восстанавливаем сохранённый режим представления как можно раньше,
            // пока рантайм только строится: запуск в режиме строки меню не должен
            // мелькать иконкой Dock.
            setInterfaceMode(settings.interfaceMode)

            let registry = ManagedComponentRegistry(
                fileURL: layout.stateDirectory
                    .appendingPathComponent("updates", isDirectory: true)
                    .appendingPathComponent("installed.json")
            )
            self.managedRegistry = registry
            let installations = (try? registry.load()) ?? [:]

            let preparation = ComponentPreparation(
                catalog: catalog,
                layout: layout,
                settings: settings,
                secrets: SecretProvisioner(store: secrets)
            )
            self.preparation = preparation

            let componentsRoot = bundle.resourceURL?
                .appendingPathComponent("Components", isDirectory: true)
            var executables: [ComponentID: URL] = [:]
            var ports: [ComponentID: Int] = [:]
            var autoStart: [ComponentID: Bool] = [:]

            for manifest in catalog.components {
                let id = manifest.componentID
                ports[id] = settings.port(for: manifest)
                autoStart[id] = settings.isAutoStart(manifest)

                if let managed = installations[id.rawValue],
                   FileManager.default.isExecutableFile(atPath: managed.executablePath) {
                    executables[id] = URL(fileURLWithPath: managed.executablePath)
                    continue
                }

                guard let componentsRoot else { continue }
                let executable = componentsRoot
                    .appendingPathComponent(manifest.directory, isDirectory: true)
                    .appendingPathComponent(manifest.executable)
                if FileManager.default.isExecutableFile(atPath: executable.path) {
                    executables[id] = executable
                }
            }

            let shimURL = bundle.url(
                forResource: "MediaStackSupervisorShim",
                withExtension: nil
            )

            let solverID = ComponentID("solver")
            let solverProxyPassword = try? secrets.secret(
                for: ProvisioningSecretKey.solverProxyPassword
            )
            let solverEnvironment = SolverProxyEnvironment.make(
                proxy: settings.proxy,
                password: solverProxyPassword
            )
            let metadataEnvironment = MetadataProxyEnvironment.make(
                proxy: settings.proxy,
                password: solverProxyPassword
            )
            var componentEnvironment: [ComponentID: [String: String]] = [:]
            if !solverEnvironment.isEmpty {
                componentEnvironment[solverID] = solverEnvironment
            }
            if !metadataEnvironment.isEmpty {
                for component in settings.proxy.metadataComponents {
                    componentEnvironment[ComponentID(component)] = metadataEnvironment
                }
            }
            componentEnvironment[ComponentID("seerr")] = Self.seerrEnvironment(
                for: settings
            )

            // Хук читает настройки во времени порождения процесса, поэтому
            // изменение настроек подхватится при следующем запуске ещё до
            // обновления движка.
            let prepare: @Sendable (ComponentID, Int) throws -> Void = { id, port in
                let current = (try? SettingsStore(fileURL: layout.settingsFile).load())
                    ?? .defaults()
                let componentPreparation = ComponentPreparation(
                    catalog: catalog,
                    layout: layout,
                    settings: current,
                    secrets: SecretProvisioner(store: KeychainSecretStore())
                )
                try componentPreparation.prepare(id, port: port)
            }

            let configuration = SupervisorConfiguration(
                catalog: catalog,
                layout: layout,
                executables: executables,
                ports: ports,
                environment: [:],
                componentEnvironment: componentEnvironment,
                autoStart: autoStart,
                autoRestart: [:],
                restartPolicy: RestartPolicy(),
                stopTimeout: .seconds(10),
                healthChecker: HealthChecker(),
                logRotator: LogRotator(maxBytes: 10 * 1024 * 1024, maxFiles: 5),
                shimURL: shimURL,
                toolPaths: Self.toolPaths(bundle: bundle),
                prepare: prepare
            )
            supervisor = ProcessSupervisor(configuration: configuration)
            configuredCatalog = catalog

            let plan = ProvisioningPlan(preparation: preparation)
            provisioning = try ProvisioningEngine(
                catalog: catalog,
                layout: layout,
                settings: settings,
                secrets: secrets,
                store: ProvisioningLedgerStore(
                    fileURL: layout.stateDirectory
                        .appendingPathComponent("provisioning.json")
                ),
                steps: plan.steps()
            )

            configurationError = nil
            return true
        } catch {
            configurationError = error.localizedDescription
            return false
        }
    }

    // MARK: - Жизненный цикл

    func startAll() async {
        await supervisor?.startAll()
    }

    func stopAll() async {
        await supervisor?.stopAll()
    }

    /// Запускает все включённые компоненты, а затем сводит их конфигурацию.
    ///
    /// Provisioning затрагивает только компоненты, которые отчитываются о
    /// состоянии `running`; компонент, который не запустился, остаётся нетронутым,
    /// а его зависимые пропускаются движком.
    @discardableResult
    func startAllAndProvision() async throws -> [ComponentID: ProvisioningOutcome] {
        guard let supervisor else { return [:] }
        await supervisor.startAll()

        guard let provisioning else { return [:] }
        let outcomes = await provisioning.provisionAll { id in
            await supervisor.status(for: id).state.isRunning
        }
        lastOutcomes = outcomes
        // Учётная запись Servarr могла быть создана только что, поэтому порт
        // можно открыть при следующем запуске, а не во время этого.
        try await refreshLANBindings()
        return outcomes
    }

    /// Применяет адреса привязки, которые становятся валидными только после
    /// появления собственной учётной записи компонента. Вызывается после
    /// provisioning, который мог защитить приложение Servarr, всё ещё слушавшее
    /// loopback.
    private func refreshLANBindings() async throws {
        guard let supervisor, let layout, let preparation else { return }
        for component in Self.servarrComponents {
            let id = ComponentID(component)
            guard let state = ServarrConfigFile.state(in: layout.dataDirectory(id)),
                  state.bindAddress != preparation.servarrBindAddress(for: id) else {
                continue
            }
            guard await supervisor.status(for: id).state.isRunning else { continue }
            try await supervisor.restart(id)
        }
    }

    /// Создаёт учётную запись вновь открытых приложений Servarr, а затем
    /// открывает их порты. Без этого включение доступа из локальной сети либо
    /// открыло бы веб-интерфейс без защиты, либо оставило бы порт закрытым до
    /// следующего запуска.
    private func provisionLANAuthentication(exposed: Set<String>) async throws {
        guard let provisioning, let supervisor else { return }
        for component in Self.servarrComponents where exposed.contains(component) {
            let id = ComponentID(component)
            guard await supervisor.status(for: id).state.isRunning else { continue }
            _ = await provisioning.repair(
                steps: ["\(component).auth"],
                of: id
            ) { probe in
                await supervisor.status(for: probe).state.isRunning
            }
        }
        try await refreshLANBindings()
    }

    func hasRunningProcesses() async -> Bool {
        await supervisor?.isAnyProcessRunning() ?? false
    }

    /// Останавливает все компоненты с жёстким дедлайном до того, как
    /// приложению разрешён выход. Возвращает компоненты, которых пришлось
    /// убить после дедлайна.
    @discardableResult
    func shutdown() async -> [ComponentID] {
        guard let supervisor else { return [] }
        return await supervisor.shutdown(totalDeadline: .seconds(20))
    }

    // MARK: - Действия с компонентами

    func allStatuses() async -> [ComponentStatus] {
        await supervisor?.allStatuses() ?? []
    }

    func status(for id: ComponentID) async -> ComponentStatus {
        await supervisor?.status(for: id) ?? ComponentStatus(id: id)
    }

    func startComponent(_ id: ComponentID) async throws {
        guard let supervisor else { throw MediaStackError.notRunning(id.rawValue) }
        try await supervisor.start(id)
        // Только что запущенное приложение Servarr может всё ещё не иметь
        // учётной записи, которая должна существовать до открытия его порта
        // в сети.
        if Self.servarrComponents.contains(id.rawValue) {
            try await provisionLANAuthentication(exposed: [id.rawValue])
        }
        try await convergePendingSteps(of: id)
    }

    func stopComponent(_ id: ComponentID) async throws {
        guard let supervisor else { return }
        try await supervisor.stop(id)
    }

    func restartComponent(_ id: ComponentID) async throws {
        guard let supervisor else { throw MediaStackError.notRunning(id.rawValue) }
        try await supervisor.restart(id)
        // Перезапуск — это тоже запуск: шаги, сброшенные пока компонент был
        // остановлен (изменённый каталог медиатеки, сброшенный компонент),
        // должны выполниться сейчас, а не ждать «Запустить всё» или перезапуска
        // приложения.
        try await convergePendingSteps(of: id)
    }

    /// Выполняет все ещё отложенные шаги provisioning компонента, как только
    /// он отчитывается о работе, чтобы изменение настройки, сделанное пока он
    /// был остановлен, добралось до него при этом запуске
    /// (media-directory-reapply: «настройка применяется при
    /// следующем запуске этого компонента»).
    private func convergePendingSteps(of id: ComponentID) async throws {
        guard let provisioning, let supervisor else { return }
        let outcome = await provisioning.provision(id) { candidate in
            await supervisor.status(for: candidate).state.isRunning
        }
        lastOutcomes.merge([id: outcome]) { _, new in new }
        try await refreshLANBindings()
    }

    // MARK: - Сброс данных

    /// Удаляет собственные данные одного компонента — конфигурацию, данные,
    /// кеш, его секреты provisioning и прогресс в журнале — чтобы следующий
    /// запуск настроил его с нуля (proposal.md).
    ///
    /// Компонент должен быть остановлен. Проверка выполняется после
    /// подтверждения пользователем и покрывает гонку из design.md: пока
    /// удаляются каталоги, ничто не может держать файлы открытыми (design.md,
    /// решение 3). Автоостановки здесь нет — вместо этого действие
    /// отключается в интерфейсе.
    func resetComponentData(_ id: ComponentID) async throws {
        guard let layout, let provisioning else {
            throw MediaStackError.componentUnavailable(
                component: id.rawValue,
                reason: MSLocalization.text(
                    "приложение ещё не настроено",
                    "the app is not configured yet"
                )
            )
        }
        let status = await status(for: id)
        guard status.state == .stopped, status.pid == nil else {
            throw ComponentResetError.notStopped(id: id.rawValue)
        }
        let resetter = ComponentResetter(
            layout: layout,
            secrets: secrets,
            ledger: provisioning
        )
        try await resetter.reset(id)
    }

    /// Установленная версия из управляемого слоя либо версия из каталога бандла.
    func version(for id: ComponentID) -> String? {
        if let managed = managedRegistry?.installation(for: id) { return managed.version }
        return configuredCatalog?.manifest(for: id)?.version
    }

    func webURL(for id: ComponentID) -> URL? {
        guard let manifest = configuredCatalog?.manifest(for: id) else { return nil }
        let port = settings.port(for: manifest)
        let path = manifest.webPath ?? "/"
        return URL(string: "http://127.0.0.1:\(port)\(path.hasPrefix("/") ? path : "/" + path)")
    }

    /// Адрес, доступный с другого компьютера в той же сети. Имеет смысл только
    /// для компонентов, которые пользователь явно открыл.
    func lanWebURL(for id: ComponentID) -> URL? {
        lanWebURL(for: id, settings: settings)
    }

    /// То же, что выше, но относительно черновика, чтобы настройки могли
    /// показать адрес до его применения.
    func lanWebURL(for id: ComponentID, settings: AppSettings) -> URL? {
        guard settings.network.allowLANAccess,
              settings.network.lanComponents.contains(id.rawValue),
              let manifest = configuredCatalog?.manifest(for: id),
              let address = Self.localIPv4Address() else {
            return nil
        }
        let port = settings.port(for: manifest)
        let path = manifest.webPath ?? "/"
        return URL(
            string: "http://\(address):\(port)\(path.hasPrefix("/") ? path : "/" + path)"
        )
    }

    private static func localIPv4Address() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else {
            return nil
        }
        defer { freeifaddrs(interfaces) }

        var fallback: String?
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(pointer.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let address = pointer.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                address,
                socklen_t(address.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let value = host.withUnsafeBufferPointer { buffer -> String in
                guard let base = buffer.baseAddress else { return "" }
                return String(cString: base)
            }
            guard !value.hasPrefix("169.254.") else { continue }
            if let name = pointer.pointee.ifa_name,
               String(cString: name) == "en0" {
                return value
            }
            if fallback == nil { fallback = value }
        }
        return fallback
    }

    func port(for id: ComponentID) -> Int? {
        guard let manifest = configuredCatalog?.manifest(for: id) else { return nil }
        return settings.port(for: manifest)
    }

    /// Имя пользователя и сгенерированный пароль для веб-интерфейсов
    /// компонентов, требующих входа. Возвращает nil, пока provisioning не
    /// сохранил секрет.
    func webCredential(for id: ComponentID) -> (username: String, password: String)? {
        guard let access = ProvisioningAccount.webAccess(for: id),
              let password = try? secrets.secret(for: access.secretKey),
              !password.isEmpty else {
            return nil
        }
        return (access.username, password)
    }

    var hasSolverProxyPassword: Bool {
        guard let value = try? secrets.secret(
            for: ProvisioningSecretKey.solverProxyPassword
        ) else {
            return false
        }
        return !value.isEmpty
    }

    private func solverProxyEnvironment(
        for settings: AppSettings
    ) -> [String: String] {
        let password = try? secrets.secret(
            for: ProvisioningSecretKey.solverProxyPassword
        )
        return SolverProxyEnvironment.make(
            proxy: settings.proxy,
            password: password
        )
    }

    private func metadataProxyEnvironment(
        for settings: AppSettings,
        component: String,
        password: String?
    ) -> [String: String] {
        guard settings.proxy.metadataComponents.contains(component) else {
            return [:]
        }
        return MetadataProxyEnvironment.make(
            proxy: settings.proxy,
            password: password
        )
    }

    /// Окружение в том виде, в каком оно есть после записи настроек (и
    /// секрета в Keychain).
    private func currentMetadataProxyEnvironment(
        for settings: AppSettings,
        component: String
    ) -> [String: String] {
        let password = try? secrets.secret(
            for: ProvisioningSecretKey.solverProxyPassword
        )
        return metadataProxyEnvironment(
            for: settings,
            component: component,
            password: password
        )
    }

    static func seerrEnvironment(for settings: AppSettings) -> [String: String] {
        let exposed = settings.network.allowLANAccess
            && settings.network.lanComponents.contains("seerr")
        return ["HOST": exposed ? "0.0.0.0" : "127.0.0.1"]
    }

    func logURL(for id: ComponentID) -> URL? {
        layout?.logFile(id)
    }

    // MARK: - Диагностика

    /// Собирает все известные секреты, чтобы удалить их из архива.
    func exportDiagnostics() throws -> URL {
        guard let layout, let catalog = configuredCatalog else {
            throw MediaStackError.permissionDenied(path: "diagnostics")
        }
        let logFiles = catalog.components.map { layout.logFile($0.componentID) }
        var secretValues: [String] = []
        for key in ProvisioningSecretKey.all {
            if let value = try? secrets.secret(for: key), !value.isEmpty {
                secretValues.append(value)
            }
        }
        let redactor = SecretRedactor(secrets: secretValues)
        let metadata: [String: String] = [
            "appVersion": appVersion,
            "dataDirectory": layout.applicationSupport.path,
            "components": catalog.components
                .map { "\($0.id)=\(version(for: $0.componentID) ?? $0.version)" }
                .joined(separator: ", "),
        ]
        return try DiagnosticsExporter(redactor: redactor).export(
            logFiles: logFiles,
            metadata: metadata,
            destinationDirectory: layout.applicationSupport
        )
    }

    // MARK: - Резервные копии и обновления

    func backupManager() -> BackupManager? {
        layout.map { BackupManager(layout: $0) }
    }

    func listBackups() throws -> [BackupRecord] {
        try backupManager()?.list() ?? []
    }

    func createBackup(ids: [ComponentID]) throws -> BackupRecord {
        guard let manager = backupManager(), configuredCatalog != nil else {
            throw MediaStackError.notRunning("backup")
        }
        let components = ids.compactMap { id -> (ComponentID, String)? in
            guard let version = version(for: id) else { return nil }
            return (id, version)
        }
        return try manager.backup(components: components, appVersion: appVersion)
    }

    func restoreBackup(_ record: BackupRecord) throws {
        guard let manager = backupManager() else {
            throw MediaStackError.notRunning("backup")
        }
        try manager.restore(record)
    }

    func pruneBackups(maxCount: Int = 10) throws {
        try backupManager()?.prune(maxCount: maxCount)
    }

    func updateJournal() -> UpdateJournal? {
        layout.map {
            UpdateJournal(
                fileURL: $0.stateDirectory
                    .appendingPathComponent("updates", isDirectory: true)
                    .appendingPathComponent("journal.json")
            )
        }
    }

    func onboardingStore() -> OnboardingStore? {
        layout.map { OnboardingStore(fileURL: $0.stateDirectory.appendingPathComponent("onboarding.json")) }
    }

    func updateJournalEntries() -> [UpdateJournalEntry] {
        (try? updateJournal()?.load()) ?? []
    }

    /// URL и ключ берутся из Info.plist, чтобы подписанный релиз мог указывать
    /// на собственный appcast; переменные окружения делают возможными локальные
    /// приёмочные прогоны. `plistKey` переопределяет имя в Info.plist, когда оно
    /// отклоняется от соглашения `MS` + ключ (адрес appcast хранится как
    /// `MSAppcastURL`).
    private func updateConfiguration(_ key: String, plistKey: String? = nil) -> String? {
        if let value = ProcessInfo.processInfo.environment["MEDIASTACK_" + key],
           !value.isEmpty {
            return value
        }
        let name = plistKey ?? ("MS" + key)
        guard let value = bundle.object(forInfoDictionaryKey: name) as? String,
              !value.isEmpty else { return nil }
        return value
    }

    func checkForAppUpdate(channel: UpdateChannel) async throws -> AppUpdate? {
        guard let raw = updateConfiguration("APPCAST_URL", plistKey: "MSAppcastURL"),
              let url = URL(string: raw) else {
            throw UpdateManifestError.missingFeedURL
        }
        return try await AppUpdateChecker(
            feedURL: url,
            installedVersion: appVersion,
            channel: channel
        ).check()
    }

    /// Скачивает, проверяет и планирует обновления компонентов. Ничего не
    /// устанавливается.
    func checkComponentUpdates(channel: UpdateChannel) async throws -> UpdatePlan {
        guard let raw = updateConfiguration("COMPONENTS_FEED_URL"),
              let url = URL(string: raw) else {
            throw UpdateManifestError.missingFeedURL
        }
        let publicKey = updateConfiguration("UPDATE_PUBLIC_KEY")
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw HTTPError.status(code: http.statusCode, body: "")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let envelope = try decoder.decode(SignedUpdateManifest.self, from: data)
        try UpdateSignature.verify(envelope, publicKeyBase64: publicKey)

        guard let catalog = configuredCatalog else { return UpdatePlan(updates: [], blocked: [], checkedAt: Date()) }
        var installed: [String: String] = [:]
        for manifest in catalog.components {
            installed[manifest.id] = version(for: manifest.componentID) ?? manifest.version
        }
        return UpdatePlanner(appVersion: appVersion, channel: channel).plan(
            manifest: envelope.manifest,
            installedVersions: installed
        )
    }

    func install(update: ComponentUpdate, archive: URL) throws -> ManagedComponentInstallation {
        guard let layout, let catalog = configuredCatalog,
              let manifest = catalog.manifest(for: update.componentID) else {
            throw MediaStackError.componentNotFound(update.id)
        }
        let registry = managedRegistry ?? ManagedComponentRegistry(
            fileURL: layout.stateDirectory
                .appendingPathComponent("updates", isDirectory: true)
                .appendingPathComponent("installed.json")
        )
        let installer = ManagedComponentInstaller(layout: layout, registry: registry)
        return try installer.install(update: update, archive: archive, manifest: manifest)
    }

    func downloadUpdate(_ update: ComponentUpdate) async throws -> URL {
        guard let url = URL(string: update.url), let layout else {
            throw UpdateManifestError.invalidSHA256(update.url)
        }
        let directory = layout.stateDirectory
            .appendingPathComponent("updates", isDirectory: true)
            .appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(
            "\(update.id)-\(update.version)-\(UUID().uuidString)"
        )
        let (temporary, response) = try await URLSession.shared.download(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw HTTPError.status(code: http.statusCode, body: "")
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }

    // MARK: - Инструменты

    // MARK: - Пункт входа

    /// Фактическое состояние регистрации, всегда читаемое из системы — никогда
    /// из `settings.launchAtLogin`, где хранится лишь намерение.
    var loginItemState: LoginItemState {
        switch SMAppService.mainApp.status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        default: .notRegistered
        }
    }

    /// Приводит системную регистрацию в соответствие с сохранённым намерением.
    /// Ошибка сохраняется для интерфейса: отказ в регистрации должен быть виден,
    /// а не проглочен, и приложение не должно выглядеть зарегистрированным, когда
    /// оно таковым не является.
    func syncLoginItem(to enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled {
                if service.status != .enabled {
                    try service.register()
                }
            } else if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            }
            loginItemError = nil
        } catch {
            loginItemError = error.localizedDescription
        }
    }

    /// Открывает панель Системных настроек, которая одобряет пункт входа.
    func openLoginItemSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    // MARK: - Режим интерфейса

    /// Режим, сохранённый в settings.json, читаемый без построения всего
    /// рантайма: нужен до того, как появится первое окно — и чтобы рано
    /// разместить приложение, и чтобы решить, должно ли окно вообще открываться.
    static func savedInterfaceMode() -> InterfaceMode {
        let layout = DataLayout.standard()
        guard let settings = try? SettingsStore(fileURL: layout.settingsFile).load() else {
            return .default
        }
        return settings.interfaceMode
    }

    /// Применяет сохранённый режим как можно раньше — из
    /// `applicationWillFinishLaunching`, чтобы иконка Dock в режиме строки меню
    /// ни при каких обстоятельствах не мелькала.
    func applyLaunchInterfaceMode() {
        setInterfaceMode(Self.savedInterfaceMode())
    }

    /// Задаёт, где приложение показывает себя: Dock (regular) или строка меню
    /// (accessory), не трогая фокус. Вызывается при сохранении и ещё раз при
    /// запуске, чтобы восстановленный режим совпадал с settings.json без
    /// перезапуска. Окно никогда не трогается — переключение косметическое и
    /// не должно тревожить серверы.
    func applyInterfaceMode(_ mode: InterfaceMode) {
        setInterfaceMode(mode)
        if mode == .menuBar {
            // Исчезновение иконки Dock не должно унести с собой открытое окно.
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func setInterfaceMode(_ mode: InterfaceMode) {
        appliedInterfaceMode = mode
        let policy: NSApplication.ActivationPolicy = mode == .menuBar ? .accessory : .regular
        NSApp.setActivationPolicy(policy)
        menuBarController.isVisible = mode == .menuBar
    }

    /// Режим, действующий сейчас — то, что реально установил последний apply.
    private(set) var appliedInterfaceMode: InterfaceMode = .default

    /// Возвращает сохранённый режим, если что-то его изменило — SwiftUI
    /// повторно устанавливает regular-политику при построении сцен, из-за чего
    /// иконка Dock вернулась бы. Дёшево вызывать при каждом обновлении статуса.
    func enforceInterfaceMode() {
        let expected: NSApplication.ActivationPolicy =
            appliedInterfaceMode == .menuBar ? .accessory : .regular
        guard NSApp.activationPolicy() != expected else { return }
        setInterfaceMode(appliedInterfaceMode)
    }

    // MARK: - Настройки

    /// Сохраняет настройки и обновляет provisioning. Изменения портов и
    /// автозапуска требуют перезапуска, потому что супервизор привязывает порты
    /// в момент порождения процессов. Изменение только прокси перезапускает
    /// лишь решатель.
    func apply(
        settings newSettings: AppSettings,
        proxyPassword: String? = nil,
        clearProxyPassword: Bool = false,
        jellyfinAdminPassword: String? = nil
    ) async throws {
        guard let settingsStore else {
            throw MediaStackError.permissionDenied(path: "settings.json")
        }
        let previousSettings = settings
        // Что работает, когда пользователь нажимает «Применить»: когда apply
        // сообщает об успехе, всё это должно снова работать, иначе зелёное
        // уведомление опишет состояние, которого система не достигла.
        let runningBefore = Set(
            await allStatuses().filter { $0.state == .running }.map(\.id)
        )
        let previousPassword = try? secrets.secret(
            for: ProvisioningSecretKey.solverProxyPassword
        )
        let previousMetadataEnvironments = Dictionary(
            uniqueKeysWithValues: ProxySettings.metadataComponentIDs.map { component in
                (
                    component,
                    metadataProxyEnvironment(
                        for: previousSettings,
                        component: component,
                        password: previousPassword
                    )
                )
            }
        )
        let networkChanged = newSettings.network != previousSettings.network
        let proxyParametersChanged =
            newSettings.proxy.enabled != previousSettings.proxy.enabled
            || newSettings.proxy.server != previousSettings.proxy.server
            || newSettings.proxy.username != previousSettings.proxy.username
            || proxyPassword != nil
            || clearProxyPassword
        let proxyChanged = newSettings.proxy != previousSettings.proxy
            || proxyPassword != nil
            || clearProxyPassword
        let requiresRestart = newSettings.ports != settings.ports
            || newSettings.autoStart != settings.autoStart
            || newSettings.componentConfigDirectories != settings.componentConfigDirectories

        do {
            if let proxyPassword, !proxyPassword.isEmpty {
                try secrets.setSecret(
                    proxyPassword,
                    for: ProvisioningSecretKey.solverProxyPassword
                )
            } else if clearProxyPassword {
                try secrets.removeSecret(
                    for: ProvisioningSecretKey.solverProxyPassword
                )
            }
            // Вручную введённый пароль администратора Jellyfin живёт в Keychain,
            // как и любой другой секрет: именно он позволяет приложению
            // аутентифицироваться и пересоздать API-ключ, когда сохранённого
            // пароля больше нет (обычно после переноса данных приложения на
            // другой Mac).
            if let jellyfinAdminPassword, !jellyfinAdminPassword.isEmpty {
                try secrets.setSecret(
                    jellyfinAdminPassword,
                    for: ProvisioningSecretKey.jellyfinAdminPassword
                )
            }
            try settingsStore.save(newSettings)
        } catch {
            if proxyChanged {
                restoreProxyPassword(previousPassword)
            }
            throw error
        }
        settings = newSettings

        // Пункт входа — системный эффект сохранения: намерение живёт в
        // settings.json, регистрация в SMAppService, а здесь единственное место,
        // где осознанное изменение намерения доходит до системы. Неизменённое
        // намерение никогда не перерегистрируется — статус, который пользователь
        // выключил в Системных настройках, остаётся выключенным и продолжает
        // отображаться.
        if newSettings.launchAtLogin != previousSettings.launchAtLogin {
            syncLoginItem(to: newSettings.launchAtLogin)
        }
        // Режим интерфейса — чистое переключение представления: применяем его
        // сразу после сохранения, чтобы пользователь увидел результат без
        // перезапуска.
        if newSettings.interfaceMode != previousSettings.interfaceMode {
            applyInterfaceMode(newSettings.interfaceMode)
        }

        if let preparation {
            let refreshed = ComponentPreparation(
                catalog: preparation.catalog,
                layout: preparation.layout,
                settings: newSettings,
                secrets: preparation.secrets
            )
            self.preparation = refreshed
            if let provisioning {
                await provisioning.update(
                    settings: newSettings,
                    steps: ProvisioningPlan(preparation: refreshed).steps()
                )
            }
        }

        // Журнал помечает зависящие от папки шаги как выполненные, поэтому
        // иначе изменённая папка никогда не добралась бы до компонентов: в
        // настройках были бы новые пути, а Radarr, Sonarr и Jellyfin оставались
        // бы на старых. Сбрасываем их здесь; ветка перезапуска ниже выполнит их
        // снова через startAllAndProvision, а всё остальное — через вызов converge
        // после неё.
        let mediaDirectoriesChanged =
            newSettings.mediaDirectories != previousSettings.mediaDirectories
        let downloadDirectoryChanged =
            newSettings.downloadDirectory != previousSettings.downloadDirectory
        if mediaDirectoriesChanged || downloadDirectoryChanged {
            await resetDirectoryDependentSteps(
                media: mediaDirectoriesChanged,
                downloads: downloadDirectoryChanged
            )
        }

        if requiresRestart, let catalog = configuredCatalog {
            await supervisor?.stopAll()
            supervisor = nil
            configuredCatalog = nil
            _ = build(catalog: catalog, bundle: bundle)
            try await startAllAndProvision()
            return
        }

        if mediaDirectoriesChanged || downloadDirectoryChanged {
            try await convergeDirectoryDependentSteps(
                media: mediaDirectoriesChanged,
                downloads: downloadDirectoryChanged
            )
        }

        guard let supervisor else { return }

        if networkChanged {
            let previous = Self.exposedComponents(previousSettings)
            let current = Self.exposedComponents(newSettings)
            let changed = previous.symmetricDifference(current)
            let seerrID = ComponentID("seerr")
            let jellyfinID = ComponentID("jellyfin")
            for component in changed {
                let id = ComponentID(component)
                // Jellyfin сам привязывается ко всем интерфейсам; от этого
                // выбора зависит только адрес, показываемый в настройках.
                if id == jellyfinID { continue }
                if id == seerrID {
                    await supervisor.updateComponentEnvironment(
                        Self.seerrEnvironment(for: newSettings),
                        for: id
                    )
                }
                guard await supervisor.status(for: id).state.isRunning else {
                    continue
                }
                try await supervisor.restart(id)
            }
            try await provisionLANAuthentication(
                exposed: current.subtracting(previous)
            )
        }

        var metadataChanged = false
        for component in ProxySettings.metadataComponentIDs {
            let id = ComponentID(component)
            let previousEnvironment = previousMetadataEnvironments[component] ?? [:]
            let newEnvironment = currentMetadataProxyEnvironment(
                for: newSettings,
                component: component
            )
            guard newEnvironment != previousEnvironment else { continue }
            await supervisor.updateComponentEnvironment(
                newEnvironment,
                for: id
            )
            guard await supervisor.status(for: id).state.isRunning else {
                continue
            }
            try await supervisor.restart(id)
            metadataChanged = true
        }

        if proxyParametersChanged {
            let solverID = ComponentID("solver")
            await supervisor.updateComponentEnvironment(
                solverProxyEnvironment(for: newSettings),
                for: solverID
            )
            if await supervisor.status(for: solverID).state.isRunning {
                do {
                    try await supervisor.restart(solverID)
                } catch {
                    try? settingsStore.save(previousSettings)
                    settings = previousSettings
                    if newSettings.launchAtLogin != previousSettings.launchAtLogin {
                        // Настройки откатились, поэтому откатилось и
                        // сохранённое намерение — пусть системная регистрация
                        // следует за намерением.
                        syncLoginItem(to: previousSettings.launchAtLogin)
                    }
                    restoreProxyPassword(previousPassword)
                    await supervisor.updateComponentEnvironment(
                        solverProxyEnvironment(for: previousSettings),
                        for: solverID
                    )
                    try? await supervisor.restart(solverID)
                    throw SolverProxyError.applyFailed(error.localizedDescription)
                }
            }
        }

        // Перезапуск может оставить компонент остановленным, ни один вызов не
        // бросив исключения — проглоченное восстановление, процесс, умерший
        // сразу после проверки готовности. Такой apply не удался, и пользователь
        // должен узнать, какие компоненты остались остановлены, а не увидеть
        // зелёное уведомление.
        if networkChanged || proxyChanged || metadataChanged {
            try await requireRunning(before: runningBefore)
        }
    }

    /// Бросает исключение, если компонент, работавший до изменения, после него
    /// не работает, называя каждый такой компонент.
    private func requireRunning(
        before previouslyRunning: Set<ComponentID>
    ) async throws {
        guard let supervisor, !previouslyRunning.isEmpty else { return }
        var stopped: [String] = []
        for id in previouslyRunning.sorted(by: { $0.rawValue < $1.rawValue }) {
            if await supervisor.status(for: id).state != .running {
                stopped.append(id.rawValue)
            }
        }
        guard stopped.isEmpty else {
            throw MediaStackError.componentsNotRunningAfterApply(stopped)
        }
    }

    // MARK: - Изменения каталогов

    /// Шаги, читающие каталоги медиатеки и загрузок из настроек.
    ///
    /// Журнал помечает их выполненными, поэтому простая смена папки в настройках
    /// сама по себе ничего не делает: компоненты продолжили бы использовать старые
    /// пути, пока интерфейс показывает новые.
    private static func directoryDependentSteps(
        media: Bool,
        downloads: Bool
    ) -> [(id: ComponentID, steps: Set<String>)] {
        var result: [(id: ComponentID, steps: Set<String>)] = []
        if media {
            result.append((ComponentID("jellyfin"), ["jellyfin.libraries"]))
            result.append((ComponentID("radarr"), ["radarr.root-folder"]))
            result.append((ComponentID("sonarr"), ["sonarr.root-folder"]))
        }
        if downloads {
            result.append((ComponentID("transmission"), ["transmission.rpc"]))
        }
        return result
    }

    private func resetDirectoryDependentSteps(media: Bool, downloads: Bool) async {
        guard let provisioning, let catalog = configuredCatalog else { return }
        for entry in Self.directoryDependentSteps(media: media, downloads: downloads)
        where catalog.contains(entry.id) {
            await provisioning.resetSteps(entry.steps, for: entry.id)
        }
    }

    /// Немедленно выполняет сброшенные шаги, чтобы новые папки добрались до
    /// компонентов без перезапуска приложения. Не работающий компонент сохраняет
    /// прогресс сброса и сойдётся при следующем запуске.
    private func convergeDirectoryDependentSteps(
        media: Bool,
        downloads: Bool
    ) async throws {
        guard let provisioning,
              let supervisor,
              let catalog = configuredCatalog else { return }
        for entry in Self.directoryDependentSteps(media: media, downloads: downloads)
        where catalog.contains(entry.id) {
            let outcome = await provisioning.provision(entry.id) { candidate in
                await supervisor.status(for: candidate).state.isRunning
            }
            lastOutcomes.merge([entry.id: outcome]) { _, new in new }
        }
        try await refreshLANBindings()
    }

    private static func exposedComponents(_ settings: AppSettings) -> Set<String> {
        guard settings.network.allowLANAccess else { return [] }
        return Set(settings.network.lanComponents)
    }

    /// Компоненты, адрес привязки которых управляет приложение и чья
    /// собственная учётная запись поэтому должна существовать до открытия порта.
    static let servarrComponents = ["sonarr", "radarr", "prowlarr"]

    private func restoreProxyPassword(_ password: String?) {
        if let password, !password.isEmpty {
            try? secrets.setSecret(
                password,
                for: ProvisioningSecretKey.solverProxyPassword
            )
        } else {
            try? secrets.removeSecret(
                for: ProvisioningSecretKey.solverProxyPassword
            )
        }
    }

    // MARK: - Проверка и починка связей

    func integrationChecks() async -> [IntegrationCheck] {
        guard let preparation else { return [] }
        return await IntegrationInspector(preparation: preparation).checkAll()
    }

    func isReady(_ id: ComponentID) async -> Bool {
        guard let supervisor else { return false }
        return await supervisor.status(for: id).state.isRunning
    }

    /// Чинит связь повторным запуском управляющего её шага provisioning.
    @discardableResult
    func repair(links: [IntegrationLink]) async -> [ComponentID: ProvisioningOutcome] {
        guard let provisioning else { return [:] }
        var groups: [ComponentID: Set<String>] = [:]
        for link in links {
            groups[link.owner, default: []].insert(link.stepID)
        }
        var outcomes: [ComponentID: ProvisioningOutcome] = [:]
        for (owner, steps) in groups {
            outcomes[owner] = await provisioning.repair(
                steps: steps,
                of: owner,
                isReady: { [weak self] id in
                    await self?.isReady(id) ?? false
                }
            )
        }
        lastOutcomes.merge(outcomes) { _, new in new }
        return outcomes
    }

    @discardableResult
    func repairAllProvisioning() async -> [ComponentID: ProvisioningOutcome] {
        guard let provisioning else { return [:] }
        let outcomes = await provisioning.repairAll { [weak self] id in
            await self?.isReady(id) ?? false
        }
        lastOutcomes = outcomes
        return outcomes
    }

    // MARK: - Инструменты

    /// Находит встроенные вспомогательные инструменты, адресуемые
    /// заполнителями манифеста.
    private static func toolPaths(bundle: Bundle) -> [String: String] {
        guard let resources = bundle.resourceURL else { return [:] }
        let candidates = [
            resources.appendingPathComponent("Components/tools/ffmpeg", isDirectory: true),
            resources.appendingPathComponent("Components/Tools/ffmpeg", isDirectory: true),
            resources.appendingPathComponent("Tools/ffmpeg", isDirectory: true),
        ]
        let fileManager = FileManager.default
        for base in candidates {
            guard let enumerator = fileManager.enumerator(
                at: base,
                includingPropertiesForKeys: nil
            ) else { continue }
            for case let url as URL in enumerator
            where url.lastPathComponent == "ffmpeg"
                && fileManager.isExecutableFile(atPath: url.path) {
                return ["ffmpeg": url.path]
            }
        }
        return [:]
    }
}

/// Координирует завершение так, чтобы процессы компонентов исчезали до выхода
/// приложения.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var terminationInProgress = false

    /// Пока истинно, главное окно не должно быть на экране: в режиме строки
    /// меню приложение запускается сразу в строку состояния и показывает окно
    /// только по запросу.
    private var mainWindowSuppressed = false
    private var windowObserver: NSObjectProtocol?

    /// До создания первого окна: в режиме строки меню приложение должно сразу
    /// уходить в строку состояния вместо мелькания иконкой Dock.
    func applicationWillFinishLaunching(_ notification: Notification) {
        ApplicationRuntime.shared.applyLaunchInterfaceMode()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // SwiftUI настраивает свои сцены после этого колбэка и может вернуть
        // regular-политику; утверждаем её один раз сейчас, один раз на следующем
        // повороте runloop и ещё раз чуть позже, когда настройка устоится.
        ApplicationRuntime.shared.enforceInterfaceMode()
        DispatchQueue.main.async {
            ApplicationRuntime.shared.enforceInterfaceMode()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            ApplicationRuntime.shared.enforceInterfaceMode()
        }
        guard ApplicationRuntime.shared.appliedInterfaceMode == .menuBar else { return }
        startSuppressingMainWindow()
    }

    /// Иконка Dock не должна возвращаться, когда приложение активируется —
    /// SwiftUI может сбросить политику в любой момент во время обработки сцен.
    func applicationDidBecomeActive(_ notification: Notification) {
        ApplicationRuntime.shared.enforceInterfaceMode()
    }

    private func enforceSavedMode() {
        ApplicationRuntime.shared.enforceInterfaceMode()
    }

    /// Скрывает главное окно в момент, когда оно пытается появиться, не дожидаясь
    /// его отрисовки: SwiftUI показывает стартовое окно сразу после
    /// `didFinishLaunching`, а уведомление о ключевом окне срабатывает, пока окно
    /// ещё вне экрана, поэтому ничего не мелькает.
    private func startSuppressingMainWindow() {
        mainWindowSuppressed = true
        NSApp.windows.forEach(hideIfMainWindow)
        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.mainWindowSuppressed {
                    NSApp.windows.forEach(self.hideIfMainWindow)
                }
                // Скрывается ли окно или открывается, SwiftUI мог только что
                // сбросить политику активации — возвращаем её обратно.
                self.enforceSavedMode()
            }
        }
    }

    /// Прекращает скрывать: вызывается прямо перед явным запросом окна
    /// (пункт в трее, повторное открытие), после чего окну разрешено остаться.
    func revealMainWindow() {
        mainWindowSuppressed = false
    }

    /// Spotlight и `open -a` считаются явным запросом приложения.
    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows: Bool
    ) -> Bool {
        revealMainWindow()
        return true
    }

    private func hideIfMainWindow(_ window: NSWindow) {
        // Панели (предупреждения), меню и строка состояния — не главное окно.
        guard !(window is NSPanel) else { return }
        let kind = String(describing: type(of: window))
        guard !kind.contains("Menu"),
              !kind.contains("StatusBar"),
              !kind.contains("Popover") else { return }
        window.orderOut(nil)
    }

    func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        guard !terminationInProgress else {
            return .terminateLater
        }
        terminationInProgress = true

        Task { @MainActor in
            let forced = await ApplicationRuntime.shared.shutdown()
            if !forced.isEmpty {
                let localization = Localization()
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = localization[.quitForcedTitle]
                alert.informativeText = localization.format(
                    .quitForcedBody,
                    forced.map(\.rawValue).sorted().joined(separator: ", ")
                )
                alert.runModal()
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Закрытие окна оставляет серверы работающими; останавливает их только Cmd+Q.
    func applicationShouldTerminateAfterLastWindowClosed(
        _ sender: NSApplication
    ) -> Bool {
        false
    }
}
