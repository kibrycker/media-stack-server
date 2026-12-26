import Foundation

/// Читает хвост лога компонента, чтобы при неудачном запуске можно было
/// объяснить причину.
///
/// Супервизор перенаправляет stdout и stderr компонента в
/// `~/Library/Logs/…`. Когда проверка готовности проваливается, именно в этом
/// файле записана настоящая причина: ошибка dyld, traceback в Python,
/// отсутствующая библиотека. На свежей машине у пользователя нет шелла, чтобы
/// прочитать его самому, поэтому последние строки выводятся в статусе
/// компонента вместо сообщения о таймауте.
enum LogTail {
    static let defaultMaxBytes = 16_384
    static let defaultMaxLines = 12
    static let maxLineLength = 400

    /// Возвращает последние `maxLines` непустых строк `url`, читая не более
    /// `maxBytes` с конца файла. Возвращает пустую строку, если файл
    /// отсутствует или нечитаем.
    static func read(
        at url: URL,
        maxBytes: Int = defaultMaxBytes,
        maxLines: Int = defaultMaxLines
    ) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }

        guard let size = try? handle.seekToEnd() else { return "" }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        do {
            try handle.seek(toOffset: start)
        } catch {
            return ""
        }
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return "" }
        guard var text = String(data: data, encoding: .utf8) else { return "" }

        // Обрезанная первая строка была бы фрагментом сообщения, а не сообщением.
        if start > 0, let firstNewline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: firstNewline)...])
        }

        let lines = text
            .split(whereSeparator: \.isNewline)
            .map { line -> String in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return trimmed.count > maxLineLength
                    ? String(trimmed.prefix(maxLineLength)) + "…"
                    : trimmed
            }
            .filter { !$0.isEmpty }

        return lines.suffix(maxLines).joined(separator: "\n")
    }
}
