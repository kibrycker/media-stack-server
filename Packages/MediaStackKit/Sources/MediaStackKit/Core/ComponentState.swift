import Foundation

/// Наблюдаемое состояние жизненного цикла компонента под управлением
/// супервизора.
enum ComponentState: String, Codable, Sendable, CaseIterable {
    case disabled
    case stopped
    case starting
    case running
    case stopping
    case crashed
    case unavailable

    var isRunning: Bool { self == .running }
    var isTransitional: Bool { self == .starting || self == .stopping }
}

/// Снимок компонента, как он показывается в UI и используется интеграциями.
struct ComponentStatus: Sendable, Equatable {
    var id: ComponentID
    var state: ComponentState
    var port: Int?
    var version: String?
    var error: String?
    var pid: pid_t?
    var startedAt: Date?
    var lastExitCode: Int32?

    init(
        id: ComponentID,
        state: ComponentState = .stopped,
        port: Int? = nil,
        version: String? = nil,
        error: String? = nil,
        pid: pid_t? = nil,
        startedAt: Date? = nil,
        lastExitCode: Int32? = nil
    ) {
        self.id = id
        self.state = state
        self.port = port
        self.version = version
        self.error = error
        self.pid = pid
        self.startedAt = startedAt
        self.lastExitCode = lastExitCode
    }
}
