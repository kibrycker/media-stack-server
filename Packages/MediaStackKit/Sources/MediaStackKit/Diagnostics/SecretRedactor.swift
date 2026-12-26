import Foundation

/// Удаляет известные секреты и распространённые шаблоны учётных данных из
/// текста перед записью в архив диагностики.
struct SecretRedactor: Sendable {
    var secrets: [String]
    var replacement: String

    init(secrets: [String] = [], replacement: String = "***") {
        self.secrets = secrets.filter { !$0.isEmpty }
        self.replacement = replacement
    }

    private static let patterns: [(pattern: String, template: String)] = [
        (
            #"(?i)(api[_-]?key|apikey|token|password|passwd|secret)(["']?\s*[:=]\s*["']?)([^"'\s&,}]+)"#,
            "$1$2***"
        ),
        (
            #"(?i)(authorization\s*:\s*(?:bearer|basic)\s+)([^\s]+)"#,
            "$1***"
        ),
        (
            #"(?i)(x-api-key\s*:\s*)([^\s]+)"#,
            "$1***"
        ),
        (
            #"(?i)([?&](?:api[_-]?key|apikey|token)=)([^&\s]+)"#,
            "$1***"
        ),
    ]

    func redact(_ text: String) -> String {
        var result = text
        for secret in secrets {
            result = result.replacingOccurrences(of: secret, with: replacement)
        }
        for entry in Self.patterns {
            guard let regex = try? NSRegularExpression(pattern: entry.pattern) else {
                continue
            }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(
                in: result,
                range: range,
                withTemplate: entry.template
            )
        }
        return result
    }
}
