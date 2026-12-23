import Foundation

/// A typed, `Sendable`, forgiving view over Flickr's JSON.
///
/// Flickr is inconsistent about types — `views` comes back as a string, `ispublic`
/// as an int, `isprimary` as a string "0". Decoding into `Codable` structs means
/// fighting that on every field, so we convert the raw JSON graph into a Sendable
/// value tree and coerce at the point of use.
public enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(_ raw: Any?) {
        switch raw {
        case nil, is NSNull:
            self = .null
        case let value as JSONValue:
            self = value
        case let value as String:
            self = .string(value)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else if number.doubleValue.rounded(.towardZero) == number.doubleValue,
                      let intVal = Int(exactly: number) {
                self = .int(intVal)
            } else {
                self = .double(number.doubleValue)
            }
        case let value as Bool:
            self = .bool(value)
        case let value as Int:
            self = .int(value)
        case let value as Double:
            self = .double(value)
        case let value as [Any]:
            self = .array(value.map(JSONValue.init))
        case let value as [String: Any]:
            self = .object(value.mapValues(JSONValue.init))
        default:
            self = .null
        }
    }

    public init(data: Data) throws {
        let raw = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        self.init(raw)
    }

    public subscript(key: String) -> JSONValue {
        guard case let .object(dict) = self else { return .null }
        return dict[key] ?? .null
    }

    public subscript(index: Int) -> JSONValue {
        guard case let .array(items) = self, items.indices.contains(index) else { return .null }
        return items[index]
    }

    public var exists: Bool {
        if case .null = self { return false }
        return true
    }

    public var array: [JSONValue] {
        guard case let .array(items) = self else { return [] }
        return items
    }

    public var dictionary: [String: JSONValue] {
        guard case let .object(dict) = self else { return [:] }
        return dict
    }

    public var string: String? {
        switch self {
        case let .string(value): return value
        case let .int(value): return String(value)
        case let .double(value): return String(value)
        case let .bool(value): return value ? "1" : "0"
        default: return nil
        }
    }

    public var int: Int? {
        switch self {
        case let .int(value): return value
        case let .double(value): return NumericGuards.safeInt(value)
        case let .string(value): return Int(value) ?? Double(value).flatMap(NumericGuards.safeInt)
        case let .bool(value): return value ? 1 : 0
        default: return nil
        }
    }

    public var double: Double? {
        switch self {
        case let .double(value): return value
        case let .int(value): return Double(value)
        case let .string(value): return Double(value)
        default: return nil
        }
    }

    public var bool: Bool? {
        switch self {
        case let .bool(value): return value
        case let .int(value): return value != 0
        case let .string(value): return value == "1" || value.lowercased() == "true"
        default: return nil
        }
    }

    /// Flickr nests plain text one level deeper as `{"_content": "..."}` in a lot of places.
    public var content: String? {
        if let direct = string { return direct }
        return self["_content"].string
    }
}
