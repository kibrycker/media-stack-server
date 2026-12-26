import Foundation

/// Проверенный неизменяемый каталог компонентов. Единый источник истины
/// для UI, супервизора, провижининга, интеграций и обновлений.
struct ComponentCatalog: Sendable {
    static let supportedSchemaVersion = 1

    let schemaVersion: Int
    let components: [ComponentManifest]
    private let byID: [ComponentID: ComponentManifest]
    private let startSequence: [ComponentID]

    init(file: ComponentCatalogFile) throws {
        let issues = CatalogValidator.validate(file)
        guard issues.isEmpty else {
            throw CatalogValidationError(issues: issues)
        }

        schemaVersion = file.schemaVersion
        components = file.components
        byID = Dictionary(
            uniqueKeysWithValues: file.components.map { (ComponentID($0.id), $0) }
        )
        startSequence = CatalogValidator.startOrder(for: file.components)
    }

    static func decode(_ data: Data) throws -> ComponentCatalog {
        let file: ComponentCatalogFile
        do {
            file = try JSONDecoder().decode(ComponentCatalogFile.self, from: data)
        } catch {
            throw CatalogValidationError(
                issues: [CatalogIssue(message: MSLocalization.text(
                    "Не удалось разобрать манифест: \(error)",
                    "Failed to parse the manifest: \(error)"
                ))]
            )
        }
        return try ComponentCatalog(file: file)
    }

    static func load(from url: URL) throws -> ComponentCatalog {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw CatalogValidationError(
                issues: [CatalogIssue(message: MSLocalization.text(
                    "Не удалось прочитать \(url.path): \(error)",
                    "Failed to read \(url.path): \(error)"
                ))]
            )
        }
        return try decode(data)
    }

    func manifest(for id: ComponentID) -> ComponentManifest? {
        byID[id]
    }

    func contains(_ id: ComponentID) -> Bool {
        byID[id] != nil
    }

    var ids: [ComponentID] { components.map(\.componentID) }

    /// Сначала зависимости; независимые компоненты сохраняют порядок манифеста.
    var startOrder: [ComponentID] { startSequence }

    /// Обратный порядок к `startOrder`: зависящие останавливаются раньше
    /// своих зависимостей.
    var stopOrder: [ComponentID] { startSequence.reversed() }

    func directDependencies(of id: ComponentID) -> [ComponentID] {
        (byID[id]?.dependsOn ?? []).map { ComponentID($0) }
    }

    func directDependents(of id: ComponentID) -> [ComponentID] {
        components
            .filter { $0.dependsOn.contains(id.rawValue) }
            .map(\.componentID)
    }

    /// Все компоненты, которые напрямую или косвенно зависят от `id`.
    func transitiveDependents(of id: ComponentID) -> [ComponentID] {
        var visited: Set<ComponentID> = []
        var queue = directDependents(of: id)
        while let next = queue.popLast() {
            guard visited.insert(next).inserted else { continue }
            queue.append(contentsOf: directDependents(of: next))
        }
        return Array(visited)
    }

    func isDependency(_ candidate: ComponentID, of id: ComponentID) -> Bool {
        transitiveDependents(of: candidate).contains(id)
    }
}

enum CatalogValidator {
    static func validate(_ file: ComponentCatalogFile) -> [CatalogIssue] {
        var issues: [CatalogIssue] = []

        if file.schemaVersion != ComponentCatalog.supportedSchemaVersion {
            issues.append(
                CatalogIssue(
                    message: MSLocalization.text(
                        "Неподдерживаемая версия схемы \(file.schemaVersion), "
                            + "ожидается \(ComponentCatalog.supportedSchemaVersion)",
                        "Unsupported schema version \(file.schemaVersion), "
                            + "expected \(ComponentCatalog.supportedSchemaVersion)"
                    )
                )
            )
        }
        if file.components.isEmpty {
            issues.append(CatalogIssue(message: MSLocalization.text(
                        "Манифест не содержит компонентов",
                        "The manifest contains no components"
                    )))
        }

        var seenIDs: Set<String> = []
        var seenPorts: [Int: String] = [:]

        for component in file.components {
            let name = component.id.isEmpty ? "<без id>" : component.id
            if component.id.trimmingCharacters(in: .whitespaces).isEmpty {
                issues.append(CatalogIssue(message: MSLocalization.text("Пустой id компонента", "Empty component id")))
            }
            if !seenIDs.insert(component.id).inserted {
                issues.append(CatalogIssue(component: name, message: MSLocalization.text("Повторяющийся id", "Duplicate id")))
            }
            if component.displayName.trimmingCharacters(in: .whitespaces).isEmpty {
                issues.append(CatalogIssue(component: name, message: MSLocalization.text("Пустое displayName", "Empty displayName")))
            }
            if component.version.trimmingCharacters(in: .whitespaces).isEmpty {
                issues.append(CatalogIssue(component: name, message: MSLocalization.text("Пустая версия", "Empty version")))
            }
            if component.directory.trimmingCharacters(in: .whitespaces).isEmpty {
                issues.append(CatalogIssue(component: name, message: MSLocalization.text("Пустой directory", "Empty directory")))
            }
            if component.executable.trimmingCharacters(in: .whitespaces).isEmpty {
                issues.append(CatalogIssue(component: name, message: MSLocalization.text("Пустой executable", "Empty executable")))
            }
            if component.license.trimmingCharacters(in: .whitespaces).isEmpty {
                issues.append(CatalogIssue(component: name, message: MSLocalization.text("Не указана лицензия", "License is missing")))
            }
            if Port(component.defaultPort) == nil {
                issues.append(
                    CatalogIssue(
                        component: name,
                        message: MSLocalization.text(
                            "Порт \(component.defaultPort) вне диапазона 1...65535",
                            "Port \(component.defaultPort) is outside 1...65535"
                        )
                    )
                )
            } else if let owner = seenPorts[component.defaultPort] {
                issues.append(
                    CatalogIssue(
                        component: name,
                        message: MSLocalization.text(
                            "Порт \(component.defaultPort) уже занят компонентом \(owner)",
                            "Port \(component.defaultPort) is already used by \(owner)"
                        )
                    )
                )
            } else {
                seenPorts[component.defaultPort] = name
            }

            issues.append(contentsOf: validateHealth(component.health, name: name))

            if component.dependsOn.contains(component.id) {
                issues.append(
                    CatalogIssue(component: name, message: MSLocalization.text(
                            "Компонент зависит от себя",
                            "A component depends on itself"
                        ))
                )
            }
            for dependency in component.dependsOn
            where !file.components.contains(where: { $0.id == dependency }) {
                issues.append(
                    CatalogIssue(
                        component: name,
                        message: MSLocalization.text(
                            "Неизвестная зависимость \(dependency)",
                            "Unknown dependency \(dependency)"
                        )
                    )
                )
            }
        }

        let ids = Set(file.components.map(\.id))
        guard seenIDs.count == file.components.count else {
            return issues
        }
        let order = startOrder(for: file.components)
        if order.count != ids.count {
            let missing = ids.subtracting(order.map(\.rawValue)).sorted()
            issues.append(
                CatalogIssue(
                    message: MSLocalization.text(
                        "Циклическая зависимость между компонентами: ",
                        "Circular dependency between components: "
                    ) + missing.joined(separator: ", ")
                )
            )
        }

        return issues
    }

