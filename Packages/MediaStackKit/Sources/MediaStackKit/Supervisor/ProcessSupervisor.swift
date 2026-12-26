import Foundation

struct RestartPolicy: Sendable {
    var maxAttempts: Int = 3
    var initialDelaySeconds: Double = 3
    var multiplier: Double = 2

    func delaySeconds(forAttempt attempt: Int) -> Double {
        let exponent = max(0, attempt - 1)
        return initialDelaySeconds * pow(multiplier, Double(exponent))
    }
}

struct SupervisorConfiguration: Sendable {
    var catalog: ComponentCatalog
    var layout: DataLayout
    var executables: [ComponentID: URL]
    var ports: [ComponentID: Int]
    var environment: [String: String]
    /// Переопределения окружения для конкретных компонентов. Используются для
    /// значений, которые не должны утекать в другие процессы, например учётных
    /// данных прокси солвера.
    var componentEnvironment: [ComponentID: [String: String]]
    var autoStart: [ComponentID: Bool]
    var autoRestart: [ComponentID: Bool]
    var restartPolicy: RestartPolicy
    var stopTimeout: Duration
    /// Сколько `start` ждёт освобождения порта, оставшегося от только что
    /// остановленного процесса, прежде чем сообщить о конфликте.
    var portReleaseTimeout: Duration
    var healthChecker: HealthChecker
    var logRotator: LogRotator
    /// Необязательный watchdog shim. Тесты и командные пробы работают без него.
    var shimURL: URL?
    /// Расположение дополнительных инструментов, доступных из аргументов
    /// манифеста как `{ffmpeg}`.
    var toolPaths: [String: String]
    /// Пишет или обновляет конфигурацию на диске перед запуском процесса.
    var prepare: (@Sendable (ComponentID, Int) throws -> Void)?

    init(
        catalog: ComponentCatalog,
        layout: DataLayout,
        executables: [ComponentID: URL],
        ports: [ComponentID: Int],
        environment: [String: String] = [:],
        componentEnvironment: [ComponentID: [String: String]] = [:],
        autoStart: [ComponentID: Bool] = [:],
        autoRestart: [ComponentID: Bool] = [:],
        restartPolicy: RestartPolicy = RestartPolicy(),
        stopTimeout: Duration = .seconds(10),
        portReleaseTimeout: Duration = .seconds(8),
        healthChecker: HealthChecker = HealthChecker(),
        logRotator: LogRotator = LogRotator(),
        shimURL: URL? = nil,
        toolPaths: [String: String] = [:],
        prepare: (@Sendable (ComponentID, Int) throws -> Void)? = nil
    ) {
        self.catalog = catalog
        self.layout = layout
        self.executables = executables
        self.ports = ports
        self.environment = environment
        self.componentEnvironment = componentEnvironment
        self.autoStart = autoStart
        self.autoRestart = autoRestart
        self.restartPolicy = restartPolicy
        self.stopTimeout = stopTimeout
        self.portReleaseTimeout = portReleaseTimeout
        self.healthChecker = healthChecker
        self.logRotator = logRotator
        self.shimURL = shimURL
        self.toolPaths = toolPaths
        self.prepare = prepare
    }
}

