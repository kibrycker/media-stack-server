import AppKit
import Darwin
import Foundation
import ServiceManagement

/// Registration state of the login item, always read back from the system so
/// a change made behind the app's back (System Settings, an app update that
/// moved the bundle) stays visible instead of being masked by the stored
/// intent.
enum LoginItemState: Equatable {
    case enabled
    case notRegistered
    case requiresApproval
    case notFound
}

/// Owns the process supervisor and provisioning state for the lifetime of the
/// application.
///
/// The catalog is loaded by `AppModel`; this type turns it into a concrete
/// supervisor configuration and provides the shutdown contract used by
/// `applicationShouldTerminate`.
@MainActor
final class ApplicationRuntime {
    static let shared = ApplicationRuntime()

    private(set) var supervisor: ProcessSupervisor?
    private(set) var configurationError: String?
    private(set) var settings: AppSettings = .defaults()
    /// Last failure of a login-item registration attempt, shown verbatim in
    /// Settings. Cleared by the next successful attempt.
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

    /// Menu-bar presence: created lazily so the status item only exists once
    /// the app is configuring itself, not at static init.
    lazy var menuBarController = MenuBarController()

    private init() {}

    var isConfigured: Bool { supervisor != nil }

    var appVersion: String {
        bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    /// Builds the supervisor once. Later calls are ignored so a catalog reload
    /// cannot leave two owners of the same processes.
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
            // Restore the saved presentation mode as early as the runtime is
            // built: a menu-bar launch must not flash a Dock icon.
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

            // The hook loads settings at spawn time, so a settings change is
            // picked up on the next start even before the engine is refreshed.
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

    // MARK: - Lifecycle

    func startAll() async {
        await supervisor?.startAll()
    }

    func stopAll() async {
        await supervisor?.stopAll()
    }

    /// Starts every enabled component and then converges its configuration.
    ///
    /// Provisioning only touches components that report `running`; a component
    /// that failed to start stays untouched and its dependants are skipped by
    /// the engine.
    @discardableResult
    func startAllAndProvision() async throws -> [ComponentID: ProvisioningOutcome] {
        guard let supervisor else { return [:] }
        await supervisor.startAll()

        guard let provisioning else { return [:] }
        let outcomes = await provisioning.provisionAll { id in
            await supervisor.status(for: id).state.isRunning
        }
        lastOutcomes = outcomes
        // A Servarr login may have been created just now, so the port can be
        // opened on the next start rather than during this one.
        try await refreshLANBindings()
        return outcomes
    }

    /// Applies bind addresses that only become valid once a component's own
    /// login exists. Called after provisioning, which may have protected a
    /// Servarr application that was still listening on loopback.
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

    /// Creates the login of newly exposed Servarr applications and then opens
    /// their ports. Without this, enabling LAN access would either expose an
    /// open web UI or leave the port closed until the next launch.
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

    /// Stops every component with a hard deadline before the app is allowed to exit.
    /// Returns components that had to be killed after the deadline.
    @discardableResult
    func shutdown() async -> [ComponentID] {
        guard let supervisor else { return [] }
        return await supervisor.shutdown(totalDeadline: .seconds(20))
    }

    // MARK: - Component actions

    func allStatuses() async -> [ComponentStatus] {
        await supervisor?.allStatuses() ?? []
    }

    func status(for id: ComponentID) async -> ComponentStatus {
        await supervisor?.status(for: id) ?? ComponentStatus(id: id)
    }

    func startComponent(_ id: ComponentID) async throws {
        guard let supervisor else { throw MediaStackError.notRunning(id.rawValue) }
        try await supervisor.start(id)
        // A freshly started Servarr application may still be missing the login
        // that must exist before its port can be opened to the network.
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
        // A restart is a start too: steps reset while the component was down
        // (a changed media directory, a reset component) must run now instead
        // of waiting for «Start all» or an app restart.
        try await convergePendingSteps(of: id)
    }

    /// Runs whatever provisioning steps the component still has pending once
    /// it reports running, so a setting changed while it was stopped reaches
    /// it on this start (media-directory-reapply: «настройка применяется при
    /// следующем запуске этого компонента»).
    private func convergePendingSteps(of id: ComponentID) async throws {
        guard let provisioning, let supervisor else { return }
        let outcome = await provisioning.provision(id) { candidate in
            await supervisor.status(for: candidate).state.isRunning
        }
        lastOutcomes.merge([id: outcome]) { _, new in new }
        try await refreshLANBindings()
    }

    // MARK: - Data reset

    /// Deletes one component's own data — config, data, cache, its provisioning
    /// secrets and its ledger progress — so the next start provisions it from
    /// scratch (proposal.md).
    ///
    /// The component must be stopped. The check runs after the user's
    /// confirmation and covers the design's race: nothing may hold files open
    /// while the directories are deleted (design.md, decision 3). No auto-stop
    /// happens here — the UI disables the action instead.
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

    /// Installed version from the managed layer, or the bundle catalog version.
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

    /// Address reachable from another computer on the same network. Only
    /// meaningful for components the user explicitly exposed.
    func lanWebURL(for id: ComponentID) -> URL? {
        lanWebURL(for: id, settings: settings)
    }

    /// Same as above, but against a draft so settings can preview the address
    /// before it is applied.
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

    /// Username and generated password for component web UIs that require a
    /// login. Returns nil until provisioning has stored the secret.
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

    /// The environment as it stands after the settings (and the Keychain
    /// secret) have already been written.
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

    // MARK: - Diagnostics

    /// Collects every known secret so it can be removed from the archive.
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

    // MARK: - Backups and updates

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

    /// URL and key come from Info.plist so a signed release can point at its own
    /// feed; environment variables make local acceptance runs possible.
    /// `plistKey` overrides the Info.plist name when it deviates from the
    /// `MS` + key convention (the appcast URL is stored as `MSAppcastURL`).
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

    /// Downloads, verifies and plans component updates. Nothing is installed.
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

    // MARK: - Tools

    // MARK: - Login item

    /// Actual registration state, always read from the system — never from
    /// `settings.launchAtLogin`, which only stores the intent.
    var loginItemState: LoginItemState {
        switch SMAppService.mainApp.status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        default: .notRegistered
        }
    }

