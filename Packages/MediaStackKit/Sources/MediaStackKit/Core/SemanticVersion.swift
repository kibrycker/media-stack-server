import Foundation

/// Небольшое значение семантической версии для проверок совместимости
/// компонентов и приложения.
///
/// Принимает `major.minor.patch` с необязательным суффиксом пререлиза или
/// сборки. Сравнение использует только числовые части; версия с суффиксом
/// идёт раньше той же версии без суффикса.
struct SemanticVersion: Comparable, Sendable, CustomStringConvertible, Equatable {
    let major: Int
    let minor: Int
    let patch: Int
    let suffix: String?

    init?(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        let parts = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let numbers = parts[0].split(separator: ".")
        guard let major = numbers.first.flatMap({ Int($0) }) else { return nil }
        self.major = major
        self.minor = numbers.count > 1 ? Int(numbers[1]) ?? 0 : 0
        self.patch = numbers.count > 2 ? Int(numbers[2]) ?? 0 : 0
        self.suffix = parts.count > 1 ? String(parts[1]) : nil
    }

    var description: String {
        let base = "\(major).\(minor).\(patch)"
        return suffix.map { "\(base)-\($0)" } ?? base
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.suffix, rhs.suffix) {
        case (nil, nil): return false
        case (nil, _): return false
        case (_, nil): return true
        case let (left?, right?): return left < right
        }
    }
}
