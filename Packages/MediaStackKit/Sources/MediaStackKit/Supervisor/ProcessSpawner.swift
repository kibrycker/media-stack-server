import Darwin
import Foundation

struct SpawnConfiguration: Sendable {
    var executableURL: URL
    var arguments: [String]
    var environment: [String: String]
    var workingDirectory: URL?
    var logFileURL: URL
    /// Если задан, цель запускается через этот shim, который защищает
    /// компонент от выживания при падении приложения. См.
    /// `MediaStackSupervisorShim`.
    var shimURL: URL?
}

struct SpawnResult: Sendable {
    var pid: pid_t
    var processGroupID: pid_t
    /// Конец pipe'а watchdog'а на запись. Приложение держит его открытым на
    /// всё время своей жизни; закрытие сообщает shim'у, что приложения нет.
    var watchdogWriteFD: Int32?
}

private let watchdogFileDescriptor: Int32 = 3

/// Обёртка над низкоуровневым `posix_spawn`. В отличие от `Foundation.Process`,
/// она может поместить дочерний процесс в собственную группу, чтобы можно было
/// завершить всё дерево потомков.
enum ProcessSpawner {
    static func spawn(_ configuration: SpawnConfiguration) throws -> SpawnResult {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: configuration.logFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let logFD = open(
            configuration.logFileURL.path,
            O_WRONLY | O_CREAT | O_APPEND,
            0o644
        )
        guard logFD >= 0 else {
            throw MediaStackError.permissionDenied(
                path: configuration.logFileURL.path
            )
        }
        defer { close(logFD) }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_adddup2(&fileActions, logFD, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, logFD, STDERR_FILENO)

        // `addopen` выполняется в дочернем процессе в момент запуска, поэтому
        // время жизни дескриптора на стороне родителя тут ни при чём.
        _ = "/dev/null".withCString { path in
            posix_spawn_file_actions_addopen(
                &fileActions,
                STDIN_FILENO,
                path,
                O_RDONLY,
                0
            )
        }

        if let workingDirectory = configuration.workingDirectory {
            posix_spawn_file_actions_addchdir_np(
                &fileActions,
                workingDirectory.path
            )
        }

        var launchURL = configuration.executableURL
        var launchArguments = configuration.arguments
        var watchdogWriteFD: Int32?
        var watchdogReadFD: Int32?

        if let shimURL = configuration.shimURL {
            var descriptors: [Int32] = [0, 0]
            guard pipe(&descriptors) == 0 else {
                throw MediaStackError.spawnFailed(
                    component: configuration.executableURL.lastPathComponent,
                    code: errno,
                    message: String(cString: strerror(errno))
                )
            }
            let readFD = descriptors[0]
            let writeFD = descriptors[1]

            // Shim читает watchdog-дескриптор; конец на запись не должен утечь
            // в дочернее дерево, иначе EOF никогда не придёт после гибели
            // приложения.
            posix_spawn_file_actions_adddup2(
                &fileActions,
                readFD,
                watchdogFileDescriptor
            )
            if readFD != watchdogFileDescriptor {
                posix_spawn_file_actions_addclose(&fileActions, readFD)
            }
            posix_spawn_file_actions_addclose(&fileActions, writeFD)

            launchURL = shimURL
            launchArguments = [String(watchdogFileDescriptor), configuration.executableURL.path]
                + configuration.arguments
            watchdogWriteFD = writeFD
            watchdogReadFD = readFD
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }

        // Компоненты должны стартовать с чистым окружением сигналов:
        // унаследованная маска блокировки сделала бы SIGTERM неэффективным.
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attributes, &emptyMask)

        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        for signalNumber in 1...31
        where signalNumber != SIGKILL && signalNumber != SIGSTOP {
            sigaddset(&defaultSignals, Int32(signalNumber))
        }
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)

        let flags: Int16 = Int16(
            POSIX_SPAWN_SETPGROUP
                | POSIX_SPAWN_SETSIGMASK
                | POSIX_SPAWN_SETSIGDEF
                | POSIX_SPAWN_CLOEXEC_DEFAULT
        )
        posix_spawnattr_setflags(&attributes, flags)
        posix_spawnattr_setpgroup(&attributes, 0)

        var argv: [UnsafeMutablePointer<CChar>?] = (
            [launchURL.path] + launchArguments
        ).map(Self.dup)
        argv.append(nil)
        defer { argv.forEach { free($0) } }

        var envp: [UnsafeMutablePointer<CChar>?] = configuration.environment
            .map { Self.dup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer { envp.forEach { free($0) } }

        var pid: pid_t = 0
        let result = launchURL.path.withCString { path in
            argv.withUnsafeMutableBufferPointer { argvBuffer in
                envp.withUnsafeMutableBufferPointer { envpBuffer in
                    posix_spawn(
                        &pid,
                        path,
                        &fileActions,
                        &attributes,
                        argvBuffer.baseAddress,
                        envpBuffer.baseAddress
                    )
                }
            }
        }

        guard result == 0 else {
            if let watchdogReadFD {
                close(watchdogReadFD)
            }
            if let watchdogWriteFD {
                close(watchdogWriteFD)
            }
            let message = String(cString: strerror(result))
            throw MediaStackError.spawnFailed(
                component: configuration.executableURL.lastPathComponent,
                code: result,
                message: message
            )
        }

        if let watchdogReadFD {
            close(watchdogReadFD)
        }

        return SpawnResult(
            pid: pid,
            processGroupID: pid,
            watchdogWriteFD: watchdogWriteFD
        )
    }

    private static func dup(_ string: String) -> UnsafeMutablePointer<CChar>? {
        string.withCString { strdup($0) }
    }
}
