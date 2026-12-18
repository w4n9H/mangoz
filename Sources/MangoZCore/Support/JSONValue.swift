import Foundation

/// 宽松 JSON 值：payload 的公共载体，未知字段靠它忽略、缺失字段靠各 `make` 给默认值。
public enum JSONValue: Equatable, Sendable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else if let o = try? c.decode([String: JSONValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

public extension JSONValue {
    subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var intValue: Int64? {
        switch self {
        case .int(let i): return i
        case .double(let d) where d.rounded() == d && abs(d) < 9e15: return Int64(d)
        default: return nil
        }
    }

    var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    // MARK: 宽松取值（缺字段 → 默认值）

    func string(_ key: String, default def: String = "") -> String {
        self[key]?.stringValue ?? def
    }

    func optionalString(_ key: String) -> String? {
        self[key]?.stringValue
    }

    func int(_ key: String, default def: Int = 0) -> Int {
        Int(self[key]?.intValue ?? Int64(def))
    }

    func optionalInt(_ key: String) -> Int? {
        self[key]?.intValue.map { Int($0) }
    }

    func optionalInt64(_ key: String) -> Int64? {
        self[key]?.intValue
    }

    func bool(_ key: String, default def: Bool = false) -> Bool {
        self[key]?.boolValue ?? def
    }

    func int64Array(_ key: String) -> [Int64] {
        self[key]?.arrayValue?.compactMap(\.intValue) ?? []
    }
}
