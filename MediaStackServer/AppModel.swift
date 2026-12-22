import AppKit
import Foundation
import Observation

/// Application-wide state: catalog, live component statuses, settings draft,
/// integrations, logs and updates. Views only read this model and call intents;
/// domain decisions stay in `MediaStackKit`.
@MainActor
@Observable
final class AppModel {
    enum CatalogState {
        case loaded(ComponentCatalog)
        case failed(CatalogIssueList)
    }

    enum SidebarItem: String, CaseIterable, Identifiable {
        case overview
        case components
        case integrations
        case updates
        case logs
        case settings

        var id: String { rawValue }

        var key: L10nKey {
            switch self {
            case .overview: .sidebarOverview
            case .components: .sidebarComponents
            case .integrations: .sidebarIntegrations
            case .updates: .sidebarUpdates
            case .logs: .sidebarLogs
            case .settings: .sidebarSettings
            }
        }

        var systemImage: String {
            switch self {
            case .overview: "gauge.with.dots.needle.50percent"
            case .components: "square.stack.3d.up"
            case .integrations: "link"
            case .updates: "arrow.triangle.2.circlepath"
            case .logs: "text.alignleft"
            case .settings: "gearshape"
            }
        }
    }

    struct Notice: Identifiable, Equatable {
        enum Kind: Equatable { case success, error, info }
        let id = UUID()
        var kind: Kind
        var text: String
    }

    let localization = Localization()

    private(set) var state: CatalogState
    private(set) var manifestURL: URL?
    var settingsDraft: AppSettings = .defaults()
    /// Set by the scene so the menu-bar item can raise the main window through
    /// the same SwiftUI command the app menu uses.
    var openMainWindow: () -> Void = {}
    /// Login-item state as the system reports it, refreshed after every save
    /// so a change made in System Settings shows up here too.
    private(set) var loginItemState: LoginItemState = .notRegistered
    private(set) var loginItemError: String?
    /// Password input for the solver proxy. It never becomes part of
    /// `settingsDraft`; the runtime stores it in the Keychain.
    var proxyPasswordDraft = ""
    var clearProxyPassword = false
    /// Manually entered Jellyfin admin password. It never becomes part of
    /// `settingsDraft`; the runtime stores it in the Keychain, where the
    /// provisioning steps look for it.
    var jellyfinAdminPasswordDraft = ""
    private(set) var browserOptions: [BrowserOption] = []
    private(set) var settingsIssues: [SettingsIssue] = []
    private(set) var statuses: [ComponentID: ComponentStatus] = [:]
    private(set) var integrations: [IntegrationCheck] = []
    private(set) var busy: Set<ComponentID> = []
    private(set) var isStartingAll = false
    private(set) var isCheckingIntegrations = false
    private(set) var lastOutcomes: [ComponentID: ProvisioningOutcome] = [:]
    /// Why the last repair of a link did not help, keyed by link id. Without it
    /// a failed repair looked exactly like a no-op: the row re-checked and
    /// repeated the original symptom while the engine's reason was dropped.
    private(set) var repairNotes: [String: ProvisioningOutcome] = [:]

    var sidebarSelection: SidebarItem = .overview
    var notice: Notice?

    // Onboarding
    private(set) var onboarding = OnboardingState()
    var onboardingStep: OnboardingStep = .welcome
    var onboardingDraft = OnboardingDraft()
    private(set) var onboardingBusy = false
    var showOnboarding = false

    // Logs
    var logComponent: ComponentID?
    var logSearch = ""
    var logLevels: Set<LogLevel> = Set(LogLevel.allCases)
    var logFollow = false
    private(set) var logEntries: [LogEntry] = []
    private(set) var logsLoading = false

    // Updates
    private(set) var appUpdate: AppUpdate?
    private(set) var updatePlan: UpdatePlan?
    private(set) var updateJournal: [UpdateJournalEntry] = []
    private(set) var backups: [BackupRecord] = []
    private(set) var checkingUpdates = false
    private(set) var updatingComponents: Set<String> = []
    private(set) var updateError: String?

