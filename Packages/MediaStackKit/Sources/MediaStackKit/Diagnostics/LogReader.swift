import Foundation

/// Одна разобранная строка журнала. Компоненты используют разные форматы;
/// парсер сохраняет исходный текст и нормализует только уровень и имя
/// компонента.
struct LogEntry: Sendable, Equatable, Identifiable {
    var lineNumber: Int
    var component: ComponentID
    var level: LogLevel?
    var timestamp: Date?
    var text: String

    var id: Int { lineNumber }

    var timestampText: String {
        guard let timestamp else { return "" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "dd.MM HH:mm:ss"
        return formatter.string(from: timestamp)
    }
}

struct LogFilter: Sendable, Equatable {
    var levels: Set<LogLevel>
    var query: String
    var maxEntries: Int

    init(
        levels: Set<LogLevel> = Set(LogLevel.allCases),
        query: String = "",
        maxEntries: Int = 5_000
    ) {
        self.levels = levels
        self.query = query
        self.maxEntries = max(1, maxEntries)
    }

    func matches(_ entry: LogEntry) -> Bool {
        if let level = entry.level, !levels.contains(level) { return false }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return entry.text.localizedCaseInsensitiveContains(trimmed)
    }
}

/// Читает и разбирает журналы компонентов, не загружая весь большой файл
/// в память.
enum LogReader {
    /// Возвращает до `maxLines` записей с конца файла. Это использует UI,
    /// когда пользователь открывает упавший компонент.
    static func read(
        url: URL,
        component: ComponentID,
        filter: LogFilter = LogFilter(),
        maxLines: Int = 5_000
    ) throws -> [LogEntry] {
        let raw = try tail(url: url, maxLines: maxLines)
        let all = raw.lines.enumerated().map { offset, line in
            parse(
                line,
                component: component,
                lineNumber: raw.firstLineNumber + offset
            )
        }
        return Array(all.filter(filter.matches).suffix(filter.maxEntries))
    }

    /// Читает все строки (в пределах лимита байт) и фильтрует их. Оставлено
    /// для поиска по небольшим файлам и для тестов.
    static func readAll(
        url: URL,
        component: ComponentID,
        filter: LogFilter = LogFilter()
    ) throws -> [LogEntry] {
        let data = try Data(contentsOf: url)
        let text = String(decoding: data, as: UTF8.self)
        let entries = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .enumerated()
            .map { offset, line in
                parse(String(line), component: component, lineNumber: offset + 1)
            }
        return Array(entries.filter(filter.matches).prefix(filter.maxEntries))
    }

    static func parse(_ line: String, component: ComponentID, lineNumber: Int) -> LogEntry {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let level = detectLevel(trimmed)
        return LogEntry(
            lineNumber: lineNumber,
            component: component,
            level: level,
            timestamp: detectTimestamp(trimmed),
            text: trimmed
        )
    }

    // MARK: - Чтение хвоста файла

    struct Tail: Sendable, Equatable {
        var lines: [String]
        var firstLineNumber: Int
    }

