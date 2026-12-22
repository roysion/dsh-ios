import Foundation

/// A lossless JSON value.
///
/// Every DSH wire message is JSON, but the client cannot generate a Swift type
/// for every payload: forwarded Host events, `session/follow` durable events and
/// approval waterfalls all carry shapes the Host may extend in a minor release.
/// `JSONValue` keeps those payloads verbatim while typed models decode only the
/// fields this client understands.
///
/// Design notes:
/// * `Double` is the only numeric case (JSON has one number type). Use
///   `intValue` to read an integral number; integral values are re-encoded as
///   integers so ids and `seq` never round-trip as `1.0`.
/// * The enum is a value type with only `Sendable` payloads, so it crosses
///   actors and `AsyncStream`s without locks.
/// * Dictionary and array literals are available, so request arguments read like
///   the JSON they become:
///   `let args: [String: JSONValue] = ["request": ["sessionId": .string(id)]]`.
public enum JSONValue: Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

// MARK: - Construction

public extension JSONValue {
    init(_ value: Bool) { self = .bool(value) }
    init(_ value: Int) { self = .number(Double(value)) }
    init(_ value: Int64) { self = .number(Double(value)) }
    init(_ value: Double) { self = .number(value) }
    init(_ value: String) { self = .string(value) }
    init(_ value: [JSONValue]) { self = .array(value) }
    init(_ value: [String: JSONValue]) { self = .object(value) }

    /// Builds an object while dropping absent (`nil`) members.
    ///
    /// Wire arguments are full of optional fields that must be omitted rather
    /// than sent as `null` (gateway argument validation rejects extra fields).
    static func object(compact pairs: [(String, JSONValue?)]) -> JSONValue {
        var storage: [String: JSONValue] = [:]
        storage.reserveCapacity(pairs.count)
        for (key, value) in pairs {
            if let value { storage[key] = value }
        }
        return .object(storage)
    }

    /// An empty JSON object.
    static var emptyObject: JSONValue { .object([:]) }

    /// Whether this value is `.null`.
    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    /// Whether this value is a JSON object.
    var isObject: Bool {
        if case .object = self { return true }
        return false
    }

    /// Whether this value is a JSON array.
    var isArray: Bool {
        if case .array = self { return true }
        return false
    }
}

// MARK: - Literals

extension JSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
}

extension JSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .number(value) }
}

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        var storage: [String: JSONValue] = [:]
        storage.reserveCapacity(elements.count)
        for (key, value) in elements { storage[key] = value }
        self = .object(storage)
    }
}

// MARK: - Access

public extension JSONValue {
    /// Reads a member of an object, or `nil` for any other case.
    subscript(key: String) -> JSONValue? {
        get {
            guard case .object(let storage) = self else { return nil }
            return storage[key]
        }
        set {
            guard case .object(var storage) = self else { return }
            storage[key] = newValue
            self = .object(storage)
        }
    }

    /// Reads an element of an array, or `nil` for any other case.
    subscript(index: Int) -> JSONValue? {
        get {
            guard case .array(let values) = self, values.indices.contains(index) else { return nil }
            return values[index]
        }
        set {
            guard case .array(var values) = self, values.indices.contains(index) else { return }
            if let newValue {
                values[index] = newValue
            } else {
                values.remove(at: index)
            }
            self = .array(values)
        }
    }

    /// Walks a chain of object keys, returning `nil` as soon as a step is absent.
    func value(at path: [String]) -> JSONValue? {
        var current: JSONValue = self
        for key in path {
            guard let next = current[key] else { return nil }
            current = next
        }
        return current
    }

    /// Reads an object member through a chain of keys.
    func value(at path: String...) -> JSONValue? { value(at: path) }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var doubleValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    /// The number as an integer, only when it is integral.
    var intValue: Int? {
        guard case .number(let value) = self else { return nil }
        return Int(exactly: value)
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    /// Number of object members or array elements; `0` for every other case.
    var count: Int {
        switch self {
        case .array(let values): return values.count
        case .object(let storage): return storage.count
        default: return 0
        }
    }

    /// Every object member sorted by key, for stable iteration.
    var sortedMembers: [(key: String, value: JSONValue)] {
        guard case .object(let storage) = self else { return [] }
        return storage.sorted { $0.key < $1.key }.map { (key: $0.key, value: $0.value) }
    }
}

// MARK: - Typed accessors

public extension JSONValue {
    /// String member of an object, or `nil`.
    func string(_ key: String) -> String? { self[key]?.stringValue }