/// Единственный владелец всех запущенных серверных процессов.
///
/// Обязанности: запуск и остановка в порядке зависимостей, проверки
/// готовности, предварительная проверка портов, обнаружение падений,
/// ограниченный автоперезапуск и гарантированное завершение при выходе.
actor ProcessSupervisor {
    private let configuration: SupervisorConfiguration
    private var componentEnvironment: [ComponentID: [String: String]]
    private var processes: [ComponentID: SupervisedProcess] = [:]
    private var monitorTasks: [ComponentID: Task<Void, Never>] = [:]
    private var restartTasks: [ComponentID: Task<Void, Never>] = [:]
    private var restartAttempts: [ComponentID: Int] = [:]
    private var statuses: [ComponentID: ComponentStatus] = [:]
    private var desiredRunning: Set<ComponentID> = []
    private var pendingStarts: Set<ComponentID> = []
    private var observers: [UUID: @Sendable (ComponentStatus) -> Void] = [:]
    private var shuttingDown = false

    init(configuration: SupervisorConfiguration) {
        self.configuration = configuration
        self.componentEnvironment = configuration.componentEnvironment
        for manifest in configuration.catalog.components {
            let id = manifest.componentID
            let port = configuration.ports[id] ?? manifest.defaultPort
            statuses[id] = ComponentStatus(
                id: id,
                state: .stopped,
                port: port,
                version: manifest.version
            )
        }
    }

    // MARK: - Наблюдение

    func addObserver(
        _ observer: @escaping @Sendable (ComponentStatus) -> Void
    ) -> UUID {
        let token = UUID()
        observers[token] = observer
        return token
    }

    func removeObserver(_ token: UUID) {
        observers.removeValue(forKey: token)
    }

    /// Заменяет переопределения окружения одного компонента. Их подхватит
    /// следующий запуск; уже работающие процессы сохраняют своё окружение.
    func updateComponentEnvironment(
        _ environment: [String: String],
        for id: ComponentID
    ) {
        if environment.isEmpty {
            componentEnvironment.removeValue(forKey: id)
        } else {
            componentEnvironment[id] = environment
        }
    }

    func status(for id: ComponentID) -> ComponentStatus {
        statuses[id] ?? ComponentStatus(id: id)
    }

    func allStatuses() -> [ComponentStatus] {
        configuration.catalog.components.map { manifest in
            statuses[manifest.componentID]
                ?? ComponentStatus(
                    id: manifest.componentID,
                    port: configuration.ports[manifest.componentID]
                        ?? manifest.defaultPort,
                    version: manifest.version
                )
        }
    }

    func isAnyProcessRunning() -> Bool {
        !processes.isEmpty
    }

    // MARK: - Жизненный цикл

    func start(
        _ id: ComponentID,
        resetRestartAttempts: Bool = true
    ) async throws {
        guard let manifest = configuration.catalog.manifest(for: id) else {
            throw MediaStackError.componentNotFound(id.rawValue)
        }
        if statuses[id]?.state == .disabled {
            throw MediaStackError.componentUnavailable(
                component: id.rawValue,
                reason: MSLocalization.text("компонент отключён", "the component is disabled")
            )
        }
        if processes[id] != nil || pendingStarts.contains(id) {
            throw MediaStackError.alreadyRunning(id.rawValue)
        }

        for dependency in configuration.catalog.directDependencies(of: id) {
            guard statuses[dependency]?.state == .running else {
                throw MediaStackError.dependencyNotRunning(
                    component: id.rawValue,
                    dependency: dependency.rawValue
                )
            }
        }

        let port = configuration.ports[id] ?? manifest.defaultPort
        guard await Self.waitForPortRelease(
            port,
            timeout: configuration.portReleaseTimeout
        ) else {
            throw MediaStackError.portInUse(component: id.rawValue, port: port)
        }

        guard let executable = configuration.executables[id] else {
            throw MediaStackError.executableMissing(path: manifest.executable)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: executable.path,
            isDirectory: &isDirectory
        ), !isDirectory.boolValue else {
            throw MediaStackError.executableMissing(path: executable.path)
        }
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw MediaStackError.executableNotRunnable(path: executable.path)
        }

        pendingStarts.insert(id)
        defer { pendingStarts.remove(id) }

        do {
            try configuration.layout.createComponentDirectories(id)
            let logFile = configuration.layout.logFile(id)
            try configuration.logRotator.rotateIfNeeded(logFile)
            try configuration.prepare?(id, port)

            let spawnConfiguration = SpawnConfiguration(
                executableURL: executable,
                arguments: expand(arguments: manifest.arguments, id: id, port: port),
                environment: makeEnvironment(manifest: manifest, id: id, port: port),
                workingDirectory: executable.deletingLastPathComponent(),
                logFileURL: logFile,
                shimURL: configuration.shimURL
            )

            let spawned = try ProcessSpawner.spawn(spawnConfiguration)
            let process = SupervisedProcess(
                componentID: id,
                pid: spawned.pid,
                pgid: spawned.processGroupID,
                watchdogWriteFD: spawned.watchdogWriteFD
            )
            processes[id] = process
            update(id) {
                $0.state = .starting
                $0.port = port
                $0.pid = spawned.pid
                $0.error = nil
                $0.startedAt = nil
            }

            let ready = await waitForReady(
                manifest: manifest,
                port: port,
                executable: executable,
                process: process
            )
            guard ready else {
                await process.terminate(grace: configuration.stopTimeout)
                processes[id] = nil
                let reason = MSLocalization.text(
                    "Компонент не прошёл проверку готовности",
                    "The component did not pass its readiness check"
                )
                let tail = LogTail.read(at: logFile)
                update(id) {
                    $0.state = .crashed
                    $0.pid = nil
                    $0.error = tail.isEmpty
                        ? reason
                        : reason + "\n"
                            + MSLocalization.text(
                                "Последние строки журнала:",
                                "Last log lines:"
                            )
                            + "\n" + tail
                    $0.lastExitCode = process.terminationStatus
                }
                throw MediaStackError.healthCheckTimedOut(
                    component: id.rawValue,
                    seconds: manifest.health.timeoutSeconds
                )
            }

            desiredRunning.insert(id)
            if resetRestartAttempts {
                restartAttempts[id] = 0
            }
            update(id) {
                $0.state = .running
                $0.startedAt = Date()
                $0.error = nil
            }
            monitor(id: id, process: process)
        } catch let error as MediaStackError {
            if processes[id] == nil {
                update(id) {
                    $0.state = .crashed
                    $0.pid = nil
                    $0.error = error.localizedDescription
                }
            }
            throw error
        } catch {
            processes[id] = nil
            update(id) {
                $0.state = .crashed
                $0.pid = nil
                $0.error = error.localizedDescription
            }
            throw error
        }
    }

    func stop(_ id: ComponentID) async throws {
        guard configuration.catalog.contains(id) else {
            throw MediaStackError.componentNotFound(id.rawValue)
        }

        for dependent in configuration.catalog.transitiveDependents(of: id) {
            if processes[dependent] != nil {
                try? await stop(dependent)
            }
        }

        restartTasks[id]?.cancel()
        restartTasks[id] = nil
        desiredRunning.remove(id)

        guard let process = processes[id] else {
            update(id) {
                $0.state = .stopped
                $0.pid = nil
            }
            return
        }

        update(id) {
            $0.state = .stopping
            $0.error = nil
        }
        await process.terminate(grace: configuration.stopTimeout)
        processes[id] = nil
        update(id) {
            $0.state = .stopped
            $0.pid = nil
            $0.lastExitCode = process.terminationStatus
            $0.error = nil
        }
    }

    func restart(_ id: ComponentID) async throws {
        // `stop` также останавливает транзитивных зависимых от `id`.
        // Запоминаем, какие из них работали, чтобы перезапуск не оставил их
        // выключенными молча.
        let runningDependents = Set(
            configuration.catalog.transitiveDependents(of: id).filter {
                statuses[$0]?.state == .running
            }
        )
        try await stop(id)
        try await start(id)
        // Зависимый, который не поднялся снова, не должен потеряться:
        // вызывающий сообщит о неудачном перезапуске и назовёт, что осталось
        // остановленным, а остальные зависимые всё равно восстанавливаются.
        var notRestored: [String] = []
        for dependent in configuration.catalog.startOrder
        where runningDependents.contains(dependent) {
            guard statuses[dependent]?.state != .running else { continue }
            do {
                try await start(dependent)
            } catch {
                notRestored.append("\(dependent.rawValue): \(error.localizedDescription)")
            }
        }
        guard notRestored.isEmpty else {
            throw MediaStackError.dependentsNotRestored(
                component: id.rawValue,
                details: notRestored
            )
        }
    }

    /// Компонент, который только что остановили, может ещё мгновение держать
    /// свой сокет (дочерний процесс Bazarr переживает свой лаунчер), поэтому
    /// перед сообщением о конфликте даём порту короткую отсрочку.
    private static func waitForPortRelease(
        _ port: Int,
        timeout: Duration = .seconds(8)
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if PortChecker.isFree(port: port) { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return PortChecker.isFree(port: port)
    }

    func startAll() async {
        for id in configuration.catalog.startOrder {
            guard configuration.autoStart[id] ?? true else { continue }
            guard statuses[id]?.state != .running else { continue }
            do {
                try await start(id)
            } catch {
                // Причина уже есть в статусе; продолжаем с независимыми
                // компонентами.
            }
        }
    }

    func stopAll() async {
        for id in configuration.catalog.stopOrder where processes[id] != nil {
            try? await stop(id)
        }
    }

    /// Останавливает всё с общим дедлайном. То, что уцелело, получает SIGKILL.
    /// Возвращает компоненты, которые пришлось добивать принудительно, чтобы
    /// UI мог их показать.
    @discardableResult
    func shutdown(totalDeadline: Duration = .seconds(15)) async -> [ComponentID] {
        var forced: [ComponentID] = []
        shuttingDown = true
        for task in restartTasks.values { task.cancel() }
        restartTasks.removeAll()

        let deadline = ContinuousClock.now + totalDeadline
        for id in configuration.catalog.stopOrder {
            guard let process = processes[id] else { continue }
            desiredRunning.remove(id)
            update(id) { $0.state = .stopping }

            let remaining = deadline - ContinuousClock.now
            if remaining <= .zero {
                forced.append(id)
                process.signalGroup(SIGKILL)
                _ = await process.waitForExit(timeout: .seconds(2))
            } else {
                let grace = remaining < configuration.stopTimeout
                    ? remaining
                    : configuration.stopTimeout
                await process.terminate(grace: grace)
            }
            processes[id] = nil
            update(id) {
                $0.state = .stopped
                $0.pid = nil
                $0.lastExitCode = process.terminationStatus
                $0.error = nil
            }
        }

        for task in monitorTasks.values { task.cancel() }
        monitorTasks.removeAll()
        return forced
    }

    func markUnavailable(_ id: ComponentID, reason: String) {
        update(id) {
            $0.state = .unavailable
            $0.pid = nil
            $0.error = reason
        }
    }

    func markDisabled(_ id: ComponentID) {
        update(id) {
            $0.state = .disabled
            $0.pid = nil
            $0.error = nil
        }
    }

    // MARK: - Готовность

    private func waitForReady(
        manifest: ComponentManifest,
        port: Int,
        executable: URL,
        process: SupervisedProcess
    ) async -> Bool {
        let check = manifest.health
        let deadline = Date().addingTimeInterval(check.timeoutSeconds)
        while Date() < deadline {
            if !process.isRunning { return false }
            if await configuration.healthChecker.check(
                manifest: manifest,
                port: port,
                executableURL: executable
            ) {
                // Только HTTP-эндпоинт может отвечать за предыдущий экземпляр,
                // который всё ещё держит порт, пока новый процесс погибает на
                // нём («address already in use»); командная проверка вызывает
                // исполняемый файл заново. Даём новому процессу мгновение,
                // затем требуем оба: он жив и эндпоинт всё ещё отвечает —
                // устаревший экземпляр, завершившийся за отсрочку, ответить
                // уже не может, а новый обязан обслуживать запросы сам.
                guard check.kind == .http else { return true }
                try? await Task.sleep(for: Self.readinessGrace)
                if !process.isRunning { return false }
                if await configuration.healthChecker.check(
                    manifest: manifest,
                    port: port,
                    executableURL: executable
                ) {
                    return true
                }
            }
            try? await Task.sleep(for: .seconds(check.intervalSeconds))
        }
        return false
    }

    /// Сколько прошедшая HTTP-проверка готовности подтверждается на новом
    /// процессе, прежде чем запуск засчитается успешным.
    private static let readinessGrace: Duration = .seconds(1)

    // MARK: - Обработка выхода

    private func monitor(id: ComponentID, process: SupervisedProcess) {
        monitorTasks[id] = Task { [weak self] in
            let code = await process.waitForExit()
            await self?.handleExit(id: id, process: process, code: code)
        }
    }

    private func handleExit(
        id: ComponentID,
        process: SupervisedProcess,
        code: Int32
    ) async {
        guard processes[id] === process else { return }
        processes[id] = nil
        monitorTasks[id] = nil

        if shuttingDown || !desiredRunning.contains(id) {
            update(id) {
                $0.state = .stopped
                $0.pid = nil
                $0.lastExitCode = code
                $0.error = nil
            }
            return
        }

        desiredRunning.remove(id)
        update(id) {
            $0.state = .crashed
            $0.pid = nil
            $0.lastExitCode = code
            $0.error = MSLocalization.text(
                "Процесс завершился с кодом \(code)",
                "The process exited with code \(code)"
            )
        }

        guard configuration.autoRestart[id] ?? false else { return }
        scheduleRestart(id: id)
    }

    private func scheduleRestart(id: ComponentID) {
        let attempt = (restartAttempts[id] ?? 0) + 1
        restartAttempts[id] = attempt
        guard attempt <= configuration.restartPolicy.maxAttempts else {
            update(id) {
                $0.state = .crashed
                $0.error = MSLocalization.text(
                    "Автоперезапуск остановлен после "
                        + "\(configuration.restartPolicy.maxAttempts) попыток",
                    "Automatic restart stopped after "
                        + "\(configuration.restartPolicy.maxAttempts) attempts"
                )
            }
            return
        }

        let delay = configuration.restartPolicy.delaySeconds(forAttempt: attempt)
        restartTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.performRestart(id: id)
        }
    }

    private func performRestart(id: ComponentID) async {
        restartTasks[id] = nil
        guard !shuttingDown else { return }
        do {
            try await start(id, resetRestartAttempts: false)
        } catch {
            if (restartAttempts[id] ?? 0) <= configuration.restartPolicy.maxAttempts {
                scheduleRestart(id: id)
            }
        }
    }

    // MARK: - Вспомогательное

    private func update(
        _ id: ComponentID,
        _ mutate: (inout ComponentStatus) -> Void
    ) {
        var status = statuses[id] ?? ComponentStatus(id: id)
        mutate(&status)
        statuses[id] = status
        let snapshot = status
        for observer in observers.values {
            observer(snapshot)
        }
    }

    private func expand(
        arguments: [String],
        id: ComponentID,
        port: Int
    ) -> [String] {
        arguments.map { expand(template: $0, id: id, port: port) }
    }

    private func expand(template: String, id: ComponentID, port: Int) -> String {
        var result = template
            .replacingOccurrences(of: "{port}", with: String(port))
            .replacingOccurrences(of: "{component}", with: id.rawValue)
            .replacingOccurrences(
                of: "{configDir}",
                with: configuration.layout.configDirectory(id).path
            )
            .replacingOccurrences(
                of: "{dataDir}",
                with: configuration.layout.dataDirectory(id).path
            )
            .replacingOccurrences(
                of: "{cacheDir}",
                with: configuration.layout.cacheDirectory(id).path
            )
            .replacingOccurrences(
                of: "{logDir}",
                with: configuration.layout.logs.path
            )
        for (name, path) in configuration.toolPaths {
            result = result.replacingOccurrences(of: "{\(name)}", with: path)
        }
        return result
    }

    private func makeEnvironment(
        manifest: ComponentManifest,
        id: ComponentID,
        port: Int
    ) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
        environment["LANG"] = "en_US.UTF-8"
        environment["MEDIASTACK_COMPONENT"] = id.rawValue
        environment["MEDIASTACK_PORT"] = String(port)
        environment["MEDIASTACK_CONFIG_DIR"] = configuration
            .layout.configDirectory(id).path
        environment["MEDIASTACK_DATA_DIR"] = configuration
            .layout.dataDirectory(id).path
        environment["MEDIASTACK_CACHE_DIR"] = configuration
            .layout.cacheDirectory(id).path
        environment["DOTNET_BUNDLE_EXTRACT_BASE_DIR"] = configuration
            .layout.cacheDirectory(id).appendingPathComponent("dotnet").path
        environment["XDG_CACHE_HOME"] = configuration.layout.cacheDirectory(id).path

        for (key, value) in manifest.environment {
            environment[key] = expand(template: value, id: id, port: port)
        }
        for (key, value) in configuration.environment {
            environment[key] = expand(template: value, id: id, port: port)
        }
        for (key, value) in componentEnvironment[id] ?? [:] {
            environment[key] = expand(template: value, id: id, port: port)
        }
        return environment
    }
}
