import Darwin
import Dispatch
import Foundation

/// A spawned component process. Tracks its PID and process group, reaps it, and
/// supports graceful termination of the whole group.
final class SupervisedProcess: @unchecked Sendable {
    let componentID: ComponentID
    let pid: pid_t
    let pgid: pid_t

    private let lock = NSLock()
    private let queue: DispatchQueue
    private var exitCode: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private var exitObservers: [(Int32) -> Void] = []
    private var source: DispatchSourceProcess?
    /// Write end of the shim watchdog pipe. Holding it open means "the app is
    /// alive"; closing it makes the shim sweep the process group.
    private var watchdogWriteFD: Int32?

    init(
        componentID: ComponentID,
        pid: pid_t,
        pgid: pid_t,
        watchdogWriteFD: Int32? = nil,
        queue: DispatchQueue = DispatchQueue.global(qos: .utility)
    ) {
        self.componentID = componentID
        self.pid = pid
        self.pgid = pgid
        self.watchdogWriteFD = watchdogWriteFD
        self.queue = queue

        let source = DispatchSource.makeProcessSource(
            identifier: pid,
            eventMask: .exit,
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.reap()
        }
        source.resume()
        self.source = source
    }

    deinit {
        source?.cancel()
        closeWatchdog()
    }

    var isRunning: Bool {
        lock.withLock { exitCode == nil }
    }

    var terminationStatus: Int32? {
        lock.withLock { exitCode }
    }

    /// Waits until the process exits. Returns the decoded exit code (128+signal for
    /// signal termination).
    func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let exitCode {
                lock.unlock()
                continuation.resume(returning: exitCode)
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    /// Returns true when the process exited before the timeout.
    ///
    /// The timer lives on a dispatch queue instead of a task group: a task that
    /// awaits a continuation is not cancellable, so racing with `withTaskGroup`
    /// would block the group until the process actually exits.
    func waitForExit(timeout: Duration) async -> Bool {
        if !isRunning { return true }

        return await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + timeout.timeInterval)
            timer.setEventHandler {
                once.resume(false)
                timer.cancel()
            }
            timer.resume()

            let resumedByExit = registerExitWaiter { _ in
                once.resume(true)
                timer.cancel()
            }
            if !resumedByExit {
                once.resume(true)
                timer.cancel()
            }
        }
    }

    /// Sends SIGTERM to the group, waits, then sends SIGKILL to whatever is left.
    func terminate(grace: Duration) async {
        guard isRunning else { return }

        signalGroup(SIGTERM)
        if await waitForExit(timeout: grace) { return }

        signalGroup(SIGKILL)
        _ = await waitForExit(timeout: .seconds(2))
    }

    @discardableResult
    func signalGroup(_ signal: Int32) -> Int32 {
        var result: Int32 = -1
        if pgid > 0 {
            result = kill(-pgid, signal)
        }
        if isRunning {
            _ = kill(pid, signal)
        }
        return result
    }

    private func reap() {
        var status: Int32 = 0
        let result = waitpid(pid, &status, 0)
        let code: Int32
        if result == pid {
            code = Self.decode(status: status)
        } else {
            code = 0
        }
        finish(code: code)
    }

    private func finish(code: Int32) {
        lock.lock()
        guard exitCode == nil else {
            lock.unlock()
            return
        }
        exitCode = code
        let continuations = waiters
        waiters.removeAll()
        let observers = exitObservers
        exitObservers.removeAll()
        lock.unlock()

        source?.cancel()
        source = nil
        closeWatchdog()
        for continuation in continuations {
            continuation.resume(returning: code)
        }
        for observer in observers {
            observer(code)
        }
    }

    /// Registers a callback for process exit. Returns false when the process has
    /// already exited, in which case the callback is never invoked.
    private func registerExitWaiter(_ observer: @escaping (Int32) -> Void) -> Bool {
        lock.lock()
        if exitCode != nil {
            lock.unlock()
            return false
        }
        exitObservers.append(observer)
        lock.unlock()
        return true
    }

    private static func decode(status: Int32) -> Int32 {
        let signal = status & 0x7f
        if signal == 0 {
            return (status >> 8) & 0xff
        }
        return 128 + signal
    }

    /// Closes the watchdog write end exactly once. When the process is still
    /// running, this signals the shim that its owner is gone.
    private func closeWatchdog() {
        lock.lock()
        let fd = watchdogWriteFD
        watchdogWriteFD = nil
        lock.unlock()
        if let fd, fd >= 0 {
            close(fd)
        }
    }
}

/// Resumes a continuation at most once, whichever of exit or timeout wins.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Bool) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }
}

extension Duration {
    var timeInterval: TimeInterval {
        let components = components
        return Double(components.seconds)
            + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
