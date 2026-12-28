import Foundation

/// A decoded JSON value. Every document and command the bridge reads (Orca's `worktree ps`, the usage API, GraphQL,
/// prompts.json, wifi.json, a `/api/cmd` body) arrives as `JSON`, because core.lua checks types at run time the way
/// Lua does (`type(x) == "table"`, `tonumber(x)`). Outputs are typed `Encodable` structs instead; their nil fields
/// are left out of the JSON, as `hs.json.encode` leaves out nil table fields.
public enum JSON: Sendable, Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSON])
    case object([String: JSON])
}

// MARK: - Lua-style access

extension JSON {
    /// The value under `key`, or nil when this is not an object, the key is missing, or the value is null
    /// (Lua sees a JSON null as a missing field).
    public subscript(key: String) -> JSON? {
        guard case .object(let fields) = self, let value = fields[key], value != .null else { return nil }
        return value
    }

    /// The element at a 0-based `index` of an array, or nil.
    public subscript(index: Int) -> JSON? {
        guard case .array(let items) = self, items.indices.contains(index), items[index] != .null else { return nil }
        return items[index]
    }

    /// The text when this is a JSON string, else nil.
    public var string: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    /// The value when this is a JSON boolean, else nil.
    public var bool: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    /// The number when this is a JSON number (Lua `type(x) == "number"`).
    public var number: Double? {
        if case .number(let n) = self { return n }
        return nil
    }

    /// Lua `type(x) == "table"`: an array or an object.
    public var isTable: Bool {
        switch self {
        case .array, .object: return true
        default: return false
        }
    }

    /// Lua `ipairs(x)`: an array's elements up to the first null; nothing for any other value.
    public var luaItems: [JSON] {
        guard case .array(let items) = self else { return [] }
        if let firstNull = items.firstIndex(of: .null) { return Array(items[..<firstNull]) }
        return items
    }

    /// Lua `#x` for a table: an array's length up to the first null; 0 for an object (its keys are strings).
    public var luaLength: Int { luaItems.count }

    /// Lua `tonumber(x)`: a number, or a string that reads as one; nil otherwise.
    public var luaNumber: Double? {
        switch self {
        case .number(let n): return n
        case .string(let s): return Lua.toNumber(s)
        default: return nil
        }
    }
}

extension Optional where Wrapped == JSON {
    /// Lua truthiness: anything but nil and false (a JSON null is nil).
    public var isTruthy: Bool {
        switch self {
        case .none, .some(.null), .some(.bool(false)): return false
        default: return true
        }
    }

    /// Lua `tonumber(x)` for an optional value.
    public var luaNumber: Double? { self?.luaNumber }

    /// Lua `x == true`.
    public var isTrue: Bool { self == .bool(true) }
}

// MARK: - Literals

extension JSON: ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JSON...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSON)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

// MARK: - Codable

extension JSON: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? container.decode(Double.self) {
            self = .number(n)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let a = try? container.decode([JSON].self) {
            self = .array(a)
        } else {
            self = .object(try container.decode([String: JSON].self))
        }
    }

    /// Whole numbers are written without a fraction ("1000", not "1000.0"), as Lua integers are.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .number(let n):
            if let whole = Lua.integer(n) { try container.encode(whole) } else { try container.encode(n) }
        case .string(let s): try container.encode(s)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        }
    }
}