    /// Integral number member of an object, or `nil`.
    func int(_ key: String) -> Int? { self[key]?.intValue }

    /// Boolean member of an object, or `nil`.
    func bool(_ key: String) -> Bool? { self[key]?.boolValue }

    /// Epoch-millisecond member of an object decoded as a `Date`.
    func date(_ key: String) -> Date? {
        guard let milliseconds = self[key]?.doubleValue else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1000)
    }

    /// Object member of an object, or `nil`.
    func object(_ key: String) -> [String: JSONValue]? { self[key]?.objectValue }

    /// Array member of an object, or `nil`.
    func array(_ key: String) -> [JSONValue]? { self[key]?.arrayValue }
}

// MARK: - Member tables

/// The same conveniences when the JSON object has already been unwrapped into a
/// plain member table, which is what most call sites hold after `objectValue`.
public extension Dictionary where Key == String, Value == JSONValue {
    /// Every member sorted by key, for stable iteration.
    var sortedMembers: [(key: String, value: JSONValue)] { sorted { $0.key < $1.key } }

    /// Epoch-millisecond member decoded as a `Date`.
    func date(_ key: String) -> Date? {
        guard let milliseconds = self[key]?.doubleValue else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1000)
    }

    /// String member, or `nil`.
    func string(_ key: String) -> String? { self[key]?.stringValue }
}

// MARK: - Codable

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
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
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Unsupported JSON value"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .number(let value):
            if let integer = Int(exactly: value) {
                try container.encode(integer)
            } else {
                try container.encode(value)
            }
        case .string(let value):
            try container.encode(value)
        case .array(let values):
            try container.encode(values)
        case .object(let storage):
            try container.encode(storage)
        }
    }
}

// MARK: - Coding helpers

public extension JSONValue {
    /// Encodes this value as UTF-8 JSON.
    func encodedData(pretty: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        if pretty {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        }
        return try encoder.encode(self)
    }

    /// Encodes this value as a JSON string.
    func encodedString() throws -> String {
        let data = try encodedData()
        return String(decoding: data, as: UTF8.self)
    }

    /// Decodes a JSON document into a `JSONValue`.
    static func decode(from data: Data) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// Decodes a JSON string into a `JSONValue`.
    static func decode(from string: String) throws -> JSONValue {
        guard let data = string.data(using: .utf8) else {
            throw DshError(code: DshError.Code.invalidJSON, message: "JSON text is not UTF-8")
        }
        return try decode(from: data)
    }

    /// Re-decodes this value as a typed model.
    ///
    /// Wire payloads are already JSON, so the value is re-encoded and decoded
    /// through `JSONDecoder`; that keeps every typed model a plain `Decodable`
    /// and lets `T == JSONValue` pass through untouched.
    func decode<T: Decodable>(as type: T.Type) throws -> T {
        if let value = self as? T { return value }
        let data: Data
        do {
            data = try JSONEncoder().encode(self)
        } catch {
            throw DshError(
                code: DshError.Code.protocolInvalidResponse,
                message: "could not re-encode JSON for \(T.self): \(error)")
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw DshError(
                code: DshError.Code.protocolInvalidResponse,
                message: "could not decode \(T.self): \(error)")
        }
    }
}

// MARK: - Description

extension JSONValue: CustomStringConvertible {
    public var description: String {
        if let text = try? encodedString() { return text }
        return "<unencodable JSON>"
    }
}

// MARK: - Convenience

public extension JSONValue {
    /// The string at `key`, else the key itself — for lenient id reads.
    func stringOrKey(_ key: String) -> String {
        string(key) ?? key
    }
}
