import Foundation

enum MediaStackError: Error, Equatable, Sendable, LocalizedError {
    case componentNotFound(String)
    case componentUnavailable(component: String, reason: String)
    case alreadyRunning(String)
    case notRunning(String)
    case dependencyNotRunning(component: String, dependency: String)
    case portInUse(component: String, port: Int)
    case invalidPort(Int)
    case executableMissing(path: String)
    case executableNotRunnable(path: String)
    case spawnFailed(component: String, code: Int32, message: String)
    case healthCheckTimedOut(component: String, seconds: Double)
    case stopTimedOut(component: String)
    case permissionDenied(path: String)
    case invalidSettings([String])
    case catalogInvalid([String])
    case keychain(status: Int32)

    var errorDescription: String? {
        switch self {
        case let .componentNotFound(id):
            return "Компонент «\(id)» не найден в каталоге."
        case let .componentUnavailable(id, reason):
            return "Компонент «\(id)» недоступен: \(reason)"
        case let .alreadyRunning(id):
            return "Компонент «\(id)» уже работает."
        case let .notRunning(id):
            return "Компонент «\(id)» не запущен."
        case let .dependencyNotRunning(id, dependency):
            return "Нельзя запустить «\(id)»: сначала должен работать «\(dependency)»."
        case let .portInUse(id, port):
            return "Порт \(port), назначенный компоненту «\(id)», уже занят."
        case let .invalidPort(port):
            return "Порт \(port) вне допустимого диапазона 1...65535."
        case let .executableMissing(path):
            return "Исполняемый файл не найден: \(path)"
        case let .executableNotRunnable(path):
            return "Файл не является исполняемым: \(path)"
        case let .spawnFailed(id, code, message):
            return "Не удалось запустить «\(id)» (код \(code)): \(message)"
        case let .healthCheckTimedOut(id, seconds):
            return "Компонент «\(id)» не стал готов за \(Int(seconds)) с."
        case let .stopTimedOut(id):
            return "Компонент «\(id)» не завершился за отведённое время."
        case let .permissionDenied(path):
            return "Нет прав на запись в каталог: \(path)"
        case let .invalidSettings(issues):
            return "Некорректные настройки: " + issues.joined(separator: "; ")
        case let .catalogInvalid(issues):
            return "Каталог компонентов некорректен: " + issues.joined(separator: "; ")
        case let .keychain(status):
            return "Ошибка Keychain (код \(status))."
        }
    }
}
