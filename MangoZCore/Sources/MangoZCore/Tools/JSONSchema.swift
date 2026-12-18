import Foundation

/// 工具参数用的最小 JSON Schema 值型 + 校验器（不引第三方依赖）。
///
/// 支持的关键字：`type`（object / string / integer / number / boolean / array）、`properties`、
/// `required`、`additionalProperties`（只认 `false`：多给未知参数就拒）、`enum`、
/// `minLength` / `maxLength`、`minimum` / `maximum`、`items`、`minItems` / `maxItems`。
/// 其余关键字（`description` 等）原样随 schema 发出去、校验时忽略。
///
/// 校验只做「参数形状」——查名字 / 定 effect / 过 PathGate / 出卡都在 `ToolExecutor`（P3.3）。
public struct JSONSchema: Equatable, Sendable {
    public let raw: JSONValue

    public init(_ raw: JSONValue) {
        self.raw = raw
    }

    public var json: JSONValue { raw }

    /// 空对象参数（`{}` 也合法）。
    public static let emptyObject = JSONSchema.object(properties: [:], required: [])

    /// 任意字段的对象（例如第三方 args 透传）：只要求是 object。
    public static let anyObject = JSONSchema(.object(["type": .string("object")]))

    // MARK: - 构造器

    public static func object(
        properties: [String: JSONSchema] = [:],
        required: [String] = [],
        additionalProperties: Bool = false,
        description: String? = nil
    ) -> JSONSchema {
        var object: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(properties.mapValues(\.raw)),
            "additionalProperties": .bool(additionalProperties),
        ]
        if !required.isEmpty {
            object["required"] = .array(required.map { .string($0) })
        }
        if let description {
            object["description"] = .string(description)
        }
        return JSONSchema(.object(object))
    }

    public static func string(
        `enum` values: [String]? = nil,
        minLength: Int? = nil,
        maxLength: Int? = nil,
        description: String? = nil
    ) -> JSONSchema {
        var object: [String: JSONValue] = ["type": .string("string")]
        if let values {
            object["enum"] = .array(values.map { .string($0) })
        }
        if let minLength {
            object["minLength"] = .int(Int64(minLength))
        }
        if let maxLength {
            object["maxLength"] = .int(Int64(maxLength))
        }
        if let description {
            object["description"] = .string(description)
        }
        return JSONSchema(.object(object))
    }

    public static func integer(
        minimum: Int? = nil,
        maximum: Int? = nil,
        description: String? = nil
    ) -> JSONSchema {
        var object: [String: JSONValue] = ["type": .string("integer")]
        if let minimum {
            object["minimum"] = .int(Int64(minimum))
        }
        if let maximum {
            object["maximum"] = .int(Int64(maximum))
        }
        if let description {
            object["description"] = .string(description)
        }
        return JSONSchema(.object(object))
    }

    public static func number(description: String? = nil) -> JSONSchema {
        var object: [String: JSONValue] = ["type": .string("number")]
        if let description {
            object["description"] = .string(description)
        }
        return JSONSchema(.object(object))
    }

    public static func boolean(description: String? = nil) -> JSONSchema {
        var object: [String: JSONValue] = ["type": .string("boolean")]
        if let description {
            object["description"] = .string(description)
        }
        return JSONSchema(.object(object))
    }

    public static func array(
        items: JSONSchema,
        minItems: Int? = nil,
        maxItems: Int? = nil,
        description: String? = nil
    ) -> JSONSchema {
        var object: [String: JSONValue] = [
            "type": .string("array"),
            "items": items.raw,
        ]
        if let minItems {
            object["minItems"] = .int(Int64(minItems))
        }
        if let maxItems {
            object["maxItems"] = .int(Int64(maxItems))
        }
        if let description {
            object["description"] = .string(description)
        }
        return JSONSchema(.object(object))
    }

    // MARK: - 启动校验（schema 本身合不合法）

    private static let validTypes: Set<String> = ["object", "array", "string", "integer", "number", "boolean"]

    /// `[]` = 合法；否则是结构问题（根必须是 `{"type":"object"}` 的工具参数 schema）。
    public func lint() -> [String] {
        guard case .object(let root) = raw else {
            return ["schema 必须是对象"]
        }
        guard root["type"]?.stringValue == "object" else {
            return ["schema 根 type 必须是 object"]
        }
        var issues: [String] = []
        let properties = root["properties"]?.objectValue ?? [:]
        for key in properties.keys.sorted() {
            guard case .object(let prop)? = properties[key] else {
                issues.append("schema 属性 \(key) 必须是对象")
                continue
            }
            guard let type = prop["type"]?.stringValue, Self.validTypes.contains(type) else {
                issues.append("schema 属性 \(key) 缺类型或类型非法")
                continue
            }
            if type == "array" {
                guard case .object(let items)? = prop["items"],
                      let itemType = items["type"]?.stringValue,
                      Self.validTypes.contains(itemType) else {
                    issues.append("schema 属性 \(key) 的 items 缺类型或类型非法")
                    continue
                }
            }
            if let values = prop["enum"]?.arrayValue, values.isEmpty {
                issues.append("schema 属性 \(key) 的 enum 不能为空")
            }
        }
        if let required = root["required"]?.arrayValue?.compactMap(\.stringValue) {
            for key in required where properties[key] == nil {
                issues.append("schema required 里的 \(key) 不在 properties 里")
            }
        }
        return issues
    }

    // MARK: - 校验

    /// `nil` = 通过；否则是一句能直接回给模型的短因（中文）。
    public static func validate(_ value: JSONValue, against schema: JSONSchema) -> String? {
        validateValue(value, schema.raw, path: nil)
    }

    private static func prefixed(_ path: String?, _ message: String) -> String {
        guard let path else {
            if message.hasPrefix("缺少必填参数") || message.hasPrefix("多出未知参数") {
                return message
            }
            return message.hasPrefix("应") ? "参数" + message : "参数 " + message
        }
        return "参数 \(path) " + message
    }

    private static func validateValue(_ value: JSONValue, _ schema: JSONValue, path: String?) -> String? {
        // 1. type
        if let type = schema["type"]?.stringValue, !matches(type: type, value: value) {
            return prefixed(path, "应为 \(type)")
        }
        // 2. enum
        if let values = schema["enum"]?.arrayValue, !values.contains(value) {
            let shown = value.stringValue ?? "\(value)"
            return prefixed(path, "取值不在允许列表：\(shown)")
        }
        switch value {
        case .string(let text):
            if let minLength = schema["minLength"]?.intValue, text.count < minLength {
                return prefixed(path, "太短（至少 \(minLength) 字）")
            }
            if let maxLength = schema["maxLength"]?.intValue, text.count > maxLength {
                return prefixed(path, "太长（最多 \(maxLength) 字）")
            }
        case .int(let number):
            if let error = checkNumeric(number, schema: schema, path: path) { return error }
        case .double(let number):
            if let error = checkNumeric(number, schema: schema, path: path) { return error }
        case .object(let object):
            let properties = schema["properties"]?.objectValue ?? [:]
            if let required = schema["required"]?.arrayValue?.compactMap(\.stringValue) {
                for key in required where object[key] == nil {
                    return prefixed(path, "缺少必填参数：\(key)")
                }
            }
            for key in properties.keys.sorted() {
                guard let item = object[key] else { continue }
                let childPath = path.map { "\($0).\(key)" } ?? key
                if let error = validateValue(item, properties[key]!, path: childPath) {
                    return error
                }
            }
            if schema["additionalProperties"]?.boolValue == false {
                for key in object.keys.sorted() where properties[key] == nil {
                    return prefixed(path, "多出未知参数：\(key)")
                }
            }
        case .array(let items):
            if let minItems = schema["minItems"]?.intValue, items.count < minItems {
                return prefixed(path, "至少 \(minItems) 项")
            }
            if let maxItems = schema["maxItems"]?.intValue, items.count > maxItems {
                return prefixed(path, "最多 \(maxItems) 项")
            }
            if let itemSchema = schema["items"] {
                for (index, item) in items.enumerated() {
                    if let error = validateValue(item, itemSchema, path: nil) {
                        let label: String
                        if let path, !path.isEmpty {
                            label = "\(path) 第 \(index + 1) 项"
                        } else {
                            label = "第 \(index + 1) 项"
                        }
                        return "参数 \(label)：\(error)"
                    }
                }
            }
        default:
            break
        }
        return nil
    }

    private static func matches(type: String, value: JSONValue) -> Bool {
        switch type {
        case "object": if case .object = value { return true }
        case "array": if case .array = value { return true }
        case "string": if case .string = value { return true }
        case "boolean": if case .bool = value { return true }
        case "integer":
            switch value {
            case .int: return true
            case .double(let d): return d.rounded() == d && abs(d) < 9e15
            default: break
            }
        case "number":
            switch value {
            case .int, .double: return true
            default: break
            }
        default:
            return true
        }
        return false
    }

    private static func checkNumeric(_ number: Double, schema: JSONValue, path: String?) -> String? {
        if let minimum = schema["minimum"]?.intValue, number < Double(minimum) {
            return prefixed(path, "小于下限 \(minimum)")
        }
        if let maximum = schema["maximum"]?.intValue, number > Double(maximum) {
            return prefixed(path, "大于上限 \(maximum)")
        }
        return nil
    }

    private static func checkNumeric(_ number: Int64, schema: JSONValue, path: String?) -> String? {
        checkNumeric(Double(number), schema: schema, path: path)
    }
}
