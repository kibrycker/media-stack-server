import Foundation

/// Минимальная локализация во время выполнения для доменных сообщений,
/// создаваемых вне слоя UI. Приложение задаёт `isEnglish` своим
/// переключателем языка; по умолчанию остаются русские сообщения.
public enum MSLocalization {
    nonisolated(unsafe) public static var isEnglish = false

    public static func text(_ russian: String, _ english: String) -> String {
        isEnglish ? english : russian
    }
}