    // Manual solver
    var showManualChallenge = false
    var manualChallengeURL = ""

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var updateTask: Task<Void, Never>?
    @ObservationIgnored private var logTask: Task<Void, Never>?
    @ObservationIgnored private var follower: LogFollower?
    @ObservationIgnored private var followedComponent: ComponentID?
    @ObservationIgnored private var configured = false

    init(bundle: Bundle = .main) {
        let url = bundle.url(forResource: "components.lock", withExtension: "json")
        manifestURL = url
        state = Self.loadCatalog(from: url, localization: localization)
    }

    var catalog: ComponentCatalog? {
        if case .loaded(let catalog) = state { return catalog }
        return nil
    }

    var components: [ComponentManifest] {
        catalog?.components ?? []
    }

    var runtime: ApplicationRuntime { ApplicationRuntime.shared }

    var hasJellyfinAdminPassword: Bool {
        runtime.webCredential(for: ComponentID("jellyfin")) != nil
    }

    var hasSolverProxyPassword: Bool {
        runtime.hasSolverProxyPassword
    }

    var runningCount: Int {
        statuses.values.filter { $0.state.isRunning }.count
    }

    var brokenIntegrations: Int {
        integrations.filter { $0.state.isBroken }.count
    }

    var isUpdateFeedConfigured: Bool {
        let environment = ProcessInfo.processInfo.environment
        let plist = Bundle.main.object(forInfoDictionaryKey: "MSAppcastURL") as? String
        return (environment["MEDIASTACK_APPCAST_URL"].map { !$0.isEmpty } ?? false)
            || (plist.map { !$0.isEmpty } ?? false)
    }

    var canUseSparkleUpdater: Bool { AppUpdater.shared.isAvailable }

    /// Opens Sparkle's standard updater UI, which asks for confirmation before
    /// downloading and installing the application update.
    func checkForAppUpdateWithSparkle() {
        AppUpdater.shared.checkForUpdates()
    }

    var isComponentFeedConfigured: Bool {
        let environment = ProcessInfo.processInfo.environment
        let plist = Bundle.main.object(forInfoDictionaryKey: "MSCOMPONENTS_FEED_URL") as? String
        return (environment["MEDIASTACK_COMPONENTS_FEED_URL"].map { !$0.isEmpty } ?? false)
            || (plist.map { !$0.isEmpty } ?? false)
    }

    func reloadCatalog() {
        state = Self.loadCatalog(from: manifestURL, localization: localization)
        configured = false
        configure()
    }

