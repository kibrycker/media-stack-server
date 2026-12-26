import Darwin
import Foundation

/// Рекомендательная блокировка, не позволяющая двум экземплярам приложения
/// работать с одним набором данных.
final class SingleInstanceLock: @unchecked Sendable {
    private var descriptor: Int32 = -1
    private let lock = NSLock()

    init(path: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let descriptor = open(path.path, O_CREAT | O_RDWR, 0o644)
        guard descriptor >= 0 else {
            throw MediaStackError.permissionDenied(path: path.path)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw MediaStackError.alreadyRunning("MediaStack")
        }
        self.descriptor = descriptor
    }

    func release() {
        lock.withLock {
            guard descriptor >= 0 else { return }
            _ = flock(descriptor, LOCK_UN)
            close(descriptor)
            descriptor = -1
        }
    }

    deinit {
        release()
    }
}
