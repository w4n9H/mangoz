import Foundation

/// payload 解码一律宽松：缺字段给默认值、未知字段忽略（技术方案① §04）。
/// 每个 payload 都提供 `init(json:)`（宽松）与 `json`（编码回 `JSONValue`）。

public struct SystemPayload: Equatable, Sendable {
    public var op: String
    public var detail: String
    /// P2b：配置事件的 key（如 `models`）；旧 system 行 / 旧 op 为 nil（不写这两个键，旧行字节不变）
    public var key: String?
    public var value: JSONValue?

    public init(op: String, detail: String = "", key: String? = nil, value: JSONValue? = nil) {
        self.op = op
        self.detail = detail
        self.key = key
        self.value = value
    }

    public init(json: JSONValue) {
        op = json.string("op")
        detail = json.string("detail")
        key = json["key"]?.stringValue
        value = json["value"]
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = ["op": .string(op), "detail": .string(detail)]
        if let key {
            object["key"] = .string(key)
        }
        if let value {
            object["value"] = value
        }
        return .object(object)
    }
}

public struct UserMessagePayload: Equatable, Sendable {
    public var text: String
    public var channel: String
    /// P2a：可选图片引用；无则编码时不写 `blob` 键（旧行字节一致）。
    public var blob: BlobRef?
    /// P3.5：回答问询卡时的 `ask_id`（旧行无此键）
    public var askId: String?

    public init(text: String, channel: String = "s", blob: BlobRef? = nil, askId: String? = nil) {
        self.text = text
        self.channel = channel
        self.blob = blob
        self.askId = askId
    }

    public init(json: JSONValue) {
        text = json.string("text")
        channel = json.string("channel", default: "s")
        blob = json["blob"].flatMap { BlobRef(json: $0) }
        askId = json.optionalString("ask_id")
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = ["text": .string(text), "channel": .string(channel)]
        if let blob {
            object["blob"] = blob.json
        }
        if let askId {
            object["ask_id"] = .string(askId)
        }
        return .object(object)
    }
}

public struct TokenUsage: Equatable, Sendable {
    public var prompt: Int
    public var completion: Int

    public init(prompt: Int = 0, completion: Int = 0) {
        self.prompt = prompt
        self.completion = completion
    }

    public init(json: JSONValue) {
        prompt = json.int("prompt")
        completion = json.int("completion")
    }

    public var json: JSONValue {
        .object(["prompt": .int(Int64(prompt)), "completion": .int(Int64(completion))])
    }
}

public struct AssistantMessagePayload: Equatable, Sendable {
    public var kind: String
    public var text: String
    public var ctxHash: String
    public var usage: TokenUsage?
    public var grounding: JSONValue
    /// P3.8：本回合模型请求步数（思考次数）；旧行 / 不需要时不写键
    public var thinkingCount: Int?
    /// P7.3：首 token 延迟（毫秒）；旧行 / 非流式不写键
    public var latencyMs: Int?

    public init(
        text: String,
        kind: String = "chat",
        ctxHash: String = "",
        usage: TokenUsage? = nil,
        grounding: JSONValue = .null,
        thinkingCount: Int? = nil,
        latencyMs: Int? = nil
    ) {
        self.kind = kind
        self.text = text
        self.ctxHash = ctxHash
        self.usage = usage
        self.grounding = grounding
        self.thinkingCount = thinkingCount
        self.latencyMs = latencyMs
    }

    public init(json: JSONValue) {
        kind = json.string("kind", default: "chat")
        text = json.string("text")
        ctxHash = json.string("ctx_hash")
        if let raw = json["usage"], raw != .null {
            usage = TokenUsage(json: raw)
        } else {
            usage = nil
        }
        grounding = json["grounding"] ?? .null
        thinkingCount = json.optionalInt("thinking_count")
        latencyMs = json.optionalInt("latency_ms")
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "kind": .string(kind),
            "text": .string(text),
            "ctx_hash": .string(ctxHash),
            "usage": usage?.json ?? .null,
            "grounding": grounding,
        ]
        if let thinkingCount {
            object["thinking_count"] = .int(Int64(thinkingCount))
        }
        if let latencyMs {
            object["latency_ms"] = .int(Int64(latencyMs))
        }
        return .object(object)
    }
}

public struct ContextSnapshotPayload: Equatable, Sendable {
    public struct Block: Equatable, Sendable, Codable {
        public var name: String
        public var tokens: Int

        public init(name: String, tokens: Int) {
            self.name = name
            self.tokens = tokens
        }
    }

    public var hash: String
    public var systemVersion: String
    public var blocks: [Block]

    public init(hash: String, systemVersion: String, blocks: [Block]) {
        self.hash = hash
        self.systemVersion = systemVersion
        self.blocks = blocks
    }

    public init(json: JSONValue) {
        hash = json.string("hash")
        systemVersion = json.string("system_version")
        blocks = (json["blocks"]?.arrayValue ?? []).map { block in
            Block(name: block.string("name"), tokens: block.int("tokens"))
        }
    }

    public var json: JSONValue {
        .object([
            "hash": .string(hash),
            "system_version": .string(systemVersion),
            "blocks": .array(blocks.map {
                .object(["name": .string($0.name), "tokens": .int(Int64($0.tokens))])
            }),
        ])
    }
}
