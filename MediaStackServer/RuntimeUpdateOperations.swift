import Foundation

/// Связывает рантайм приложения с координатором обновлений.
///
/// Каждая операция проходит через `ApplicationRuntime`, поэтому обновление
/// использует тот же супервизор, проверки портов и управляемый слой, что и
/// обычный запуск.
struct RuntimeUpdateOperations: UpdateOperations, @unchecked Sendable {
    let runtime: ApplicationRuntime

    func installedVersion(_ id: ComponentID) async -> String? {
        await MainActor.run { runtime.version(for: id) }
    }

    func download(_ update: ComponentUpdate) async throws -> URL {
        try await runtime.downloadUpdate(update)
    }

    func stop(_ id: ComponentID) async throws {
        try await runtime.stopComponent(id)
    }

    func start(_ id: ComponentID) async throws {
        try await runtime.startComponent(id)
    }

    func isHealthy(_ id: ComponentID) async -> Bool {
        await runtime.status(for: id).state.isRunning
    }

    func makeBackup(_ ids: [ComponentID]) async throws -> BackupRecord {
        try await MainActor.run {
            try runtime.createBackup(ids: ids)
        }
    }

    func install(_ update: ComponentUpdate, archive: URL) async throws {
        _ = try await MainActor.run {
            try runtime.install(update: update, archive: archive)
        }
    }

    func restore(_ backup: BackupRecord) async throws {
        try await MainActor.run {
            try runtime.restoreBackup(backup)
        }
    }

    func previousInstallation(_ id: ComponentID) async -> ManagedComponentInstallation? {
        await MainActor.run {
            runtime.managedRegistry?.installation(for: id)
        }
    }

    func restoreInstallation(
        _ id: ComponentID,
        to installation: ManagedComponentInstallation?
    ) async throws {
        try await MainActor.run {
            guard let registry = runtime.managedRegistry else { return }
            if let installation {
                try registry.register(installation)
            } else {
                try registry.remove(id)
            }
        }
    }

    func logPath(_ id: ComponentID) async -> URL? {
        await MainActor.run { runtime.logURL(for: id) }
    }
}
