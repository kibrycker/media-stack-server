import Darwin
import Foundation
import XCTest
@testable import MediaStackKit

final class SupervisorTests: XCTestCase {
    private var root: URL!
    private var supervisors: [ProcessSupervisor] = []

    override func setUpWithError() throws {
        root = try TestSupport.makeTemporaryDirectory()
    }

    override func tearDown() async throws {
        for supervisor in supervisors {
            await supervisor.shutdown(totalDeadline: .seconds(3))
        }
        supervisors.removeAll()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Запуск

    func testSpawnUsesOwnProcessGroupAndRedirectsOutput() async throws {
        let script = try makeScript(
            name: "fake-server",
            content: """
            #!/bin/sh
            case "$1" in
              --version) echo "test-1.0.0"; exit 0 ;;
            esac
            echo "server started"
            sleep 30
            """
        )
        let port = TestSupport.freePort()
        let manifest = TestSupport.makeManifest(
            id: "fake",
            port: port,
            health: HealthCheck(
                kind: .command,
                timeoutSeconds: 3,
                intervalSeconds: 0.1,
                arguments: ["--version"],
                expectedOutputPrefix: "test-1.0.0"
            )
        )
        let supervisor = try makeSupervisor(
            manifests: [manifest],
            executables: ["fake": script],
            ports: ["fake": port]
        )

        try await supervisor.start(ComponentID("fake"))

        let status = await supervisor.status(for: ComponentID("fake"))
        XCTAssertEqual(status.state, .running)
        let pid = try XCTUnwrap(status.pid)
        XCTAssertEqual(getpgid(pid), pid, "child must lead its own process group")
        XCTAssertTrue(TestSupport.pidExists(pid))

        let logFile = TestSupport.makeLayout(root: root).logFile(ComponentID("fake"))
        let logged = await TestSupport.waitUntil {
            (try? String(contentsOf: logFile, encoding: .utf8))?
                .contains("server started") == true
        }
        XCTAssertTrue(logged, "stdout must be redirected to the component log")

        try await supervisor.stop(ComponentID("fake"))
        let stopped = await supervisor.status(for: ComponentID("fake"))
        XCTAssertEqual(stopped.state, .stopped)
        let gone = await TestSupport.waitUntil {
            !TestSupport.pidExists(pid)
        }
        XCTAssertTrue(gone)
    }

    func testStartTwiceIsRejected() async throws {
        let script = try makeScript(name: "fake-server", content: sleepScript)
        let port = TestSupport.freePort()
        let supervisor = try makeSupervisor(
            manifests: [TestSupport.makeManifest(id: "fake", port: port, health: versionHealth)],
            executables: ["fake": script],
            ports: ["fake": port]
        )

        try await supervisor.start(ComponentID("fake"))
        do {
            try await supervisor.start(ComponentID("fake"))
            XCTFail("Expected alreadyRunning")
        } catch let error as MediaStackError {
            guard case .alreadyRunning = error else {
                return XCTFail("Expected alreadyRunning, got \(error)")
            }
        }
    }

    func testMissingExecutableIsReported() async throws {
        let port = TestSupport.freePort()
        let supervisor = try makeSupervisor(
            manifests: [TestSupport.makeManifest(id: "fake", port: port, health: versionHealth)],
            executables: [:],
            ports: ["fake": port]
        )

        do {
            try await supervisor.start(ComponentID("fake"))
            XCTFail("Expected executableMissing")
        } catch let error as MediaStackError {
            guard case .executableMissing = error else {
                return XCTFail("Expected executableMissing, got \(error)")
            }
        }
    }

    func testComponentEnvironmentIsScopedToOneComponent() async throws {
        let content = """
        #!/bin/sh
        case "$1" in
          --version) echo "test-1.0.0"; exit 0 ;;
        esac
        echo "proxy=${PROXY_SERVER:-unset}"
        sleep 30
        """
        let fake = try makeScript(name: "fake-server", content: content)
        let other = try makeScript(name: "other-server", content: content)
        let fakePort = TestSupport.freePort()
        let otherPort = TestSupport.freePort(excluding: [fakePort])
        let health = HealthCheck(
            kind: .command,
            timeoutSeconds: 3,
            intervalSeconds: 0.1,
            arguments: ["--version"],
            expectedOutputPrefix: "test-1.0.0"
        )
        let supervisor = try makeSupervisor(
            manifests: [
                TestSupport.makeManifest(id: "fake", port: fakePort, health: health),
                TestSupport.makeManifest(id: "other", port: otherPort, health: health),
            ],
            executables: ["fake": fake, "other": other],
            ports: ["fake": fakePort, "other": otherPort],
            componentEnvironment: [
                "fake": [
                    "PROXY_SERVER": "http://127.0.0.1:9000",
                    "PROXY_PASSWORD": "secret",
                ],
            ]
        )

        try await supervisor.start(ComponentID("fake"))
        try await supervisor.start(ComponentID("other"))

        let layout = TestSupport.makeLayout(root: root)
        let fakeLog = layout.logFile(ComponentID("fake"))
        let otherLog = layout.logFile(ComponentID("other"))
        let fakeHasProxy = await TestSupport.waitUntil {
            (try? String(contentsOf: fakeLog, encoding: .utf8))?
                .contains("proxy=http://127.0.0.1:9000") == true
        }
        let otherHasProxy = (try? String(contentsOf: otherLog, encoding: .utf8))?
            .contains("proxy=") == true
        XCTAssertTrue(fakeHasProxy)
        XCTAssertTrue(otherHasProxy)
        let otherText = try String(contentsOf: otherLog, encoding: .utf8)
        XCTAssertTrue(otherText.contains("proxy=unset"), otherText)

        await supervisor.updateComponentEnvironment(
            ["PROXY_SERVER": "http://127.0.0.1:9001"],
            for: ComponentID("fake")
        )
        try await supervisor.restart(ComponentID("fake"))
        let updated = await TestSupport.waitUntil {
            (try? String(contentsOf: fakeLog, encoding: .utf8))?
                .contains("proxy=http://127.0.0.1:9001") == true
        }
        XCTAssertTrue(updated)
    }

    // MARK: - Готовность

    func testProcessThatNeverBecomesReadyIsNotConsideredRunning() async throws {
        let pidFile = root.appendingPathComponent("timeout.pid")
        let script = try makeScript(
            name: "fake-server",
            content: """
            #!/bin/sh
            case "$1" in
              --check) echo "starting"; exit 0 ;;
            esac
            echo $$ > "$1"
            sleep 30
            """
        )
        let port = TestSupport.freePort()
        let manifest = TestSupport.makeManifest(
            id: "fake",
            port: port,
            health: HealthCheck(
                kind: .command,
                timeoutSeconds: 0.6,
                intervalSeconds: 0.1,
                arguments: ["--check"],
                expectedOutputPrefix: "ready"
            )
        )
        // Передаём pid-файл главному процессу.
        var manifests = [manifest]
        manifests[0].arguments = [pidFile.path]

        let configured = try makeSupervisor(
            manifests: manifests,
            executables: ["fake": script],
            ports: ["fake": port]
        )
        supervisors.append(configured)

        do {
            try await configured.start(ComponentID("fake"))
            XCTFail("Expected healthCheckTimedOut")
        } catch let error as MediaStackError {
            guard case .healthCheckTimedOut = error else {
                return XCTFail("Expected healthCheckTimedOut, got \(error)")
            }
        }

        let status = await configured.status(for: ComponentID("fake"))
        XCTAssertEqual(status.state, .crashed)
        XCTAssertNil(status.pid)

        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(pid_t(pidText))
        let gone = await TestSupport.waitUntil { !TestSupport.pidExists(pid) }
        XCTAssertTrue(gone, "unready process must be terminated")
    }

    // MARK: - Завершение

    func testHTTPReadinessContract() async throws {
        let script = try makeScript(name: "http-server", content: httpServerScript)
        let port = TestSupport.freePort()
        var manifest = TestSupport.makeManifest(
            id: "fake",
            port: port,
            health: HealthCheck(
                kind: .http,
                path: "/health",
                expectedStatus: 200,
                timeoutSeconds: 5,
                intervalSeconds: 0.1
            )
        )
        manifest.arguments = [String(port)]
        let supervisor = try makeSupervisor(
            manifests: [manifest],
            executables: ["fake": script],
            ports: ["fake": port]
        )

        try await supervisor.start(ComponentID("fake"))
        let status = await supervisor.status(for: ComponentID("fake"))
        XCTAssertEqual(status.state, .running)
    }

    func testHTTPReadinessRequiresExpectedStatus() async throws {
        let script = try makeScript(name: "http-server", content: httpServerScript)
        let port = TestSupport.freePort()
        var manifest = TestSupport.makeManifest(
            id: "fake",
            port: port,
            health: HealthCheck(
                kind: .http,
                path: "/health",
                expectedStatus: 404,
                timeoutSeconds: 0.6,
                intervalSeconds: 0.1
            )
        )
        manifest.arguments = [String(port)]
        let supervisor = try makeSupervisor(
            manifests: [manifest],
            executables: ["fake": script],
            ports: ["fake": port]
        )

        do {
            try await supervisor.start(ComponentID("fake"))
            XCTFail("Expected healthCheckTimedOut")
        } catch let error as MediaStackError {
            guard case .healthCheckTimedOut = error else {
                return XCTFail("Expected healthCheckTimedOut, got \(error)")
            }
        }
    }

    func testStopTerminatesWholeProcessGroup() async throws {
        let childPidFile = root.appendingPathComponent("child.pid")
        let script = try makeScript(
            name: "fake-server",
            content: """
            #!/bin/sh
            case "$1" in
              --check) echo "ready"; exit 0 ;;
            esac
            sleep 60 &
            echo $! > "$1"
            echo "tree started"
            sleep 60
            """
        )
        let port = TestSupport.freePort()
        var manifest = TestSupport.makeManifest(
            id: "fake",
            port: port,
            health: HealthCheck(
                kind: .command,
                timeoutSeconds: 3,
                intervalSeconds: 0.1,
                arguments: ["--check"],
                expectedOutputPrefix: "ready"
            )
        )
        manifest.arguments = [childPidFile.path]
        let supervisor = try makeSupervisor(
            manifests: [manifest],
            executables: ["fake": script],
            ports: ["fake": port]
        )

        try await supervisor.start(ComponentID("fake"))
        let startedStatus = await supervisor.status(for: ComponentID("fake"))
        let parentPID = try XCTUnwrap(startedStatus.pid)

        let childAppeared = await TestSupport.waitUntil {
            (try? String(contentsOf: childPidFile, encoding: .utf8))?.isEmpty == false
        }
        XCTAssertTrue(childAppeared)
        let childPID = try XCTUnwrap(
            pid_t(
                try String(contentsOf: childPidFile, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        )
        XCTAssertTrue(TestSupport.pidExists(childPID))

        try await supervisor.stop(ComponentID("fake"))

        let allGone = await TestSupport.waitUntil {
            !TestSupport.pidExists(parentPID) && !TestSupport.pidExists(childPID)
        }
        XCTAssertTrue(allGone, "process group must be fully terminated")
    }

    func testShutdownLeavesNoOrphans() async throws {
        let childPidFile = root.appendingPathComponent("shutdown-child.pid")
        let script = try makeScript(
            name: "fake-server",
            content: """
            #!/bin/sh
            case "$1" in
              --check) echo "ready"; exit 0 ;;
            esac
            sleep 60 &
            echo $! > "$1"
            sleep 60
            """
        )
        let port = TestSupport.freePort()
        var manifest = TestSupport.makeManifest(
            id: "fake",
            port: port,
            health: HealthCheck(
                kind: .command,
                timeoutSeconds: 3,
                intervalSeconds: 0.1,
                arguments: ["--check"],
                expectedOutputPrefix: "ready"
            )
        )
        manifest.arguments = [childPidFile.path]
        let supervisor = try makeSupervisor(
            manifests: [manifest],
            executables: ["fake": script],
            ports: ["fake": port]
        )

        try await supervisor.start(ComponentID("fake"))
        let startedStatus = await supervisor.status(for: ComponentID("fake"))
        let parentPID = try XCTUnwrap(startedStatus.pid)
        _ = await TestSupport.waitUntil {
            (try? String(contentsOf: childPidFile, encoding: .utf8))?.isEmpty == false
        }
        let childPID = try XCTUnwrap(
            pid_t(
                try String(contentsOf: childPidFile, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        )

        await supervisor.shutdown(totalDeadline: .seconds(5))

        let allGone = await TestSupport.waitUntil {
            !TestSupport.pidExists(parentPID) && !TestSupport.pidExists(childPID)
        }
        XCTAssertTrue(allGone)
        let anyRunning = await supervisor.isAnyProcessRunning()
        XCTAssertFalse(anyRunning)
    }

    // MARK: - Обработка сбоев

    func testWatchdogShimSweepsGroupWhenOwnerDies() async throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let shimURL = repositoryRoot
            .appendingPathComponent("Resources/MediaStackSupervisorShim")
        XCTAssertTrue(
            FileManager.default.isExecutableFile(atPath: shimURL.path),
            "watchdog shim must exist at \(shimURL.path)"
        )

        let pidFile = root.appendingPathComponent("watchdog-component.pid")
        let script = try makeScript(
            name: "watchdog-target",
            content: """
            #!/bin/sh
            echo $$ > "$1"
            sleep 60
            """
        )
        let logFile = root.appendingPathComponent("watchdog.log")
        let spawned = try ProcessSpawner.spawn(
            SpawnConfiguration(
                executableURL: script,
                arguments: [pidFile.path],
                environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"],
                workingDirectory: nil,
                logFileURL: logFile,
                shimURL: shimURL
            )
        )

        let appeared = await TestSupport.waitUntil {
            (try? String(contentsOf: pidFile, encoding: .utf8))?.isEmpty == false
        }
        XCTAssertTrue(appeared)
        let componentPID = try XCTUnwrap(
            pid_t(
                try String(contentsOf: pidFile, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        )
        XCTAssertNotEqual(componentPID, spawned.pid, "component runs behind the shim")
        XCTAssertTrue(TestSupport.pidExists(componentPID))

        // Имитируем внезапную смерть приложения: записывающий конец закрывается,
        // и шим должен завершить всю группу без помощи приложения.
        let writeFD = try XCTUnwrap(spawned.watchdogWriteFD)
        close(writeFD)

        let swept = await TestSupport.waitUntil(timeout: 15) {
            !TestSupport.pidExists(componentPID)
        }
        XCTAssertTrue(
            swept,
            "component must disappear after the watchdog owner dies"
        )
        _ = waitpid(spawned.pid, nil, 0)
    }

    func testCrashWithoutAutoRestartStaysCrashed() async throws {
        let script = try makeScript(
            name: "fake-server",
            content: """
            #!/bin/sh
            case "$1" in
              --check) echo "ready"; exit 0 ;;
            esac
            sleep 0.2
            exit 7
            """
        )
        let port = TestSupport.freePort()
        let manifest = TestSupport.makeManifest(
            id: "fake",
            port: port,
            health: HealthCheck(
                kind: .command,
                timeoutSeconds: 3,
                intervalSeconds: 0.1,
                arguments: ["--check"],
                expectedOutputPrefix: "ready"
            )
        )
        let supervisor = try makeSupervisor(
            manifests: [manifest],
            executables: ["fake": script],
            ports: ["fake": port],
            autoRestart: ["fake": false]
        )

        try await supervisor.start(ComponentID("fake"))
        let crashed = await TestSupport.waitUntil {
            await supervisor.status(for: ComponentID("fake")).state == .crashed
        }
        XCTAssertTrue(crashed)

        let status = await supervisor.status(for: ComponentID("fake"))
        XCTAssertEqual(status.lastExitCode, 7)
        XCTAssertNil(status.pid)
        XCTAssertTrue(status.error?.contains("7") == true)
    }

    func testAutoRestartStopsAfterAttemptLimit() async throws {
        let runLog = root.appendingPathComponent("runs.log")
        let script = try makeScript(
            name: "fake-server",
            content: """
            #!/bin/sh
            case "$1" in
              --check) echo "ready"; exit 0 ;;
            esac
            echo "run" >> "$RUN_LOG"
            sleep 0.1
            exit 3
            """
        )
        let port = TestSupport.freePort()
        let manifest = TestSupport.makeManifest(
            id: "fake",
            port: port,
            health: HealthCheck(
                kind: .command,
                timeoutSeconds: 3,
                intervalSeconds: 0.1,
                arguments: ["--check"],
                expectedOutputPrefix: "ready"
            )
        )
        let supervisor = try makeSupervisor(
            manifests: [manifest],
            executables: ["fake": script],
            ports: ["fake": port],
            autoRestart: ["fake": true],
            environment: ["RUN_LOG": runLog.path],
            policy: RestartPolicy(
                maxAttempts: 2,
                initialDelaySeconds: 0.1,
                multiplier: 1
            )
        )

        try await supervisor.start(ComponentID("fake"))

        let exhausted = await TestSupport.waitUntil(timeout: 8) {
            let runs = (try? String(contentsOf: runLog, encoding: .utf8))?
                .split(separator: "\n").count ?? 0
            let status = await supervisor.status(for: ComponentID("fake"))
            return runs == 3
                && status.state == .crashed
                && status.error?.contains("Автоперезапуск остановлен") == true
        }
        XCTAssertTrue(exhausted)

        let runs = (try? String(contentsOf: runLog, encoding: .utf8))?
            .split(separator: "\n").count ?? 0
        XCTAssertEqual(runs, 3, "initial run plus two restarts")
        let anyRunning = await supervisor.isAnyProcessRunning()
        XCTAssertFalse(anyRunning)
    }

    // MARK: - Зависимости

    func testDependenciesControlStartAndStopOrder() async throws {
        let jellyfinScript = try makeScript(name: "jellyfin", content: sleepScript)
        let seerrScript = try makeScript(name: "seerr", content: sleepScript)
        let jellyfinPort = TestSupport.freePort()
        let seerrPort = TestSupport.freePort(excluding: [jellyfinPort])

        let manifests = [
            TestSupport.makeManifest(id: "jellyfin", port: jellyfinPort, health: versionHealth),
            TestSupport.makeManifest(
                id: "seerr",
                port: seerrPort,
                dependsOn: ["jellyfin"],
                health: versionHealth
            ),
        ]
        let supervisor = try makeSupervisor(
            manifests: manifests,
            executables: ["jellyfin": jellyfinScript, "seerr": seerrScript],
            ports: ["jellyfin": jellyfinPort, "seerr": seerrPort],
            autoStart: ["jellyfin": true, "seerr": true]
        )

        do {
            try await supervisor.start(ComponentID("seerr"))
            XCTFail("Expected dependencyNotRunning")
        } catch let error as MediaStackError {
            guard case .dependencyNotRunning = error else {
                return XCTFail("Expected dependencyNotRunning, got \(error)")
            }
        }

        await supervisor.startAll()
        let jellyfinRunning = await supervisor.status(for: ComponentID("jellyfin"))
        let seerrRunning = await supervisor.status(for: ComponentID("seerr"))
        XCTAssertEqual(jellyfinRunning.state, .running)
        XCTAssertEqual(seerrRunning.state, .running)

        try await supervisor.stop(ComponentID("jellyfin"))
        let seerrStopped = await supervisor.status(for: ComponentID("seerr"))
        let jellyfinStopped = await supervisor.status(for: ComponentID("jellyfin"))
        XCTAssertEqual(
            seerrStopped.state,
            .stopped,
            "dependent must stop before its dependency"
        )
        XCTAssertEqual(jellyfinStopped.state, .stopped)
    }

    // MARK: - Порты и одиночный экземпляр

    func testOccupiedPortBlocksStart() async throws {
        let script = try makeScript(name: "fake-server", content: sleepScript)
        let port = TestSupport.freePort()
        let listener = try occupy(port: port)
        defer { close(listener) }

        let supervisor = try makeSupervisor(
            manifests: [TestSupport.makeManifest(id: "fake", port: port, health: versionHealth)],
            executables: ["fake": script],
            ports: ["fake": port],
            portReleaseTimeout: .milliseconds(300)
        )

        do {
            try await supervisor.start(ComponentID("fake"))
            XCTFail("Expected portInUse")
        } catch let error as MediaStackError {
            guard case .portInUse = error else {
                return XCTFail("Expected portInUse, got \(error)")
            }
        }
        let anyRunning = await supervisor.isAnyProcessRunning()
        XCTAssertFalse(anyRunning)
    }

    func testIPv6OccupiedPortBlocksStart() async throws {
        // Регрессия: двухрежимный слушатель [::] невидим для проверки,
        // работающей только с IPv4, поэтому запуск вступал в гонку за старый
        // сокет и умирал с «address already in use».
        let script = try makeScript(name: "fake-server-v6", content: sleepScript)
        let port = TestSupport.freePort()
        let listener = try TestSupport.occupy(port: port, family: AF_INET6)
        defer { close(listener) }

        let supervisor = try makeSupervisor(
            manifests: [TestSupport.makeManifest(id: "fake", port: port, health: versionHealth)],
            executables: ["fake": script],
            ports: ["fake": port],
            portReleaseTimeout: .milliseconds(300)
        )

        do {
            try await supervisor.start(ComponentID("fake"))
            XCTFail("Expected portInUse for an IPv6 listener")
        } catch let error as MediaStackError {
            guard case .portInUse = error else {
                return XCTFail("Expected portInUse, got \(error)")
            }
        }
        let anyRunning = await supervisor.isAnyProcessRunning()
        XCTAssertFalse(anyRunning)
    }

    func testRestartReportsDependentThatDidNotComeBack() async throws {
        let mainScript = try makeScript(name: "main", content: sleepScript)
        let dependentScript = try makeScript(name: "dependent", content: sleepScript)
        let mainPort = TestSupport.freePort()
        let dependentPort = TestSupport.freePort(excluding: [mainPort])

        let supervisor = try makeSupervisor(
            manifests: [
                TestSupport.makeManifest(id: "main", port: mainPort, health: versionHealth),
                TestSupport.makeManifest(
                    id: "dependent",
                    port: dependentPort,
                    dependsOn: ["main"],
                    health: versionHealth
                ),
            ],
            executables: ["main": mainScript, "dependent": dependentScript],
            ports: ["main": mainPort, "dependent": dependentPort]
        )

        try await supervisor.start(ComponentID("main"))
        try await supervisor.start(ComponentID("dependent"))
        // Зависимый не может запуститься снова: ошибка его восстановления должна
        // проявиться, а не оставить его остановленным при успешном перезапуске.
        try FileManager.default.removeItem(at: dependentScript)

        do {
            try await supervisor.restart(ComponentID("main"))
            XCTFail("Expected dependentsNotRestored")
        } catch let error as MediaStackError {
            guard case let .dependentsNotRestored(component, details) = error else {
                return XCTFail("Expected dependentsNotRestored, got \(error)")
            }
            XCTAssertEqual(component, "main")
            XCTAssertTrue(
                details.contains { $0.hasPrefix("dependent") },
                "details must name the dependent: \(details)"
            )
        }

        let mainStatus = await supervisor.status(for: ComponentID("main"))
        let dependentStatus = await supervisor.status(for: ComponentID("dependent"))
        XCTAssertEqual(mainStatus.state, .running)
        XCTAssertEqual(dependentStatus.state, .stopped)
    }

    func testSingleInstanceLockRejectsSecondOwner() throws {
        let path = root.appendingPathComponent("state/app.lock")
        let first = try SingleInstanceLock(path: path)
        XCTAssertThrowsError(try SingleInstanceLock(path: path)) { error in
            guard case MediaStackError.alreadyRunning = error else {
                return XCTFail("Expected alreadyRunning, got \(error)")
            }
        }
        first.release()
        XCTAssertNoThrow(try SingleInstanceLock(path: path))
    }

    // MARK: - Вспомогательные методы

    private var versionHealth: HealthCheck {
        HealthCheck(
            kind: .command,
            timeoutSeconds: 3,
            intervalSeconds: 0.1,
            arguments: ["--version"],
            expectedOutputPrefix: "test-1.0.0"
        )
    }

    private var sleepScript: String {
        """
        #!/bin/sh
        case "$1" in
          --version) echo "test-1.0.0"; exit 0 ;;
        esac
        sleep 30
        """
    }

    private var httpServerScript: String {
        """
        #!/bin/sh
        case "$1" in
          --check) exit 0 ;;
        esac
        while true; do
          printf 'HTTP/1.1 200 OK\\r\\nContent-Length: 2\\r\\nConnection: close\\r\\n\\r\\nok' \\
            | /usr/bin/nc -l 127.0.0.1 "$1"
        done
        """
    }

    @discardableResult
    private func makeScript(name: String, content: String) throws -> URL {
        try TestSupport.writeScript(directory: root, name: name, content: content)
    }

    private func makeSupervisor(
        manifests: [ComponentManifest],
        executables: [String: URL],
        ports: [String: Int],
        autoStart: [String: Bool] = [:],
        autoRestart: [String: Bool] = [:],
        environment: [String: String] = [:],
        componentEnvironment: [String: [String: String]] = [:],
        portReleaseTimeout: Duration = .seconds(2),
        policy: RestartPolicy = RestartPolicy(
            maxAttempts: 3,
            initialDelaySeconds: 0.1,
            multiplier: 1
        )
    ) throws -> ProcessSupervisor {
        let supervisor = try TestSupport.makeSupervisor(
            manifests: manifests,
            executables: executables,
            root: root,
            ports: ports,
            autoStart: autoStart,
            autoRestart: autoRestart,
            environment: environment,
            componentEnvironment: componentEnvironment,
            portReleaseTimeout: portReleaseTimeout,
            policy: policy
        )
        supervisors.append(supervisor)
        return supervisor
    }

    private func occupy(port: Int) throws -> Int32 {
        try TestSupport.occupy(port: port, family: AF_INET, host: "127.0.0.1")
    }
}
