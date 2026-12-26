import Foundation

/// Минимальная динамическая модель JSON для общения с API компонентов,
/// нагрузка которых велика и зависит от версии. Декодирование в динамическое
/// значение позволяет приложению переиспользовать собственную схему
/// компонента вместо захардкоживания каждого поля.
enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }

    var objectValue: [String: JSONValue]? {
        if case let .object(value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case let .array(value) = self { return value }
        return nil
    }

    var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case let .number(value): return Int(value)
        case let .string(value): return Int(value)
        default: return nil
        }
    }

    var boolValue: Bool? {
        switch self {
        case let .bool(value): return value
        case let .number(value): return value != 0
        case let .string(value): return ["true", "1", "yes"].contains(value.lowercased())
        default: return nil
        }
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    subscript(key: String) -> JSONValue? {
        get { objectValue?[key] }
        set {
            guard case var .object(values) = self else { return }
            values[key] = newValue
            self = .object(values)
        }
    }
}

extension JSONValue: ExpressibleByStringLiteral {
    init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    init(integerLiteral value: Int) { self = .number(Double(value)) }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByArrayLiteral {
    init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements))
    }
}

extension JSONValue {
    /// Удобный доступ к массиву `fields` ресурсов Servarr.
    func fieldValue(named name: String) -> JSONValue? {
        guard let fields = self["fields"]?.arrayValue else { return nil }
        for field in fields where field["name"]?.stringValue == name {
            return field["value"]
        }
        return nil
    }

    /// Возвращает копию с заменённым полем Servarr; если поля нет — добавляет его.
    func settingField(named name: String, to value: JSONValue) -> JSONValue {
        guard var object = objectValue, var fields = object["fields"]?.arrayValue else {
            return self
        }
        if let index = fields.firstIndex(where: { $0["name"]?.stringValue == name }) {
            fields[index]["value"] = value
        } else {
            fields.append(["name": .string(name), "value": value])
        }
        object["fields"] = .array(fields)
        return .object(object)
    }
}

/// Статический снимок записи схемы API компонента с предзаполненными
/// изменяемыми частями. Держит динамическую обработку JSON в одном месте.
struct APISchemaTemplate: Sendable {
    let name: String
    let implementation: String
    let fields: [String: JSONValue]
    let raw: JSONValue

    init?(_ resource: JSONValue, implementation: String) {
        guard let object = resource.objectValue,
              object["implementation"]?.stringValue == implementation,
              let fieldsArray = object["fields"]?.arrayValue else { return nil }
        self.implementation = implementation
        self.name = implementation
        var values: [String: JSONValue] = [:]
        for field in fieldsArray {
            guard let name = field["name"]?.stringValue else { continue }
            values[name] = field["value"]
        }
        self.fields = values
        self.raw = resource
    }

    func rendered(_ overrides: [String: JSONValue]) -> JSONValue {
        var resource = raw
        for (name, value) in overrides {
            resource = resource.settingField(named: name, to: value)
        }
        return resource
    }
}
