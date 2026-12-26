import Darwin
import Dispatch
import Foundation

/// Запущенный процесс компонента. Отслеживает его PID и группу процессов,
/// подбирает зомби и поддерживает корректное завершение всей группы.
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
    /// Конец shim-пайпа watchdog'а на запись. Пока он открыт, «приложение
    /// живо»; закрытие заставляет shim убрать группу процессов.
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

    /// Ждёт завершения процесса. Возвращает декодированный код выхода
    /// (128+номер сигнала для завершения по сигналу).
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

    /// Возвращает true, если процесс завершился до истечения таймаута.
    ///
    /// Таймер живёт на dispatch-очереди, а не в группе задач: задача,
    /// ожидающая continuation, не отменяема, поэтому гонка с `withTaskGroup`
    /// заблокировала бы группу до реального выхода процесса.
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

    /// Отправляет SIGTERM группе, ждёт, затем отправляет SIGKILL оставшемуся.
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

    /// Регистрирует колбэк на выход процесса. Возвращает false, если процесс
    /// уже завершился, — в этом случае колбэк никогда не вызовется.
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

    /// Закрывает конец watchdog'а на запись ровно один раз. Если процесс ещё
    /// работает, это сообщает shim'у, что его владелец исчез.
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

/// Возобновляет continuation максимум один раз — независимо от того, что
/// произойдёт раньше: выход процесса или таймаут.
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
