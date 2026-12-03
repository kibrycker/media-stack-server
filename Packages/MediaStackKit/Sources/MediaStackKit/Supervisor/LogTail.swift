import Foundation

/// Reads the end of a component log so a failed start can explain itself.
///
/// The supervisor redirects a component's stdout and stderr into
/// `~/Library/Logs/…`. When readiness fails, that file is the only place the
/// real cause is recorded: a dyld error, a Python traceback, a missing library.
/// On a fresh machine the user has no shell to read it from, so the last lines
/// are surfaced in the component status instead of a bare timeout message.
enum LogTail {
    static let defaultMaxBytes = 16_384
    static let defaultMaxLines = 12
    static let maxLineLength = 400

    /// Returns the last `maxLines` non-empty lines of `url`, reading at most
    /// `maxBytes` from the end of the file. Returns an empty string when the
    /// file is missing or unreadable.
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

        // A partial first line would be a fragment of a message, not a message.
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
