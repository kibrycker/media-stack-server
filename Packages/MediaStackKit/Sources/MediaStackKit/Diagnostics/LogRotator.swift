import Foundation

/// Ротация журнала по размеру. Хранит до `maxFiles` ротированных поколений
/// рядом с базовым файлом.
struct LogRotator: Sendable {
    let maxBytes: Int
    let maxFiles: Int

    init(maxBytes: Int = 10 * 1024 * 1024, maxFiles: Int = 5) {
        self.maxBytes = max(1, maxBytes)
        self.maxFiles = max(1, maxFiles)
    }

    /// Ротирует файл, когда он достиг лимита. Возвращает true, если ротация
    /// произошла.
    @discardableResult
    func rotateIfNeeded(_ url: URL) throws -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return false }

        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard size >= maxBytes else { return false }

        let oldest = url.appendingPathExtension("\(maxFiles)")
        if fileManager.fileExists(atPath: oldest.path) {
            try fileManager.removeItem(at: oldest)
        }
        if maxFiles > 1 {
            for index in stride(from: maxFiles - 1, through: 1, by: -1) {
                let source = url.appendingPathExtension("\(index)")
                let destination = url.appendingPathExtension("\(index + 1)")
                if fileManager.fileExists(atPath: source.path) {
                    try? fileManager.removeItem(at: destination)
                    try fileManager.moveItem(at: source, to: destination)
                }
            }
        }
        let first = url.appendingPathExtension("1")
        if fileManager.fileExists(atPath: first.path) {
            try fileManager.removeItem(at: first)
        }
        try fileManager.moveItem(at: url, to: first)
        try Data().write(to: url)
        return true
    }
}
