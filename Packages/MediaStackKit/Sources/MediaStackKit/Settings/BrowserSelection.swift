import Foundation

/// A browser discovered by LaunchServices. The AppKit lookup lives in the app
/// target; this value type and its normalization stay testable in the package.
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
    /// Removes empty identifiers and duplicates, then sorts by display name.
    /// The first occurrence of a bundle identifier wins.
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
