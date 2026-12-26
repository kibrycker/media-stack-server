import Foundation

/// Версия компонента, установленная вне подписанного app bundle.
struct ManagedComponentInstallation: Codable, Sendable, Equatable {
    var id: String
    var version: String
    var directory: String
    var executablePath: String
    var installedAt: Date

    var componentID: ComponentID { ComponentID(id) }
}

/// Постоянный реестр версий управляемых компонентов. Bundle остаётся
/// резервным вариантом и никогда не изменяется.
struct ManagedComponentRegistry: Sendable {
    let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func load() throws -> [String: ManagedComponentInstallation] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            [String: ManagedComponentInstallation].self,
            from: Data(contentsOf: fileURL)
        )
    }

    func installation(for id: ComponentID) -> ManagedComponentInstallation? {
        (try? load())?[id.rawValue]
    }

    func save(_ installations: [String: ManagedComponentInstallation]) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(installations).write(to: fileURL, options: .atomic)
    }

    func register(_ installation: ManagedComponentInstallation) throws {
        var all = (try? load()) ?? [:]
        all[installation.id] = installation
        try save(all)
    }

    func remove(_ id: ComponentID) throws {
        var all = (try? load()) ?? [:]
        all.removeValue(forKey: id.rawValue)
        try save(all)
    }
}

enum ManagedInstallError: Error, Equatable, Sendable, LocalizedError {
    case executableNotFound(String)
    case extractionFailed(Int32)
    case unsafeDirectory(String)

    var errorDescription: String? {
        switch self {
        case let .executableNotFound(name):
            return MSLocalization.text(
                "В обновлении нет исполняемого файла \(name).",
                "The update has no executable \(name)."
            )
        case let .extractionFailed(status):
            return MSLocalization.text(
                "Не удалось распаковать обновление (ditto, код \(status)).",
                "Failed to extract the update (ditto, code \(status))."
            )
        case let .unsafeDirectory(path):
            return MSLocalization.text(
                "Некорректный каталог установки: \(path)",
                "Invalid installation directory: \(path)"
            )
        }
    }
}

/// Устанавливает проверенный архив в управляемый слой и регистрирует его.
/// App bundle здесь доступен только для чтения; обновление всегда можно
/// откатить, восстановив предыдущую установку из реестра.
struct ManagedComponentInstaller: @unchecked Sendable {
    let layout: DataLayout
    let registry: ManagedComponentRegistry
    var fileManager: FileManager = .default

    init(layout: DataLayout, registry: ManagedComponentRegistry, fileManager: FileManager = .default) {
        self.layout = layout
        self.registry = registry
        self.fileManager = fileManager
    }

    func install(
        update: ComponentUpdate,
        archive: URL,
        manifest: ComponentManifest
    ) throws -> ManagedComponentInstallation {
        let destination = layout.runtimeDirectory(
            update.componentID,
            version: update.version
        )
        let work = layout.runtimeDirectory
            .appendingPathComponent("install-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: work) }

        try extract(archive: archive, to: work)
        guard let executable = findExecutable(named: manifest.executable, under: work) else {
            throw ManagedInstallError.executableNotFound(manifest.executable)
        }
        let payloadRoot = executable
            .deletingLastPathComponent()

        // Исполняемый файл может находиться во вложенной папке
        // (например, `Radarr/Radarr`); родительская папка становится корнем
        // компонента, чтобы относительные файлы продолжали работать.
        let resolvedRoot = payloadRoot.standardizedFileURL
        guard resolvedRoot.path.hasPrefix(work.standardizedFileURL.path) else {
            throw ManagedInstallError.unsafeDirectory(resolvedRoot.path)
        }

        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try fileManager.moveItem(at: resolvedRoot, to: destination)

        let relativeExecutable = executable.path
            .replacingOccurrences(of: resolvedRoot.path + "/", with: "")
        let installation = ManagedComponentInstallation(
            id: update.id,
            version: update.version,
            directory: destination.path,
            executablePath: destination.appendingPathComponent(relativeExecutable).path,
            installedAt: Date()
        )
        try registry.register(installation)
        return installation
    }

    /// Ищет исполняемый файл из manifest в распакованном содержимом.
    /// Поиск в глубину обходит архивы с одной или несколькими
    /// верхнеуровневыми папками.
    private func findExecutable(named name: String, under root: URL) -> URL? {
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isExecutableKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        for case let url as URL in enumerator
        where url.lastPathComponent == name
            && fileManager.isExecutableFile(atPath: url.path) {
            return url
        }
        return nil
    }

    private func extract(archive: URL, to destination: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, destination.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ManagedInstallError.extractionFailed(process.terminationStatus)
        }
    }
}
