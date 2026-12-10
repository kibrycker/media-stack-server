import AppKit
import Foundation

/// A browser shown in settings. `nil` stands for the macOS default handler.
struct BrowserOption: Identifiable, Hashable {
    let bundleIdentifier: String?
    let displayName: String

    var id: String { bundleIdentifier ?? "system-default" }
}

@MainActor
enum BrowserCatalog {
    private static let probeURL = URL(string: "https://example.com")!

    /// Applications LaunchServices associates with http and https links.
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
    /// Opens a URL in the selected browser. If the app is missing or fails to
    /// launch, the system default handler is used instead.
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

        // The app may still exist but no longer be registered for web links.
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
