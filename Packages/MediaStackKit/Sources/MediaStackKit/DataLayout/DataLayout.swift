import Foundation

/// Владеет всеми записываемыми путями приложения. Всё состояние хранится
/// вне подписанного bundle; в рантайме bundle доступен только для чтения.
struct DataLayout: Sendable {
    static let appDirectoryName = "Медиа-сервер"

    let applicationSupport: URL
    let logs: URL
    let caches: URL
    let media: URL?
    let downloads: URL?

    init(
        applicationSupport: URL,
        logs: URL,
        caches: URL,
        media: URL? = nil,
        downloads: URL? = nil
    ) {
        self.applicationSupport = applicationSupport
        self.logs = logs
        self.caches = caches
        self.media = media
        self.downloads = downloads
    }

    static func standard(fileManager: FileManager = .default) -> DataLayout {
        let supportBase = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
        let library = fileManager.urls(for: .libraryDirectory, in: .userDomainMask)
            .first ?? fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library")
        let cachesBase = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)
            .first ?? library.appendingPathComponent("Caches")

        return DataLayout(
            applicationSupport: supportBase.appendingPathComponent(appDirectoryName),
            logs: library.appendingPathComponent("Logs").appendingPathComponent(appDirectoryName),
            caches: cachesBase.appendingPathComponent(appDirectoryName)
        )
    }

    var settingsFile: URL { applicationSupport.appendingPathComponent("settings.json") }
    var stateDirectory: URL { applicationSupport.appendingPathComponent("state") }
    var runtimeDirectory: URL { applicationSupport.appendingPathComponent("runtime") }
    var componentsDirectory: URL { applicationSupport.appendingPathComponent("components") }
    var backupsDirectory: URL { applicationSupport.appendingPathComponent("backups") }

    func componentRoot(_ id: ComponentID) -> URL {
        componentsDirectory.appendingPathComponent(id.rawValue, isDirectory: true)
    }

    func configDirectory(_ id: ComponentID) -> URL {
        componentRoot(id).appendingPathComponent("config", isDirectory: true)
    }

    func dataDirectory(_ id: ComponentID) -> URL {
        componentRoot(id).appendingPathComponent("data", isDirectory: true)
    }

    func cacheDirectory(_ id: ComponentID) -> URL {
        componentRoot(id).appendingPathComponent("cache", isDirectory: true)
    }

    func logFile(_ id: ComponentID) -> URL {
        logs.appendingPathComponent("\(id.rawValue).log")
    }

    func runtimeDirectory(_ id: ComponentID, version: String) -> URL {
        runtimeDirectory
            .appendingPathComponent(id.rawValue, isDirectory: true)
            .appendingPathComponent(version, isDirectory: true)
    }

    func backupDirectory(_ id: ComponentID, timestamp: Date) -> URL {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let stamp = formatter.string(from: timestamp)
            .replacingOccurrences(of: ":", with: "-")
        return backupsDirectory
            .appendingPathComponent(id.rawValue, isDirectory: true)
            .appendingPathComponent(stamp, isDirectory: true)
    }

    /// Пути, которые никогда не должны указывать внутрь app bundle.
    var statePaths: [URL] {
        [applicationSupport, logs, caches] + [media, downloads].compactMap { $0 }
    }

    func createBaseDirectories() throws {
        let fileManager = FileManager.default
        let directories = [
            applicationSupport,
            logs,
            caches,
            stateDirectory,
            runtimeDirectory,
            componentsDirectory,
            backupsDirectory,
        ]
        for directory in directories {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
    }

    func createComponentDirectories(_ id: ComponentID) throws {
        let fileManager = FileManager.default
        for directory in [
            componentRoot(id),
            configDirectory(id),
            dataDirectory(id),
            cacheDirectory(id),
        ] {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
    }

    /// Проверяет, что каталог существует (или может быть создан) и доступен
    /// на запись — для этого реально создаётся и удаляется пробный файл.
    func validateWritableDirectory(
        _ url: URL,
        createIfNeeded: Bool = true
    ) throws {
        try Self.validateWritableDirectory(url, createIfNeeded: createIfNeeded)
    }

    static func validateWritableDirectory(
        _ url: URL,
        createIfNeeded: Bool = true
    ) throws {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false

        if !fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard createIfNeeded else {
                throw MediaStackError.permissionDenied(path: url.path)
            }
            do {
                try fileManager.createDirectory(
                    at: url,
                    withIntermediateDirectories: true
                )
            } catch {
                throw MediaStackError.permissionDenied(path: url.path)
            }
        } else if !isDirectory.boolValue {
            throw MediaStackError.permissionDenied(path: url.path)
        }

        let probe = url.appendingPathComponent(
            ".mediastack-write-probe-\(UUID().uuidString)"
        )
        guard fileManager.createFile(atPath: probe.path, contents: Data()) else {
            throw MediaStackError.permissionDenied(path: url.path)
        }
        do {
            try fileManager.removeItem(at: probe)
        } catch {
            throw MediaStackError.permissionDenied(path: url.path)
        }
    }

    /// `true`, если `url` — это сам bundle или путь внутри него. Сначала
    /// разрешаются симлинки, чтобы через ссылку нельзя было протащить
    /// состояние внутрь bundle.
    func isInsideBundle(_ url: URL, bundleURL: URL) -> Bool {
        let resolvedURL = url.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedBundle = bundleURL.resolvingSymlinksInPath()
            .standardizedFileURL.path
        if resolvedURL == resolvedBundle { return true }
        return resolvedURL.hasPrefix(resolvedBundle + "/")
    }

    /// Бросает ошибку, если какой-либо путь состояния указывает внутрь app bundle.
    func validateStateIsOutsideBundle(bundleURL: URL) throws {
        for path in statePaths where isInsideBundle(path, bundleURL: bundleURL) {
            throw MediaStackError.permissionDenied(path: path.path)
        }
    }
}
