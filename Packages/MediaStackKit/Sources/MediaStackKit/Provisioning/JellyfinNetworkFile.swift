import Foundation

/// Writes the subset of Jellyfin's `network.xml` that the application manages.
///
/// Jellyfin has no command-line option for its HTTP port, so a port chosen in
/// settings only takes effect when `InternalHttpPort` is written to the config
/// directory before the server starts. Keys that the user changed through the
/// Jellyfin UI are preserved: the file is merged, not replaced.
struct JellyfinNetworkFile: Sendable {
    static let fileName = "network.xml"

    let fileURL: URL

    static func url(in configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent(fileName)
    }

    /// Creates or updates the file. Returns `true` when something changed.
    @discardableResult
    func ensure(port: Int) throws -> Bool {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if FileManager.default.fileExists(atPath: fileURL.path) {
            guard let document = try? XMLDocument(
                contentsOf: fileURL,
                options: [.nodePreserveWhitespace]
            ), let root = document.rootElement() else {
                throw JellyfinNetworkFileError.unreadable(fileURL.path)
            }
            if root.elements(forName: "InternalHttpPort").first?.stringValue == String(port) {
                return false
            }
            set(root, "InternalHttpPort", String(port))
            try write(document, to: fileURL)
            return true
        }

        let document = XMLDocument()
        let root = XMLElement(name: "NetworkConfiguration")
        document.setRootElement(root)
        for (name, value) in [
            ("InternalHttpPort", String(port)),
            ("BaseUrl", "/"),
            ("EnableHttps", "false"),
            ("RequireHttps", "false"),
        ] {
            root.addChild(XMLElement(name: name, stringValue: value))
        }
        try write(document, to: fileURL)
        return true
    }

    private func set(_ root: XMLElement, _ name: String, _ value: String) {
        if let element = root.elements(forName: name).first {
            element.stringValue = value
        } else {
            root.addChild(XMLElement(name: name, stringValue: value))
        }
    }

    private func write(_ document: XMLDocument, to url: URL) throws {
        let data = document.xmlData(options: [.nodePrettyPrint])
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw JellyfinNetworkFileError.writeFailed(url.path)
        }
    }
}

enum JellyfinNetworkFileError: Error, LocalizedError {
    case unreadable(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case let .unreadable(path):
            return MSLocalization.text(
                "Не удалось прочитать network.xml Jellyfin: \(path)",
                "Failed to read Jellyfin network.xml: \(path)"
            )
        case let .writeFailed(path):
            return MSLocalization.text(
                "Не удалось записать network.xml Jellyfin: \(path)",
                "Failed to write Jellyfin network.xml: \(path)"
            )
        }
    }
}
