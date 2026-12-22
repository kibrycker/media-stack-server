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
    case dependentsNotRestored(component: String, details: [String])
    case componentsNotRunningAfterApply([String])
    case permissionDenied(path: String)
    case invalidSettings([String])
    case catalogInvalid([String])
    case keychain(status: Int32)

    var errorDescription: String? {
        switch self {
        case let .componentNotFound(id):
            return MSLocalization.text(
                "Компонент «\(id)» не найден в каталоге.",
                "Component “\(id)” was not found in the catalog."
            )
        case let .componentUnavailable(id, reason):
            return MSLocalization.text(
                "Компонент «\(id)» недоступен: \(reason)",
                "Component “\(id)” is unavailable: \(reason)"
            )
        case let .alreadyRunning(id):
            return MSLocalization.text(
                "Компонент «\(id)» уже работает.",
                "Component “\(id)” is already running."
            )
        case let .notRunning(id):
            return MSLocalization.text(
                "Компонент «\(id)» не запущен.",
                "Component “\(id)” is not running."
            )
        case let .dependencyNotRunning(id, dependency):
            return MSLocalization.text(
                "Нельзя запустить «\(id)»: сначала должен работать «\(dependency)».",
                "Cannot start “\(id)” until “\(dependency)” is running."
            )
        case let .portInUse(id, port):
            return MSLocalization.text(
                "Порт \(port), назначенный компоненту «\(id)», уже занят.",
                "Port \(port) assigned to “\(id)” is already in use."
            )
        case let .invalidPort(port):
            return MSLocalization.text(
                "Порт \(port) вне допустимого диапазона 1...65535.",
                "Port \(port) is outside the valid range 1...65535."
            )
        case let .executableMissing(path):
            return MSLocalization.text(
                "Исполняемый файл не найден: \(path)",
                "Executable not found: \(path)"
            )
        case let .executableNotRunnable(path):
            return MSLocalization.text(
                "Файл не является исполняемым: \(path)",
                "File is not executable: \(path)"
            )
        case let .spawnFailed(id, code, message):
            return MSLocalization.text(
                "Не удалось запустить «\(id)» (код \(code)): \(message)",
                "Failed to start “\(id)” (code \(code)): \(message)"
            )
        case let .healthCheckTimedOut(id, seconds):
            return MSLocalization.text(
                "Компонент «\(id)» не стал готов за \(Int(seconds)) с.",
                "Component “\(id)” did not become ready within \(Int(seconds)) s."
            )
        case let .stopTimedOut(id):
            return MSLocalization.text(
                "Компонент «\(id)» не завершился за отведённое время.",
                "Component “\(id)” did not stop within the deadline."
            )
        case let .dependentsNotRestored(id, details):
            return MSLocalization.text(
                "Не удалось восстановить зависимые компоненты после перезапуска"
                    + " «\(id)»: \(details.joined(separator: "; ")).",
                "Dependent components did not come back after restarting "
                    + "“\(id)”: \(details.joined(separator: "; "))."
            )
        case let .componentsNotRunningAfterApply(components):
            return MSLocalization.text(
                "После применения настроек не работают: "
                    + "\(components.joined(separator: ", ")).",
                "The following components are not running after applying the "
                    + "settings: \(components.joined(separator: ", "))."
            )
        case let .permissionDenied(path):
            return MSLocalization.text(
                "Нет прав на запись в каталог: \(path)",
                "No permission to write to \(path)"
            )
        case let .invalidSettings(issues):
            return MSLocalization.text(
                "Некорректные настройки: ",
                "Invalid settings: "
            ) + issues.joined(separator: "; ")
        case let .catalogInvalid(issues):
            return MSLocalization.text(
                "Каталог компонентов некорректен: ",
                "Component catalog is invalid: "
            ) + issues.joined(separator: "; ")
        case let .keychain(status):
            return MSLocalization.text(
                "Ошибка Keychain (код \(status)).",
                "Keychain error (status \(status))."
            )
        }
    }
}