    /// Loads settings, prepares the runtime and starts polling statuses. Safe to
    /// call from `.task` on every view appearance.
    func configure() {
        guard !configured, let catalog else {
            if case .failed = state {
                configured = true
            }
            return
        }
        guard runtime.configure(catalog: catalog) else {
            configured = true
            return
        }
        configured = true
        settingsDraft = runtime.settings
        applyLogLevelFilter(runtime.settings.logging.level)
        refreshBrowserOptions()
        refreshSettingsIssues()
        if let store = runtime.onboardingStore() {
            onboarding = (try? store.load()) ?? OnboardingState()
        }
        onboardingStep = onboarding.currentStep
        onboardingDraft = OnboardingDraft(
            mediaDirectories: settingsDraft.mediaDirectories,
            downloadDirectory: settingsDraft.downloadDirectory
        )
        if onboardingDraft.downloadDirectory.isEmpty {
            let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)
                .first ?? FileManager.default.homeDirectoryForCurrentUser
            onboardingDraft.downloadDirectory = downloads
                .appendingPathComponent("MediaStack", isDirectory: true).path
        }
        showOnboarding = !onboarding.isCompleted
        refreshLoginItemState()
        wireMenuBarController()
        updateJournal = runtime.updateJournalEntries()
        backups = (try? runtime.listBackups()) ?? []
        startPolling()
        startUpdateScheduling()
        Task {
            await refreshStatuses()
            if runtime.settings.startsComponentsOnLaunch(
                onboardingCompleted: onboarding.isCompleted
            ) {
                await startAllIfNeeded()
            }
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshStatuses()
                try? await Task.sleep(for: .milliseconds(1500))
            }
        }
    }

    /// Checks for updates shortly after launch and then every six hours.
    /// App updates are only announced; component updates listed in
    /// `autoUpdateComponents` are applied with the usual backup, health check
    /// and rollback flow.
    private func startUpdateScheduling() {
        updateTask?.cancel()
        updateTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await self.runScheduledUpdatePass(announce: true)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(6 * 60 * 60))
                guard !Task.isCancelled else { return }
                await self.runScheduledUpdatePass(announce: false)
            }
        }
    }

    private func runScheduledUpdatePass(announce: Bool) async {
        // Do not compete with the first-run provisioning sequence.
        guard onboarding.isCompleted, settingsDraft.updates.checkAutomatically else { return }
        await checkUpdates(announce: announce)
        await applyAutomaticUpdates(announce: announce)
    }

    private func applyAutomaticUpdates(announce: Bool) async {
        let configured = Set(settingsDraft.updates.autoUpdateComponents)
        guard !configured.isEmpty, let plan = updatePlan else { return }
        let candidates = plan.updates.filter { configured.contains($0.id) }
        guard !candidates.isEmpty else { return }
        var applied: [String] = []
        var failed: [String] = []
        for update in candidates {
            let entry = await performInstall(update, announce: false)
            switch entry?.result {
            case .success: applied.append(update.id)
            case .rolledBack, .failed, .skipped: failed.append(update.id)
            case nil: failed.append(update.id)
            }
        }
        guard announce else { return }
        if !applied.isEmpty {
            notice = Notice(
                kind: .success,
                text: localization.format(.updatesAutoApplied, applied.joined(separator: ", "))
            )
        }
        if !failed.isEmpty {
            notice = Notice(
                kind: .error,
                text: localization.format(.updatesAutoFailed, failed.joined(separator: ", "))
            )
        }
    }

    func refreshStatuses() async {
        // SwiftUI can reset the activation policy at any time; the status
        // refresh doubles as a heartbeat that puts menu-bar mode back.
        runtime.enforceInterfaceMode()
        let updated = await runtime.allStatuses()
        statuses = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
        runtime.menuBarController.refresh(menuBarStatus)
    }

    /// Snapshot for the menu-bar indicator: running out of the full component
    /// list, with crashed/unavailable ones separated so they read red.
    private var menuBarStatus: MenuBarStatus {
        let states = statuses.values.map(\.state)
        let transitional = states.contains { $0 == .starting || $0 == .stopping }
        return MenuBarStatus(
            running: states.filter { $0.isRunning }.count,
            total: components.count,
            problems: states.filter { $0 == .crashed || $0 == .unavailable }.count,
            busy: isStartingAll || transitional
        )
    }

    func status(for id: ComponentID) -> ComponentStatus {
        statuses[id] ?? ComponentStatus(
            id: id,
            state: .stopped,
            port: components.first { $0.id == id.rawValue }?.defaultPort,
            version: runtime.version(for: id)
        )
    }

    func manifest(for id: ComponentID) -> ComponentManifest? {
        components.first { $0.componentID == id }
    }

    func stateKey(_ state: ComponentState) -> L10nKey {
        switch state {
        case .disabled: .stateDisabled
        case .stopped: .stateStopped
        case .starting: .stateStarting
        case .running: .stateRunning
        case .stopping: .stateStopping
        case .crashed: .stateCrashed
        case .unavailable: .stateUnavailable
        }
    }

    // MARK: - Component actions

    func start(_ id: ComponentID) async {
        guard !busy.contains(id) else { return }
        busy.insert(id)
        defer { busy.remove(id) }
        do {
            try await runtime.startComponent(id)
            noteRuntimeOutcome(for: id)
            await refreshStatuses()
        } catch {
            notice = Notice(kind: .error, text: error.localizedDescription)
        }
    }

    func stop(_ id: ComponentID) async {
        guard !busy.contains(id) else { return }
        busy.insert(id)
        defer { busy.remove(id) }
        do {
            try await runtime.stopComponent(id)
            await refreshStatuses()
        } catch {
            notice = Notice(kind: .error, text: error.localizedDescription)
        }
    }

    func restart(_ id: ComponentID) async {
        guard !busy.contains(id) else { return }
        busy.insert(id)
        defer { busy.remove(id) }
        do {
            try await runtime.restartComponent(id)
            noteRuntimeOutcome(for: id)
            await refreshStatuses()
        } catch {
            notice = Notice(kind: .error, text: error.localizedDescription)
        }
    }

    /// Surfaces the provisioning result the runtime produced while starting or
    /// restarting one component (pending steps converge on start), so the
    /// Components tab shows what actually happened to it.
    private func noteRuntimeOutcome(for id: ComponentID) {
        guard let outcome = runtime.lastOutcomes[id] else { return }
        lastOutcomes[id] = outcome
    }

    /// Irreversible: deletes the component's data after the view has asked for
    /// explicit confirmation. The runtime re-checks that it is stopped.
    func resetData(_ id: ComponentID) async {
        guard !busy.contains(id) else { return }
        busy.insert(id)
        defer { busy.remove(id) }
        do {
            try await runtime.resetComponentData(id)
            // The old provisioning outcome no longer describes the component:
            // it is unconfigured again and the next start will set it up.
            lastOutcomes.removeValue(forKey: id)
            await refreshStatuses()
            notice = Notice(kind: .success, text: localization[.componentsResetDone])
        } catch {
            notice = Notice(kind: .error, text: error.localizedDescription)
        }
    }

    func startAll() async {
        guard !isStartingAll else { return }
        isStartingAll = true
        defer { isStartingAll = false }
        do {
            lastOutcomes = try await runtime.startAllAndProvision()
        } catch {
            // A component that did not come back must surface as an error
            // notice: «all good» would describe a state the system is not in.
            notice = Notice(kind: .error, text: error.localizedDescription)
            await refreshStatuses()
            return
        }
        await refreshStatuses()
        let failures = lastOutcomes.filter {
            if case .failed = $0.value { return true }
            return false
        }
        if failures.isEmpty {
            notice = Notice(kind: .success, text: localization[.overviewAllGood])
        } else {
            let names = failures.keys.map(\.rawValue).sorted().joined(separator: ", ")
            notice = Notice(kind: .error, text: "\(localization[.overviewNeedsAttention]): \(names)")
        }
    }

    func stopAll() async {
        isStartingAll = true
        defer { isStartingAll = false }
        await runtime.stopAll()
        await refreshStatuses()
    }

    private func startAllIfNeeded() async {
        guard !isStartingAll else { return }
        isStartingAll = true
        defer { isStartingAll = false }
        do {
            lastOutcomes = try await runtime.startAllAndProvision()
        } catch {
            notice = Notice(kind: .error, text: error.localizedDescription)
        }
        await refreshStatuses()
    }

    func openWeb(_ id: ComponentID) async {
        guard let url = runtime.webURL(for: id) else { return }
        let result = await BrowserLauncher.open(
            url,
            bundleIdentifier: settingsDraft.browser.bundleIdentifier
        )
        if result.usedFallback {
            notice = Notice(
                kind: .error,
                text: localization[.settingsBrowserMissing]
            )
        }
    }

    func refreshBrowserOptions() {
        browserOptions = BrowserCatalog.installed()
    }

    var selectedBrowserMissing: Bool {
        guard let selected = settingsDraft.browser.bundleIdentifier,
              !selected.isEmpty else {
            return false
        }
        return !browserOptions.contains { $0.bundleIdentifier == selected }
    }

    func openSettings() {
        sidebarSelection = .settings
    }

    func exportDiagnostics() async {
        do {
            let url = try runtime.exportDiagnostics()
            NSWorkspace.shared.activateFileViewerSelecting([url])
            notice = Notice(kind: .success, text: url.lastPathComponent)
        } catch {
            notice = Notice(kind: .error, text: error.localizedDescription)
        }
    }

    // MARK: - Settings

    func refreshSettingsIssues() {
        guard let catalog else { return }
        settingsIssues = settingsDraft.validate(against: catalog)
    }

    /// Re-reads the login item from the system. The stored intent alone would
    /// keep showing "on" after the user turned the item off in System Settings.
    func refreshLoginItemState() {
        loginItemState = runtime.loginItemState
        loginItemError = runtime.loginItemError
    }

    func openLoginItemSystemSettings() {
        runtime.openLoginItemSystemSettings()
    }

    /// Connects the menu-bar item to the same intents the window uses, so a
    /// server started from the tray behaves exactly like one started from the
    /// UI. The running-state indicator follows every status refresh.
    private func wireMenuBarController() {
        let bar = runtime.menuBarController
        bar.onOpenWindow = { [weak self] in
            self?.openMainWindow()
        }
        bar.onStartAll = { [weak self] in
            guard let self else { return }
            Task { await self.startAll() }
        }
        bar.onStopAll = { [weak self] in
            guard let self else { return }
            Task { await self.stopAll() }
        }
        bar.stateProvider = { [weak self] in
            self?.menuBarStatus ?? .empty
        }
        bar.refresh(menuBarStatus)
    }

    func portIssue(for component: String) -> String? {
        settingsIssues.first { $0.field == "ports.\(component)" }?.message
    }

    func applySettings() async {
        refreshSettingsIssues()
        guard settingsIssues.isEmpty else {
            notice = Notice(
                kind: .error,
                text: settingsIssues.map(\.description).joined(separator: "; ")
            )
            return
        }
        do {
            try settingsDraft.validatePaths()
            let previousLevel = runtime.settings.logging.level
            let enteredAdminPassword = jellyfinAdminPasswordDraft
            try await runtime.apply(
                settings: settingsDraft,
                proxyPassword: proxyPasswordDraft.isEmpty ? nil : proxyPasswordDraft,
                clearProxyPassword: clearProxyPassword,
                jellyfinAdminPassword: enteredAdminPassword.isEmpty
                    ? nil
                    : enteredAdminPassword
            )
            settingsDraft = runtime.settings
            proxyPasswordDraft = ""
            clearProxyPassword = false
            jellyfinAdminPasswordDraft = ""
            // The intent reached the system during apply; show what the system
            // actually did with it, including a refusal.
            refreshLoginItemState()
            if runtime.settings.logging.level != previousLevel {
                applyLogLevelFilter(runtime.settings.logging.level)
            }
            refreshSettingsIssues()
            notice = Notice(kind: .success, text: localization[.actionSave])
            await refreshStatuses()
            if !enteredAdminPassword.isEmpty {
                // The password only helps once the API key follows it, so repair
                // Jellyfin right away instead of leaving a link that just became
                // repairable broken until the user notices the Repair button.
                await repairJellyfinAfterPassword()
            }
        } catch let error as SolverProxyError {
            // The runtime rolled the proxy back, so show the applied values.
            settingsDraft = runtime.settings
            proxyPasswordDraft = ""
            clearProxyPassword = false
            refreshSettingsIssues()
            notice = Notice(kind: .error, text: error.localizedDescription)
        } catch {
            notice = Notice(kind: .error, text: error.localizedDescription)
        }
    }

    func chooseDirectory(current: String, completion: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = current.isEmpty
            ? nil
            : URL(fileURLWithPath: current, isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url {
            completion(url.path)
        }
    }

    // MARK: - Onboarding

    func advanceOnboarding() async {
        switch onboardingStep {
        case .compatibility:
            let report = CompatibilityChecker.check()
            guard report.isSupported else {
                notice = Notice(
                    kind: .error,
                    text: report.issues.joined(separator: " ")
                )
                return
            }
        case .directories:
            break
        case .ports:
            var candidate = onboardingDraft.applying(to: settingsDraft)
            if candidate.downloadDirectory.isEmpty {
                candidate.downloadDirectory = onboardingDraft.downloadDirectory
            }
            guard let catalog else { return }
            let issues = candidate.validate(against: catalog)
            if !issues.isEmpty {
                notice = Notice(
                    kind: .error,
                    text: issues.map(\.description).joined(separator: "; ")
                )
                return
            }
        case .start:
            onboardingBusy = true
            defer { onboardingBusy = false }
            settingsDraft = onboardingDraft.applying(to: settingsDraft)
            do {
                try settingsDraft.validatePaths()
                try await runtime.apply(settings: settingsDraft)
                settingsDraft = runtime.settings
                await startAll()
            } catch {
                notice = Notice(kind: .error, text: error.localizedDescription)
                return
            }
        case .welcome, .done:
            break
        }

        if let store = runtime.onboardingStore() {
            onboarding = (try? store.complete(onboardingStep)) ?? onboarding
        } else {
            onboarding.complete(onboardingStep)
        }
        if onboardingStep == .start {
            onboarding.complete(.done)
            if let store = runtime.onboardingStore() {
                _ = try? store.complete(.done)
            }
            showOnboarding = false
            return
        }
        onboardingStep = onboarding.currentStep
    }

    func skipOnboarding() async {
        onboardingBusy = true
        defer { onboardingBusy = false }
        if let store = runtime.onboardingStore() {
            for step in OnboardingStep.allCases {
                _ = try? store.complete(step)
            }
            onboarding = (try? store.load()) ?? onboarding
        }
        showOnboarding = false
    }

    // MARK: - Integrations

    func refreshIntegrations() async {
        guard !isCheckingIntegrations else { return }
        isCheckingIntegrations = true
        defer { isCheckingIntegrations = false }
        integrations = await runtime.integrationChecks()
    }

    func repairAllIntegrations() async {
        guard !isCheckingIntegrations else { return }
        isCheckingIntegrations = true
        defer { isCheckingIntegrations = false }
        let outcomes = await runtime.repairAllProvisioning()
        noteRepair(outcomes: outcomes, links: integrations.map(\.link))
        integrations = await runtime.integrationChecks()
        dropRepairNotesForHealthyLinks()
        await refreshStatuses()
    }

    func repair(_ check: IntegrationCheck) async {
        guard !isCheckingIntegrations else { return }
        isCheckingIntegrations = true
        defer { isCheckingIntegrations = false }
        let outcomes = await runtime.repair(links: [check.link])
        noteRepair(outcomes: outcomes, links: [check.link])
        integrations = await runtime.integrationChecks()
        dropRepairNotesForHealthyLinks()
        await refreshStatuses()
    }

    /// Keeps the engine's own verdict next to the link it belongs to.
    ///
    /// An empty outcome list means the provisioning engine is not available
    /// (the catalog failed to load), which the runtime otherwise reports by
    /// returning silently — the user would press Repair and see nothing.
    private func noteRepair(
        outcomes: [ComponentID: ProvisioningOutcome],
        links: [IntegrationLink]
    ) {
        if outcomes.isEmpty {
            for link in links {
                repairNotes[link.id] = .failed(
                    step: "repair",
                    message: localization[.repairUnavailable]
                )
            }
            return
        }
        for link in links {
            guard let outcome = outcomes[link.owner] else { continue }
            switch outcome {
            case .completed:
                repairNotes[link.id] = nil
            case .skipped, .failed:
                repairNotes[link.id] = outcome
            }
        }
    }

    private func dropRepairNotesForHealthyLinks() {
        for check in integrations where check.state == .ok {
            repairNotes[check.link.id] = nil
        }
    }

    /// Repairs every Jellyfin-owned link after a manually entered admin
    /// password was stored: that password is exactly what the missing API key
    /// needs, and the user should not have to discover the Repair button for a
    /// link that only just became repairable.
    private func repairJellyfinAfterPassword() async {
        let jellyfin = ComponentID("jellyfin")
        let links = IntegrationMap().links.filter { $0.owner == jellyfin }
        guard !links.isEmpty else { return }
        let outcomes = await runtime.repair(links: links)
        noteRepair(outcomes: outcomes, links: links)
        integrations = await runtime.integrationChecks()
        dropRepairNotesForHealthyLinks()
        await refreshStatuses()
    }

    // MARK: - Logs

    /// The configured level is the default filter of the built-in viewer.
    /// Records below the threshold stay on disk and can be revealed by the
    /// level chips.
    private func applyLogLevelFilter(_ level: LogLevel) {
        logLevels = LogLevel.visible(upTo: level)
        if logComponent != nil {
            loadLogs()
        }
    }

    func showLog(for id: ComponentID) {
        sidebarSelection = .logs
        logComponent = id
        logFollow = false
        loadLogs()
    }

    func loadLogs() {
        stopFollowing()
        guard let id = logComponent, let url = runtime.logURL(for: id) else {
            logEntries = []
            return
        }
        logsLoading = true
        let filter = LogFilter(levels: logLevels, query: logSearch)
        Task {
            let entries = await Task.detached(priority: .userInitiated) {
                (try? LogReader.read(
                    url: url,
                    component: id,
                    filter: filter,
                    maxLines: filter.query.isEmpty ? 5_000 : 20_000
                )) ?? []
            }.value
            guard self.logComponent == id else { return }
            logEntries = entries
            logsLoading = false
            if logFollow { startFollowing() }
        }
    }

    func startFollowing() {
        guard let id = logComponent, let url = runtime.logURL(for: id) else { return }
        stopFollowing()
        logFollow = true
        followedComponent = id
        let follower = LogFollower()
        self.follower = follower
        let filter = LogFilter(levels: logLevels, query: logSearch)
        logTask = Task {
            let stream = await follower.stream(url: url, component: id, filter: filter)
            for await entry in stream {
                guard followedComponent == id else { return }
                logEntries.append(entry)
                if logEntries.count > 5_000 { logEntries.removeFirst(logEntries.count - 5_000) }
            }
        }
    }

    func stopFollowing() {
        logTask?.cancel()
        logTask = nil
        if let follower {
            Task { await follower.stop() }
        }
        follower = nil
        followedComponent = nil
    }

    func toggleFollow() {
        logFollow.toggle()
        if logFollow {
            startFollowing()
        } else {
            stopFollowing()
        }
    }

    func toggleLevel(_ level: LogLevel) {
        if logLevels.contains(level) {
            logLevels.remove(level)
        } else {
            logLevels.insert(level)
        }
        loadLogs()
    }

    // MARK: - Updates and backups

    func checkUpdates(announce: Bool = false) async {
        guard !checkingUpdates else { return }
        checkingUpdates = true
        updateError = nil
        defer { checkingUpdates = false }

        if isUpdateFeedConfigured {
            do {
                appUpdate = try await runtime.checkForAppUpdate(
                    channel: settingsDraft.updates.channel
                )
            } catch {
                updateError = error.localizedDescription
            }
        }
        if isComponentFeedConfigured {
            do {
                updatePlan = try await runtime.checkComponentUpdates(
                    channel: settingsDraft.updates.channel
                )
            } catch {
                if updateError == nil { updateError = error.localizedDescription }
            }
        }
        updateJournal = runtime.updateJournalEntries()

        guard announce else { return }
        if let update = appUpdate {
            notice = Notice(
                kind: .info,
                text: localization.format(.updatesNoticeApp, update.item.displayVersion)
            )
        } else if let plan = updatePlan, !plan.updates.isEmpty {
            let ids = plan.updates.map(\.id).joined(separator: ", ")
            notice = Notice(
                kind: .info,
                text: localization.format(.updatesNoticeAvailable, ids)
            )
        }
    }

    func install(_ planned: PlannedUpdate) async {
        _ = await performInstall(planned, announce: true)
    }

    @discardableResult
    private func performInstall(
        _ planned: PlannedUpdate,
        announce: Bool
    ) async -> UpdateJournalEntry? {
        guard !updatingComponents.contains(planned.id),
              let journal = runtime.updateJournal() else { return nil }
        updatingComponents.insert(planned.id)
        defer { updatingComponents.remove(planned.id) }
        let coordinator = UpdateCoordinator(
            operations: RuntimeUpdateOperations(runtime: runtime),
            journal: journal
        )
        let entry = await coordinator.apply(planned)
        updateJournal = runtime.updateJournalEntries()
        await refreshStatuses()
        if announce {
            switch entry.result {
            case .success:
                notice = Notice(kind: .success, text: entry.message ?? planned.id)
            case .rolledBack:
                notice = Notice(kind: .error, text: entry.message ?? planned.id)
            case .failed, .skipped:
                notice = Notice(kind: .error, text: entry.message ?? planned.id)
            }
        }
        if isComponentFeedConfigured {
            updatePlan = try? await runtime.checkComponentUpdates(
                channel: settingsDraft.updates.channel
            )
        }
        return entry
    }

    func createBackup() async {
        do {
            _ = try runtime.createBackup(ids: components.map(\.componentID))
            try? runtime.pruneBackups()
            backups = try runtime.listBackups()
            notice = Notice(kind: .success, text: localization[.updatesBackupNow])
        } catch {
            notice = Notice(kind: .error, text: error.localizedDescription)
        }
    }

    func restore(_ record: BackupRecord) async {
        do {
            try runtime.restoreBackup(record)
            notice = Notice(kind: .success, text: localization[.actionRestore])
            await refreshStatuses()
        } catch {
            notice = Notice(kind: .error, text: error.localizedDescription)
        }
    }

    func refreshBackups() {
        backups = (try? runtime.listBackups()) ?? []
    }

    // MARK: - Manual challenge

    func submitManualChallenge(_ result: ManualChallengeResult) async {
        guard let port = runtime.port(for: ComponentID("solver")) else {
            notice = Notice(kind: .error, text: localization[.solverMissing])
            return
        }
        do {
            let client = try SolverClient(port: port)
            try await client.submitManualChallenge(result)
            showManualChallenge = false
            notice = Notice(
                kind: .success,
                text: localization.format(.manualCookieCount, result.cookies.count)
            )
        } catch {
            notice = Notice(kind: .error, text: error.localizedDescription)
        }
    }

    // MARK: - Catalog loading

    private static func loadCatalog(from url: URL?, localization: Localization) -> CatalogState {
        guard let url else {
            return .failed(
                CatalogIssueList(issues: [
                    CatalogIssue(message: localization[.catalogMissingFile])
                ])
            )
        }
        do {
            return .loaded(try ComponentCatalog.load(from: url))
        } catch let error as CatalogValidationError {
            return .failed(CatalogIssueList(issues: error.issues))
        } catch {
            return .failed(
                CatalogIssueList(issues: [
                    CatalogIssue(message: localization.format(.catalogLoadFailed, error.localizedDescription))
                ])
            )
        }
    }
}

/// Small wrapper so the failure case is easy to pattern-match and display.
struct CatalogIssueList: Sendable, Equatable {
    let issues: [CatalogIssue]

    var summary: String {
        issues.map(\.description).joined(separator: "\n")
    }
}
