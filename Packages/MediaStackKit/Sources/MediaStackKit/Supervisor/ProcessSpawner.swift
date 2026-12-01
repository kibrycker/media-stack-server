import Darwin
import Foundation

struct SpawnConfiguration: Sendable {
    var executableURL: URL
    var arguments: [String]
    var environment: [String: String]
    var workingDirectory: URL?
    var logFileURL: URL
    /// When set, the target is launched through this shim, which guards the
    /// component against surviving an app crash. See `MediaStackSupervisorShim`.
    var shimURL: URL?
}

struct SpawnResult: Sendable {
    var pid: pid_t
    var processGroupID: pid_t
    /// Write end of the watchdog pipe. The app keeps it open for the lifetime of
    /// the process; its closure is what tells the shim the app is gone.
    var watchdogWriteFD: Int32?
}

private let watchdogFileDescriptor: Int32 = 3

/// Low-level `posix_spawn` wrapper. Unlike `Foundation.Process`, it can put the child
/// into its own process group so the whole descendant tree can be terminated.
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

        // `addopen` runs in the child at spawn time, so no parent-side descriptor
        // lifetime is involved for stdin.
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

            // The shim reads the watchdog fd; the write end must not leak into
            // the child tree, otherwise EOF would never arrive when the app dies.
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

        // Components must start with a clean signal environment: an inherited
        // blocked mask would make SIGTERM ineffective.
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
