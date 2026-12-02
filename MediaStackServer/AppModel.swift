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

        var id: String { rawValue }

        var key: L10nKey {
            switch self {
            case .overview: .sidebarOverview
            case .components: .sidebarComponents
            case .integrations: .sidebarIntegrations
            case .updates: .sidebarUpdates
            case .logs: .sidebarLogs
            }
        }

        var systemImage: String {
            switch self {
            case .overview: "gauge.with.dots.needle.50percent"
            case .components: "square.stack.3d.up"
            case .integrations: "link"
            case .updates: "arrow.triangle.2.circlepath"
            case .logs: "text.alignleft"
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
    private(set) var settingsIssues: [SettingsIssue] = []
    private(set) var statuses: [ComponentID: ComponentStatus] = [:]
    private(set) var integrations: [IntegrationCheck] = []
    private(set) var busy: Set<ComponentID> = []
    private(set) var isStartingAll = false
    private(set) var isCheckingIntegrations = false
    private(set) var lastOutcomes: [ComponentID: ProvisioningOutcome] = [:]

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
    @ObservationIgnored private var logTask: Task<Void, Never>?
    @ObservationIgnored private var follower: LogFollower?
    @ObservationIgnored private var followedComponent: ComponentID?
    @ObservationIgnored private var configured = false

    init(bundle: Bundle = .main) {
        let url = bundle.url(forResource: "components.lock", withExtension: "json")
        manifestURL = url
        state = Self.loadCatalog(from: url)
    }

    var catalog: ComponentCatalog? {
        if case .loaded(let catalog) = state { return catalog }
        return nil
    }

    var components: [ComponentManifest] {
        catalog?.components ?? []
    }

    var runtime: ApplicationRuntime { ApplicationRuntime.shared }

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

    func reloadCatalog() {
        state = Self.loadCatalog(from: manifestURL)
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
        updateJournal = runtime.updateJournalEntries()
        backups = (try? runtime.listBackups()) ?? []
        startPolling()
        Task {
            await refreshStatuses()
            if !onboarding.isCompleted {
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

    func refreshStatuses() async {
        let updated = await runtime.allStatuses()
        statuses = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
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
            await refreshStatuses()
        } catch {
            notice = Notice(kind: .error, text: error.localizedDescription)
        }
    }

    func startAll() async {
        guard !isStartingAll else { return }
        isStartingAll = true
        defer { isStartingAll = false }
        lastOutcomes = await runtime.startAllAndProvision()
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
        lastOutcomes = await runtime.startAllAndProvision()
        await refreshStatuses()
    }

    func openWeb(_ id: ComponentID) {
        guard let url = runtime.webURL(for: id) else { return }
        NSWorkspace.shared.open(url)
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
            try await runtime.apply(settings: settingsDraft)
            settingsDraft = runtime.settings
            refreshSettingsIssues()
            notice = Notice(kind: .success, text: localization[.actionSave])
            await refreshStatuses()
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
        _ = await runtime.repairAllProvisioning()
        integrations = await runtime.integrationChecks()
        await refreshStatuses()
    }

    func repair(_ check: IntegrationCheck) async {
        guard !isCheckingIntegrations else { return }
        isCheckingIntegrations = true
        defer { isCheckingIntegrations = false }
        _ = await runtime.repair(links: [check.link])
        integrations = await runtime.integrationChecks()
        await refreshStatuses()
    }

    // MARK: - Logs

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

    func checkUpdates() async {
        guard !checkingUpdates else { return }
        checkingUpdates = true
        updateError = nil
        defer { checkingUpdates = false }

        do {
            appUpdate = try await runtime.checkForAppUpdate(
                channel: settingsDraft.updates.channel
            )
        } catch {
            updateError = error.localizedDescription
        }
        do {
            updatePlan = try await runtime.checkComponentUpdates(
                channel: settingsDraft.updates.channel
            )
        } catch {
            if updateError == nil { updateError = error.localizedDescription }
        }
        updateJournal = runtime.updateJournalEntries()
    }

    func install(_ planned: PlannedUpdate) async {
        guard !updatingComponents.contains(planned.id),
              let journal = runtime.updateJournal() else { return }
        updatingComponents.insert(planned.id)
        defer { updatingComponents.remove(planned.id) }
        let coordinator = UpdateCoordinator(
            operations: RuntimeUpdateOperations(runtime: runtime),
            journal: journal
        )
        let entry = await coordinator.apply(planned)
        updateJournal = runtime.updateJournalEntries()
        await refreshStatuses()
        switch entry.result {
        case .success:
            notice = Notice(kind: .success, text: entry.message ?? planned.id)
        case .rolledBack:
            notice = Notice(kind: .error, text: entry.message ?? planned.id)
        case .failed, .skipped:
            notice = Notice(kind: .error, text: entry.message ?? planned.id)
        }
        updatePlan = try? await runtime.checkComponentUpdates(
            channel: settingsDraft.updates.channel
        )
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
            notice = Notice(kind: .error, text: "Solver is missing")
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

    private static func loadCatalog(from url: URL?) -> CatalogState {
        guard let url else {
            return .failed(
                CatalogIssueList(issues: [
                    CatalogIssue(message: "В бандле отсутствует components.lock.json")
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
                    CatalogIssue(message: "Не удалось загрузить каталог: \(error)")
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
