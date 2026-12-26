import Foundation

/// Браузер, найденный через LaunchServices. LookUp на AppKit живёт в цели
/// приложения; этот value-тип и его нормализация остаются тестируемыми
/// в пакете.
struct BrowserCandidate: Sendable, Equatable, Identifiable {
    let bundleIdentifier: String
    let displayName: String
    let applicationPath: String

    var id: String { bundleIdentifier }

    init(
        bundleIdentifier: String,
        displayName: String,
        applicationPath: String
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
        self.applicationPath = applicationPath
    }
}

enum BrowserList {
    /// Убирает пустые идентификаторы и дубликаты, затем сортирует по имени
    /// для отображения. Побеждает первое вхождение bundle identifier.
    static func normalized(_ candidates: [BrowserCandidate]) -> [BrowserCandidate] {
        var seen: Set<String> = []
        var result: [BrowserCandidate] = []
        for candidate in candidates {
            let identifier = candidate.bundleIdentifier
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !identifier.isEmpty, seen.insert(identifier).inserted else {
                continue
            }
            result.append(candidate)
        }
        return result.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }
}
