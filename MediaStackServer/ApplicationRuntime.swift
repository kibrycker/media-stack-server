import AppKit
import Foundation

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
    private(set) var preparation: ComponentPreparation?
    private(set) var provisioning: ProvisioningEngine?
    private(set) var lastOutcomes: [ComponentID: ProvisioningOutcome] = [:]
    private var configuredCatalog: ComponentCatalog?
    private var bundle: Bundle = .main
    private var settingsStore: SettingsStore?
    private let secrets = KeychainSecretStore()

    private init() {}

    var isConfigured: Bool { supervisor != nil }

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
    func startAllAndProvision() async -> [ComponentID: ProvisioningOutcome] {
        guard let supervisor else { return [:] }
        await supervisor.startAll()

        guard let provisioning else { return [:] }
        let outcomes = await provisioning.provisionAll { id in
            await supervisor.status(for: id).state.isRunning
        }
        lastOutcomes = outcomes
        return outcomes
    }

    func hasRunningProcesses() async -> Bool {
        await supervisor?.isAnyProcessRunning() ?? false
    }

    /// Stops every component with a hard deadline before the app is allowed to exit.
    func shutdown() async {
        guard let supervisor else { return }
        await supervisor.shutdown(totalDeadline: .seconds(20))
    }

    // MARK: - Settings

    /// Persists settings and refreshes provisioning. Port and auto-start changes
    /// require a restart, because the supervisor binds ports when it spawns.
    func apply(settings newSettings: AppSettings) async throws {
        guard let settingsStore else {
            throw MediaStackError.permissionDenied(path: "settings.json")
        }
        let requiresRestart = newSettings.ports != settings.ports
            || newSettings.autoStart != settings.autoStart
            || newSettings.componentConfigDirectories != settings.componentConfigDirectories

        try settingsStore.save(newSettings)
        settings = newSettings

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

        if requiresRestart, let catalog = configuredCatalog {
            await supervisor?.stopAll()
            supervisor = nil
            configuredCatalog = nil
            _ = build(catalog: catalog, bundle: bundle)
            await startAllAndProvision()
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

    func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        guard !terminationInProgress else {
            return .terminateLater
        }
        terminationInProgress = true

        Task { @MainActor in
            await ApplicationRuntime.shared.shutdown()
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
