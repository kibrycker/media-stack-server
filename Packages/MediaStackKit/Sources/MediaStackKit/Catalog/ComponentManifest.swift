import Foundation

/// Как проверяется готовность компонента.
struct HealthCheck: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable {
        case http
        case tcp
        case command
    }

    var kind: Kind
    var path: String?
    var expectedStatus: Int
    /// Дополнительные статусы, которые всё ещё считаются «готово».
    /// Применяются, когда эндпоинт готовности отвечает auth challenge
    /// после включения защиты компонента.
    var acceptStatuses: [Int]
    var timeoutSeconds: Double
    var intervalSeconds: Double
    var arguments: [String]
    var expectedOutputPrefix: String?

    init(
        kind: Kind = .http,
        path: String? = nil,
        expectedStatus: Int = 200,
        acceptStatuses: [Int] = [],
        timeoutSeconds: Double = 60,
        intervalSeconds: Double = 2,
        arguments: [String] = [],
        expectedOutputPrefix: String? = nil
    ) {
        self.kind = kind
        self.path = path
        self.expectedStatus = expectedStatus
        self.acceptStatuses = acceptStatuses
        self.timeoutSeconds = timeoutSeconds
        self.intervalSeconds = intervalSeconds
        self.arguments = arguments
        self.expectedOutputPrefix = expectedOutputPrefix
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? .http
        path = try container.decodeIfPresent(String.self, forKey: .path)
        expectedStatus = try container.decodeIfPresent(Int.self, forKey: .expectedStatus) ?? 200
        acceptStatuses = try container.decodeIfPresent([Int].self, forKey: .acceptStatuses) ?? []
        timeoutSeconds = try container.decodeIfPresent(Double.self, forKey: .timeoutSeconds) ?? 60
        intervalSeconds = try container.decodeIfPresent(Double.self, forKey: .intervalSeconds) ?? 2
        arguments = try container.decodeIfPresent([String].self, forKey: .arguments) ?? []
        expectedOutputPrefix = try container.decodeIfPresent(
            String.self,
            forKey: .expectedOutputPrefix
        )
    }

    /// Все статусы, означающие готовность компонента.
    var acceptedStatuses: [Int] {
        [expectedStatus] + acceptStatuses
    }
}

/// Закреплённый артефакт релиза для конвейера релизов и обновлятора.
struct ComponentArtifact: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable {
        case archive
        case binary
        case runtime
    }

    var url: String
    var sha256: String
    var kind: Kind

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decode(String.self, forKey: .url)
        sha256 = try container.decode(String.self, forKey: .sha256)
        kind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? .archive
    }
}

/// Декларативное описание одного серверного компонента.
struct ComponentManifest: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var displayName: String
    var version: String
    /// Каталог компонента внутри `Contents/Resources/Components`.
    var directory: String
    /// Путь к исполняемому файлу относительно `directory`.
    var executable: String
    var arguments: [String]
    var environment: [String: String]
    var defaultPort: Int
    var health: HealthCheck
    var webPath: String?
    var dependsOn: [String]
    var license: String
    var required: Bool
    var artifacts: [ComponentArtifact]
    var runtime: String?

    var componentID: ComponentID { ComponentID(id) }

    init(
        id: String,
        displayName: String,
        version: String,
        directory: String,
        executable: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        defaultPort: Int,
        health: HealthCheck,
        webPath: String? = nil,
        dependsOn: [String] = [],
        license: String,
        required: Bool = true,
        artifacts: [ComponentArtifact] = [],
        runtime: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.version = version
        self.directory = directory
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.defaultPort = defaultPort
        self.health = health
        self.webPath = webPath
        self.dependsOn = dependsOn
        self.license = license
        self.required = required
        self.artifacts = artifacts
        self.runtime = runtime
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        displayName = try container.decode(String.self, forKey: .displayName)
        version = try container.decode(String.self, forKey: .version)
        directory = try container.decode(String.self, forKey: .directory)
        executable = try container.decode(String.self, forKey: .executable)
        arguments = try container.decodeIfPresent([String].self, forKey: .arguments) ?? []
        environment = try container.decodeIfPresent(
            [String: String].self,
            forKey: .environment
        ) ?? [:]
        defaultPort = try container.decode(Int.self, forKey: .defaultPort)
        health = try container.decode(HealthCheck.self, forKey: .health)
        webPath = try container.decodeIfPresent(String.self, forKey: .webPath)
        dependsOn = try container.decodeIfPresent([String].self, forKey: .dependsOn) ?? []
        license = try container.decode(String.self, forKey: .license)
        required = try container.decodeIfPresent(Bool.self, forKey: .required) ?? true
        artifacts = try container.decodeIfPresent(
            [ComponentArtifact].self,
            forKey: .artifacts
        ) ?? []
        runtime = try container.decodeIfPresent(String.self, forKey: .runtime)
    }
}

/// Корневой документ `components.lock.json`.
struct ComponentCatalogFile: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var components: [ComponentManifest]

    init(schemaVersion: Int = 1, components: [ComponentManifest]) {
        self.schemaVersion = schemaVersion
        self.components = components
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        components = try container.decode([ComponentManifest].self, forKey: .components)
    }
}

/// Одна ошибка проверки каталога.
struct CatalogIssue: Sendable, Equatable, CustomStringConvertible {
    let component: String?
    let message: String

    init(component: String? = nil, message: String) {
        self.component = component
        self.message = message
    }

    var description: String {
        if let component { return "\(component): \(message)" }
        return message
    }
}

struct CatalogValidationError: Error, Sendable, Equatable {
    let issues: [CatalogIssue]

    var localizedDescription: String {
        issues.map(\.description).joined(separator: "; ")
    }
}