    /// Быстрое чтение хвоста: переход к концу файла и чтение назад блоками
    /// по 64 КБ, пока не наберётся нужное число переносов строк или не
    /// исчерпается лимит байт.
    static func tail(
        url: URL,
        maxLines: Int,
        byteBudget: Int = 4 * 1024 * 1024
    ) throws -> Tail {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size > 0 else { return Tail(lines: [], firstLineNumber: 1) }

        let blockSize = 64 * 1024
        var collected = Data()
        var position = size
        var newlineCount = 0
        while position > 0 && newlineCount <= maxLines && collected.count < byteBudget {
            let readSize = min(UInt64(blockSize), position)
            position -= readSize
            try handle.seek(toOffset: position)
            let chunk = try handle.read(upToCount: Int(readSize)) ?? Data()
            collected = chunk + collected
            newlineCount = chunk.reduce(into: 0) { count, byte in
                if byte == 0x0A { count += 1 }
            } + newlineCount
        }

        var text = String(decoding: collected, as: UTF8.self)
        // Первая строка может быть обрезана на границе блока; отбрасываем
        // её, если мы не в начале файла.
        if position > 0, let firstNewline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: firstNewline)...])
        }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        let omitted = max(0, lines.count - maxLines)
        if omitted > 0 { lines.removeFirst(omitted) }

        // Приблизительный абсолютный номер строки; для ID важна стабильность.
        let totalNewlines = newlineCount
        let firstLine = max(1, totalNewlines - lines.count + 1)
        return Tail(lines: lines, firstLineNumber: firstLine)
    }

    // MARK: - Разбор

    private static let timestampPatterns: [(String, String)] = [
        ("yyyy-MM-dd HH:mm:ss.SSS", #"\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}"#),
        ("yyyy-MM-dd HH:mm:ss", #"\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}"#),
        ("HH:mm:ss.SSS", #"\d{2}:\d{2}:\d{2}\.\d{3}"#),
        ("HH:mm:ss", #"\d{2}:\d{2}:\d{2}"#),
    ]

    private static func detectTimestamp(_ line: String) -> Date? {
        for (format, pattern) in timestampPatterns {
            guard let range = line.range(of: pattern, options: .regularExpression) else {
                continue
            }
            let value = String(line[range])
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if format.hasPrefix("yyyy") {
                if let date = formatter.date(from: value) { return date }
            } else {
                // Форматы только времени: дописываем сегодняшнюю дату,
                // чтобы сортировка продолжала работать.
                if let time = formatter.date(from: value) {
                    let calendar = Calendar.current
                    let now = Date()
                    return calendar.date(
                        bySettingHour: calendar.component(.hour, from: time),
                        minute: calendar.component(.minute, from: time),
                        second: calendar.component(.second, from: time),
                        of: now
                    )
                }
            }
        }
        return nil
    }

    static func detectLevel(_ line: String) -> LogLevel? {
        let prefix = line.prefix(80).lowercased()
        if prefix.contains("[err]") || prefix.contains("|error|") || prefix.contains("|fatal|")
            || prefix.contains(" [error]") || prefix.hasPrefix("error") {
            return .error
        }
        if prefix.contains("[wrn]") || prefix.contains("[warn]") || prefix.contains("|warn|")
            || prefix.contains("|warning|") || prefix.hasPrefix("warning") {
            return .warning
        }
        if prefix.contains("[inf]") || prefix.contains("|info|") || prefix.contains("|debug|")
            || prefix.contains("[dbg]") {
            return prefix.contains("[dbg]") || prefix.contains("|debug|") ? .debug : .info
        }
        return nil
    }
}

/// Следит за журналом и отдаёт только полные новые строки. По умолчанию
/// чтение начинается с текущего конца — так и ожидает переключатель
/// «следить».
actor LogFollower {
    private var task: Task<Void, Never>?
    private var continuation: AsyncStream<LogEntry>.Continuation?

    deinit {
        task?.cancel()
        continuation?.finish()
    }

    func stream(
        url: URL,
        component: ComponentID,
        filter: LogFilter = LogFilter(),
        pollInterval: Duration = .milliseconds(500)
    ) -> AsyncStream<LogEntry> {
        stop()
        let (stream, continuation) = AsyncStream<LogEntry>.makeStream()
        self.continuation = continuation

        let startSize: UInt64 = {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let number = attributes[.size] as? NSNumber else { return 0 }
            return number.uint64Value
        }()
        let startLine = (try? LogReader.tail(url: url, maxLines: 1).lines.count) ?? 0

        task = Task { [weak self] in
            var offset = startSize
            var lineNumber = startLine
            while !Task.isCancelled {
                guard let self, await self.isActive else { return }
                do {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let size = try handle.seekToEnd()
                    if size < offset {
                        // Произошла ротация; начинаем заново с нового файла.
                        offset = 0
                    }
                    if size > offset {
                        try handle.seek(toOffset: offset)
                        let data = try handle.read(upToCount: Int(size - offset)) ?? Data()
                        offset = size
                        let text = String(decoding: data, as: UTF8.self)
                        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                            let entry = LogReader.parse(
                                String(line),
                                component: component,
                                lineNumber: lineNumber
                            )
                            lineNumber += 1
                            if filter.matches(entry) {
                                continuation.yield(entry)
                            }
                        }
                    }
                } catch {
                    // Файла ещё может не быть; повторяем попытки до отмены.
                }
                try? await Task.sleep(for: pollInterval)
            }
        }
        return stream
    }

    func stop() {
        task?.cancel()
        task = nil
        continuation?.finish()
        continuation = nil
    }

    private var isActive: Bool { continuation != nil }
}