    /// Brings the system registration in line with the stored intent. A
    /// failure is kept for the UI: a refused registration must be visible,
    /// not swallowed, and the app must not look registered when it is not.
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

    /// Opens the System Settings pane that approves the login item.
    func openLoginItemSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    // MARK: - Interface mode

    /// The mode saved in settings.json, read without building the whole
    /// runtime: needed before the first window exists, both to place the app
    /// early and to decide whether the window should even open.
    static func savedInterfaceMode() -> InterfaceMode {
        let layout = DataLayout.standard()
        guard let settings = try? SettingsStore(fileURL: layout.settingsFile).load() else {
            return .default
        }
        return settings.interfaceMode
    }

    /// Applies the saved mode as early as possible — from
    /// `applicationWillFinishLaunching`, so the Dock icon never has a reason
    /// to flash in menu-bar mode.
    func applyLaunchInterfaceMode() {
        setInterfaceMode(Self.savedInterfaceMode())
    }

    /// Applies where the app presents itself: the Dock (regular) or the menu
    /// bar (accessory), without touching focus. Called on save and again at
    /// launch, so the restored mode matches settings.json without a restart.
    /// The window is never touched — switching is cosmetic and must not
    /// disturb the servers.
    func applyInterfaceMode(_ mode: InterfaceMode) {
        setInterfaceMode(mode)
        if mode == .menuBar {
            // Dropping the Dock icon must not drop the open window with it.
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func setInterfaceMode(_ mode: InterfaceMode) {
        appliedInterfaceMode = mode
        let policy: NSApplication.ActivationPolicy = mode == .menuBar ? .accessory : .regular
        NSApp.setActivationPolicy(policy)
        menuBarController.isVisible = mode == .menuBar
    }

    /// The mode currently in effect — what the last apply actually set.
    private(set) var appliedInterfaceMode: InterfaceMode = .default

    /// Puts the saved mode back if something else has changed it — SwiftUI
    /// re-asserts the regular policy while setting up its scenes, which would
    /// bring the Dock icon back. Cheap enough to call on every status refresh.
    func enforceInterfaceMode() {
        let expected: NSApplication.ActivationPolicy =
            appliedInterfaceMode == .menuBar ? .accessory : .regular
        guard NSApp.activationPolicy() != expected else { return }
        setInterfaceMode(appliedInterfaceMode)
    }

    // MARK: - Settings

    /// Persists settings and refreshes provisioning. Port and auto-start changes
    /// require a restart, because the supervisor binds ports when it spawns.
    /// A proxy-only change restarts just the solver.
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
        // What is running when the user presses Apply: every one of these must
        // be running again when apply reports success, otherwise the green
        // notice would describe a state the system is not in.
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
            // A manually entered Jellyfin admin password lives in the Keychain
            // like every other secret: it is what lets the app authenticate and
            // recreate the API key when the stored password is gone (typically
            // after app data was copied to another Mac).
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

        // The login item is a system-side effect of saving: the intent lives
        // in settings.json, the registration in SMAppService, and this is the
        // single place where a deliberate change of the intent reaches the
        // system. An unchanged intent never re-registers — a status the user
        // turned off in System Settings stays off and keeps being displayed.
        if newSettings.launchAtLogin != previousSettings.launchAtLogin {
            syncLoginItem(to: newSettings.launchAtLogin)
        }
        // The interface mode is a pure presentation switch: apply it right
        // after the save so the user sees the result without a restart.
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

        // The ledger records folder-dependent steps as completed, so a changed
        // directory would otherwise never reach the components: Settings would
        // show the new paths while Radarr, Sonarr and Jellyfin keep the old
        // ones. Reset them here; the restart branch below runs them again via
        // startAllAndProvision, everything else via the converge call after it.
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
                // Jellyfin binds every interface on its own; only the address
                // shown in settings depends on this choice.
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
                        // The settings rolled back, so the stored intent did too —
                        // keep the system registration following the intent.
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

        // A restart can leave a component stopped without any call throwing —
        // a swallowed restore, a process that dies right after its readiness
        // check. Such an apply failed, and the user must learn which components
        // stayed down instead of a green notice.
        if networkChanged || proxyChanged || metadataChanged {
            try await requireRunning(before: runningBefore)
        }
    }

    /// Throws when a component that was running before a change is not running
    /// after it, naming every such component.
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

    // MARK: - Directory changes

    /// Steps that read the media and download folders from settings.
    ///
    /// The ledger records them as completed, so changing a folder in Settings
    /// does nothing on its own: the components would keep the old paths while
    /// the UI shows the new ones.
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

    /// Runs the reset steps immediately, so the new folders reach the
    /// components without an app restart. A component that is not running keeps
    /// its reset progress and converges on the next start.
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

    /// Components whose bind address the application manages and whose own
    /// login must therefore exist before the port can be opened.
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

    // MARK: - Integration checks and repair

    func integrationChecks() async -> [IntegrationCheck] {
        guard let preparation else { return [] }
        return await IntegrationInspector(preparation: preparation).checkAll()
    }

    func isReady(_ id: ComponentID) async -> Bool {
        guard let supervisor else { return false }
        return await supervisor.status(for: id).state.isRunning
    }

    /// Repairs the link by re-running its owning provisioning step.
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

    // MARK: - Tools

    /// Locates bundled helper tools addressed by manifest placeholders.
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

/// Coordinates termination so component processes are gone before the app exits.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var terminationInProgress = false

    /// While true the main window must not be on screen: in menu-bar mode the
    /// app launches straight into the status bar and shows the window only
    /// when it is asked for.
    private var mainWindowSuppressed = false
    private var windowObserver: NSObjectProtocol?

    /// Before the first window is created: in menu-bar mode the app must go
    /// straight to the status bar instead of flashing a Dock icon.
    func applicationWillFinishLaunching(_ notification: Notification) {
        ApplicationRuntime.shared.applyLaunchInterfaceMode()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // SwiftUI sets up its scenes after this callback and can force the
        // regular policy back; assert once now, once on the next runloop turn
        // and once a beat later, after its setup has settled.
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

    /// The Dock icon must not come back when the app is activated — SwiftUI
    /// may reset the policy at any point during its scene handling.
    func applicationDidBecomeActive(_ notification: Notification) {
        ApplicationRuntime.shared.enforceInterfaceMode()
    }

    private func enforceSavedMode() {
        ApplicationRuntime.shared.enforceInterfaceMode()
    }

    /// Hides the main window the moment it tries to appear, without waiting
    /// for it to be painted: SwiftUI shows the launch window right after
    /// `didFinishLaunching`, and the key-window notification fires while the
    /// window is still off-screen, so nothing flashes.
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
                // Whether the window is being hidden or opened, SwiftUI may
                // have just reset the activation policy — put it back.
                self.enforceSavedMode()
            }
        }
    }

    /// Stops hiding: called right before an explicit request for the window
    /// (tray item, reopen) so the window is allowed to stay.
    func revealMainWindow() {
        mainWindowSuppressed = false
    }

    /// Spotlight and `open -a` count as an explicit request for the app.
    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows: Bool
    ) -> Bool {
        revealMainWindow()
        return true
    }

    private func hideIfMainWindow(_ window: NSWindow) {
        // Panels (alerts), menus and the status bar are not the main window.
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

    /// Closing the window keeps the servers running; only Cmd+Q stops them.
    func applicationShouldTerminateAfterLastWindowClosed(
        _ sender: NSApplication
    ) -> Bool {
        false
    }
}
