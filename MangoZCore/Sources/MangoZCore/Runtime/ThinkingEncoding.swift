import Foundation

/// 思考参数编码（P2b.1 真 key 探针：三只模型同名同字段 `reasoning_effort`，取值即 token；
/// 仅 DeepSeek-Flash 的关思考编码成 `"none"`）。
public struct ThinkingParam: Equatable, Sendable {
    public let field: String
    public let value: JSONValue

    public init(field: String, value: JSONValue) {
        self.field = field
        self.value = value
    }
}

public enum ThinkingEncoding {
    public static let effortField = "reasoning_effort"
    public static let offValue = "none"

    /// 该模型支持该档 → 返回 `(field, value)`；不支持 / 未知模型 → nil（不猜字段、不降级）。
    public static func param(requestID: String, level: ThinkingLevel) -> ThinkingParam? {
        guard let spec = ModelCatalog.spec(requestID: requestID), spec.supports(level) else {
            return nil
        }
        if level == .off {
            return ThinkingParam(field: effortField, value: .string(offValue))
        }
        return ThinkingParam(field: effortField, value: .string(level.rawValue))
    }

    /// 一次请求实际带的额外顶层参数（sampling 合并 + 思考字段）；快照 `request_params` 与请求体同源。
    public static func wireParams(
        requestID: String,
        thinking: ThinkingLevel?,
        sampling: JSONValue?
    ) throws -> JSONValue {
        guard ModelCatalog.spec(requestID: requestID) != nil else {
            throw ModelClientError.unknownModel(name: requestID)
        }
        var object: [String: JSONValue] = [:]
        if let sampling = sampling?.objectValue {
            object.merge(sampling) { _, new in new }
        }
        if let thinking {
            guard let param = param(requestID: requestID, level: thinking) else {
                throw ModelClientError.unsupportedThinking(
                    model: requestID, level: thinking.rawValue
                )
            }
            object[param.field] = param.value
        }
        return .object(object)
    }
}
