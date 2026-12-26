import Foundation

/// Проверенный TCP-порт. Создание не удаётся вне диапазона `1...65535`.
struct Port: Hashable, Codable, Sendable, CustomStringConvertible, Comparable {
    let value: UInt16

    init?(_ rawValue: Int) {
        guard (1...65535).contains(rawValue) else { return nil }
        value = UInt16(rawValue)
    }

    init(_ rawValue: UInt16) {
        precondition(rawValue > 0, "Port 0 is not a usable service port")
        value = rawValue
    }

    var intValue: Int { Int(value) }
    var description: String { String(value) }

    static func < (lhs: Port, rhs: Port) -> Bool { lhs.value < rhs.value }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(Int.self)
        guard let port = Port(raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Port \(raw) is outside 1...65535"
            )
        }
        self = port
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(intValue)
    }
}
