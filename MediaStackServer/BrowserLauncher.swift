import AppKit
import Foundation

/// Браузер, показываемый в настройках. `nil` означает системный обработчик по умолчанию.
struct BrowserOption: Identifiable, Hashable {
    let bundleIdentifier: String?
    let displayName: String

    var id: String { bundleIdentifier ?? "system-default" }
}

@MainActor
enum BrowserCatalog {
    private static let probeURL = URL(string: "https://example.com")!

    /// Приложения, которые LaunchServices связывает со ссылками http и https.
    static func installed() -> [BrowserOption] {
        let http = URL(string: "http://example.com")!
        var urls = NSWorkspace.shared.urlsForApplications(toOpen: http)
        urls.append(contentsOf: NSWorkspace.shared.urlsForApplications(toOpen: probeURL))

        let candidates = urls.compactMap { url -> BrowserCandidate? in
            guard url.pathExtension.lowercased() == "app",
                  let bundle = Bundle(url: url),
                  let identifier = bundle.bundleIdentifier else {
                return nil
            }
            let information = bundle.localizedInfoDictionary ?? bundle.infoDictionary
            let name = information?["CFBundleDisplayName"] as? String
                ?? information?["CFBundleName"] as? String
                ?? FileManager.default.displayName(atPath: url.path)
            return BrowserCandidate(
                bundleIdentifier: identifier,
                displayName: name,
                applicationPath: url.path
            )
        }
        return BrowserList.normalized(candidates).map {
            BrowserOption(
                bundleIdentifier: $0.bundleIdentifier,
                displayName: $0.displayName
            )
        }
    }
}

struct BrowserOpenResult: Equatable {
    let usedFallback: Bool
    let browserName: String?
}

@MainActor
enum BrowserLauncher {
    /// Открывает URL в выбранном браузере. Если приложение отсутствует или не
    /// запускается, вместо него используется системный обработчик по умолчанию.
    static func open(
        _ url: URL,
        bundleIdentifier: String?
    ) async -> BrowserOpenResult {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else {
            return BrowserOpenResult(
                usedFallback: false,
                browserName: NSWorkspace.shared.urlForApplication(toOpen: url)
                    .map { FileManager.default.displayName(atPath: $0.path) }
            )
        }
        guard let applicationURL = NSWorkspace.shared
            .urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            return openWithSystemDefault(url, usedFallback: true)
        }

        // Приложение может всё ещё существовать, но больше не зарегистрировано
        // для открытия веб-ссылок.
        let handlers = NSWorkspace.shared.urlsForApplications(toOpen: url)
        let supportsURL = handlers.contains {
            $0.standardizedFileURL == applicationURL.standardizedFileURL
        }
        guard supportsURL else {
            return openWithSystemDefault(url, usedFallback: true)
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await NSWorkspace.shared.open(
                [url],
                withApplicationAt: applicationURL,
                configuration: configuration
            )
            return BrowserOpenResult(
                usedFallback: false,
                browserName: FileManager.default.displayName(
                    atPath: applicationURL.path
                )
            )
        } catch {
            return openWithSystemDefault(url, usedFallback: true)
        }
    }

    private static func openWithSystemDefault(
        _ url: URL,
        usedFallback: Bool
    ) -> BrowserOpenResult {
        let applicationURL = NSWorkspace.shared.urlForApplication(toOpen: url)
        NSWorkspace.shared.open(url)
        return BrowserOpenResult(
            usedFallback: usedFallback,
            browserName: applicationURL.map {
                FileManager.default.displayName(atPath: $0.path)
            }
        )
    }
}
