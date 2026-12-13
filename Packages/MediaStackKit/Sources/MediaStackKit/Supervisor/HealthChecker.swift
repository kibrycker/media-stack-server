import Foundation

/// Verifies component readiness using the contract declared in the catalog.
struct HealthChecker: Sendable {
    func check(
        manifest: ComponentManifest,
        port: Int,
        executableURL: URL
    ) async -> Bool {
        let check = manifest.health
        switch check.kind {
        case .http:
            guard let path = check.path else { return false }
            return await checkHTTP(
                port: port,
                path: path,
                expectedStatuses: check.acceptedStatuses,
                timeout: check.intervalSeconds
            )
        case .tcp:
            return PortChecker.canConnect(port: port, timeout: check.intervalSeconds)
        case .command:
            return checkCommand(
                executableURL: executableURL,
                arguments: check.arguments,
                expectedOutputPrefix: check.expectedOutputPrefix
            )
        }
    }

    private func checkHTTP(
        port: Int,
        path: String,
        expectedStatuses: [Int],
        timeout: TimeInterval
    ) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            return false
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = max(0.5, timeout)
        request.httpMethod = "GET"
        request.setValue("MediaStack/1.0", forHTTPHeaderField: "User-Agent")
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            return expectedStatuses.contains(http.statusCode)
        } catch {
            return false
        }
    }

    private func checkCommand(
        executableURL: URL,
        arguments: [String],
        expectedOutputPrefix: String?
    ) -> Bool {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
        } catch {
            return false
        }
        process.waitUntilExit()

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        if let expectedOutputPrefix {
            return output.contains(expectedOutputPrefix)
        }
        return process.terminationStatus == 0
    }
}
