import Foundation

/// Линейный поток первого запуска. В сохранённом состоянии отмечаются
/// пройденные шаги, поэтому прерванный онбординг возобновляется с первого
/// незавершённого шага.
enum OnboardingStep: String, Codable, Sendable, CaseIterable, Comparable {
    case welcome
    case compatibility
    case directories
    case ports
    case start
    case done

    var next: OnboardingStep? {
        let all = Self.allCases
        guard let index = all.firstIndex(of: self), index + 1 < all.count else { return nil }
        return all[index + 1]
    }

    static func < (lhs: OnboardingStep, rhs: OnboardingStep) -> Bool {
        let all = Self.allCases
        return (all.firstIndex(of: lhs) ?? 0) < (all.firstIndex(of: rhs) ?? 0)
    }
}

struct OnboardingState: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var completedSteps: Set<OnboardingStep>
    var updatedAt: Date

    init(
        schemaVersion: Int = 1,
        completedSteps: Set<OnboardingStep> = [],
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.completedSteps = completedSteps
        self.updatedAt = updatedAt
    }

    var isCompleted: Bool { completedSteps.contains(.done) }

    var currentStep: OnboardingStep {
        for step in OnboardingStep.allCases where !completedSteps.contains(step) {
            return step
        }
        return .done
    }

    mutating func complete(_ step: OnboardingStep) {
        completedSteps.insert(step)
        updatedAt = Date()
    }
}

struct OnboardingStore: Sendable {
    let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func load() throws -> OnboardingState {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return OnboardingState()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(OnboardingState.self, from: Data(contentsOf: fileURL))
    }

    func save(_ state: OnboardingState) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(state).write(to: fileURL, options: .atomic)
    }

    @discardableResult
    func complete(_ step: OnboardingStep) throws -> OnboardingState {
        var state = (try? load()) ?? OnboardingState()
        state.complete(step)
        try save(state)
        return state
    }
}

struct CompatibilityReport: Sendable, Equatable {
    var architecture: String
    var osVersion: String
    var issues: [String]

    var isSupported: Bool { issues.isEmpty }
}

enum CompatibilityChecker {
    /// Приложение поставляется только с бинарниками arm64; Rosetta и Mac на
    /// Intel отклоняются до запуска любого сервера.
    static func check(
        architecture: String = currentArchitecture,
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo
            .operatingSystemVersion
    ) -> CompatibilityReport {
        var issues: [String] = []
        if architecture != "arm64" {
            issues.append(MSLocalization.text(
                "Нужен Mac на Apple Silicon (arm64), обнаружено: \(architecture).",
                "An Apple Silicon (arm64) Mac is required, found: \(architecture)."
            ))
        }
        if operatingSystemVersion.majorVersion < 14 {
            issues.append(
                MSLocalization.text(
                    "Нужна macOS 14 Sonoma или новее, установлена "
                        + "\(operatingSystemVersion.majorVersion).",
                    "macOS 14 Sonoma or newer is required, found "
                        + "\(operatingSystemVersion.majorVersion)."
                )
            )
        }
        let version = [
            "\(operatingSystemVersion.majorVersion)",
            "\(operatingSystemVersion.minorVersion)",
            "\(operatingSystemVersion.patchVersion)",
        ].joined(separator: ".")
        return CompatibilityReport(
            architecture: architecture,
            osVersion: version,
            issues: issues
        )
    }

    static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }
}

/// Решения онбординга, которые последний шаг применяет после подтверждения.
struct OnboardingDraft: Sendable, Equatable {
    var mediaDirectories: [String]
    var downloadDirectory: String

    init(mediaDirectories: [String] = [], downloadDirectory: String = "") {
        self.mediaDirectories = mediaDirectories
        self.downloadDirectory = downloadDirectory
    }

    var isComplete: Bool {
        !downloadDirectory.trimmingCharacters(in: .whitespaces).isEmpty
    }

    func applying(to settings: AppSettings) -> AppSettings {
        var updated = settings
        if !mediaDirectories.isEmpty { updated.mediaDirectories = mediaDirectories }
        if !downloadDirectory.isEmpty { updated.downloadDirectory = downloadDirectory }
        return updated
    }
}