    private static func validateHealth(_ health: HealthCheck, name: String) -> [CatalogIssue] {
        var issues: [CatalogIssue] = []
        if health.timeoutSeconds <= 0 {
            issues.append(
                CatalogIssue(component: name, message: MSLocalization.text(
                        "Таймаут проверки готовности должен быть > 0",
                        "Readiness timeout must be > 0"
                    ))
            )
        }
        if health.intervalSeconds <= 0 {
            issues.append(
                CatalogIssue(component: name, message: MSLocalization.text(
                        "Интервал проверки готовности должен быть > 0",
                        "Readiness interval must be > 0"
                    ))
            )
        }
        if health.intervalSeconds > health.timeoutSeconds {
            issues.append(
                CatalogIssue(
                    component: name,
                    message: MSLocalization.text(
                        "Интервал проверки больше таймаута готовности",
                        "Check interval exceeds the readiness timeout"
                    )
                )
            )
        }
        switch health.kind {
        case .http:
            guard let path = health.path, path.hasPrefix("/") else {
                issues.append(
                    CatalogIssue(
                        component: name,
                        message: MSLocalization.text(
                            "HTTP-проверка требует path, начинающийся с /",
                            "HTTP health check requires a path starting with /"
                        )
                    )
                )
                return issues
            }
            if !(100...599).contains(health.expectedStatus) {
                issues.append(
                    CatalogIssue(
                        component: name,
                        message: MSLocalization.text(
                            "Некорректный ожидаемый HTTP-статус \(health.expectedStatus)",
                            "Invalid expected HTTP status \(health.expectedStatus)"
                        )
                    )
                )
            }
            for status in health.acceptStatuses where !(100...599).contains(status) {
                issues.append(
                    CatalogIssue(
                        component: name,
                        message: MSLocalization.text(
                            "Некорректный принимаемый HTTP-статус \(status)",
                            "Invalid accepted HTTP status \(status)"
                        )
                    )
                )
            }
        case .tcp:
            break
        case .command:
            break
        }
        return issues
    }

    /// Детерминированная топологическая сортировка Кана. Независимые
    /// компоненты сохраняют порядок манифеста.
    static func startOrder(for components: [ComponentManifest]) -> [ComponentID] {
        let ids = components.map(\.id)
        var indexByID: [String: Int] = [:]
        for (index, id) in ids.enumerated() { indexByID[id] = index }

        var indegree = Dictionary(uniqueKeysWithValues: ids.map { ($0, 0) })
        var dependents: [String: [String]] = [:]

        for component in components {
            for dependency in component.dependsOn where indexByID[dependency] != nil {
                indegree[component.id, default: 0] += 1
                dependents[dependency, default: []].append(component.id)
            }
        }

        var ready = ids.filter { indegree[$0] == 0 }
        ready.sort { (indexByID[$0] ?? 0) < (indexByID[$1] ?? 0) }

        var result: [ComponentID] = []
        while !ready.isEmpty {
            let next = ready.removeFirst()
            result.append(ComponentID(next))
            for dependent in dependents[next] ?? [] {
                indegree[dependent, default: 0] -= 1
                if indegree[dependent] == 0 {
                    ready.append(dependent)
                    ready.sort { (indexByID[$0] ?? 0) < (indexByID[$1] ?? 0) }
                }
            }
        }
        return result
    }
}
