import Foundation

/// Формирует архив диагностики с вычищением секретов: журналы,
/// метаданные компонентов и данные о системе.
struct DiagnosticsExporter {
    let redactor: SecretRedactor
    var fileManager: FileManager = .default

    func export(
        logFiles: [URL],
        metadata: [String: String],
        destinationDirectory: URL
    ) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())

        let workDirectory = destinationDirectory.appendingPathComponent(
            "MediaStack-Diagnostics-\(stamp)",
            isDirectory: true
        )
        let logsDirectory = workDirectory.appendingPathComponent("logs", isDirectory: true)
        try fileManager.createDirectory(
            at: logsDirectory,
            withIntermediateDirectories: true
        )

        for logFile in logFiles {
            guard fileManager.fileExists(atPath: logFile.path) else { continue }
            let raw = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
            let redacted = redactor.redact(raw)
            let destination = logsDirectory.appendingPathComponent(logFile.lastPathComponent)
            try redacted.write(to: destination, atomically: true, encoding: .utf8)
        }

        var manifest = metadata
        manifest["os"] = ProcessInfo.processInfo.operatingSystemVersionString
        manifest["architecture"] = Self.architecture
        manifest["exportedAt"] = ISO8601DateFormatter().string(from: Date())
        let manifestData = try JSONSerialization.data(
            withJSONObject: manifest,
            options: [.prettyPrinted, .sortedKeys]
        )
        try manifestData.write(
            to: workDirectory.appendingPathComponent("system.json"),
            options: .atomic
        )

        let archive = destinationDirectory.appendingPathComponent(
            "MediaStack-Diagnostics-\(stamp).zip"
        )
        try zip(directory: workDirectory, to: archive)
        try? fileManager.removeItem(at: workDirectory)
        return archive
    }

    private func zip(directory: URL, to archive: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = [
            "-c", "-k", "--sequesterRsrc", "--keepParent",
            directory.path, archive.path,
        ]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw DiagnosticsError.zipFailed(status: process.terminationStatus)
        }
    }

    private static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }
}

enum DiagnosticsError: Error, Sendable, LocalizedError {
    case zipFailed(status: Int32)

    var errorDescription: String? {
        switch self {
        case let .zipFailed(status):
            return MSLocalization.text(
                "Не удалось создать архив диагностики (ditto, код \(status)).",
                "Failed to create the diagnostics archive (ditto, code \(status))."
            )
        }
    }
}
