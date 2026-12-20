import Foundation

/// 快照 / 账本里的图片引用（不存 base64）。
public struct ChatImageRef: Codable, Equatable, Sendable {
    public let sha256: String
    public let bytes: Int
    public let mime: String

    public init(sha256: String, bytes: Int, mime: String) {
        self.sha256 = sha256
        self.bytes = bytes
        self.mime = mime
    }

    public init(blob: BlobRef) {
        self.sha256 = blob.sha256
        self.bytes = blob.bytes
        self.mime = blob.mime
    }
}

/// 一条消息上的图片：`ref` 进快照；`data` / `mime` 是发送前从 blob 派生的字节（仅内存，不参与 Codable / hash）。
public struct ChatImage: Equatable, Sendable {
    public let ref: ChatImageRef
    public let data: Data?
    /// 发送字节的 mime（原图 HEIC 派生 JPEG 时与 ref.mime 不同）
    public let mime: String?

    public init(ref: ChatImageRef, data: Data? = nil, mime: String? = nil) {
        self.ref = ref
        self.data = data
        self.mime = mime
    }

    public var wireMIME: String { mime ?? ref.mime }
}

/// 模型发起的一次工具调用（P3.2）：`arguments` 是 JSON 字符串（分片拼接后的原样），id 用于回传 `role:"tool"`。
public struct ModelToolCall: Equatable, Sendable {
    public let id: String
    public let name: String
    public let arguments: String

    public init(id: String, name: String, arguments: String) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    /// OpenAI 兼容的 `tools` 历史回传形状：`{id, type:"function", function:{name, arguments}}`。
    public var wire: JSONValue {
        .object([
            "id": .string(id),
            "type": .string("function"),
            "function": .object([
                "name": .string(name),
                "arguments": .string(arguments),
            ]),
        ])
    }
}

/// 一条对话消息（发给模型的形状：无图时 OpenAI 兼容 `{role, content}`；带图时请求编成多模态 parts，P2a）。
/// P3.2 的 `toolCallID` / `toolCalls` / `reasoning` 只在请求回传与内存里用，**不进快照 / 账本**（Codable 只写旧键）。
public struct ChatMessage: Equatable, Sendable {
    public let role: String
    public let content: String
    public let image: ChatImage?
    public let toolCallID: String?
    public let toolCalls: [ModelToolCall]?
    public let reasoning: String?

    public init(
        role: String,
        content: String,
        image: ChatImage? = nil,
        toolCallID: String? = nil,
        toolCalls: [ModelToolCall]? = nil,
        reasoning: String? = nil
    ) {
        self.role = role
        self.content = content
        self.image = image
        self.toolCallID = toolCallID
        self.toolCalls = toolCalls
        self.reasoning = reasoning
    }

    public var imageRef: ChatImageRef? { image?.ref }

    public func withImageData(_ data: Data, mime: String) -> ChatMessage {
        guard let image else { return self }
        return ChatMessage(
            role: role, content: content,
            image: ChatImage(ref: image.ref, data: data, mime: mime),
            toolCallID: toolCallID, toolCalls: toolCalls, reasoning: reasoning
        )
    }
}

extension ChatMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case role, content, image
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        role = try container.decode(String.self, forKey: .role)
        content = try container.decode(String.self, forKey: .content)
        if let ref = try container.decodeIfPresent(ChatImageRef.self, forKey: .image) {
            image = ChatImage(ref: ref)
        } else {
            image = nil
        }
        toolCallID = nil
        toolCalls = nil
        reasoning = nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(role, forKey: .role)
        try container.encode(content, forKey: .content)
        if let ref = image?.ref {
            try container.encode(ref, forKey: .image)
        }
    }
}

public struct ModelRequest: Equatable, Sendable {
    public let model: String
    public let messages: [ChatMessage]
    public let stream: Bool
    /// 思考强度；nil = 不传该参数（用服务端默认）
    public let thinking: ThinkingLevel?
    /// provider 固有采样参数（MiniMax 的 `{"reasoning_split":true}` 走这里）
    public let sampling: JSONValue?
    /// P3.2：本轮可调工具的 OpenAI function 声明（空 = 不发 `tools` 字段）
    public let tools: [JSONValue]

    public init(
        model: String = ModelCatalog.chat,
        messages: [ChatMessage],
        stream: Bool = false,
        thinking: ThinkingLevel? = nil,
        sampling: JSONValue? = nil,
        tools: [JSONValue] = []
    ) {
        self.model = model
        self.messages = messages
        self.stream = stream
        self.thinking = thinking
        self.sampling = sampling
        self.tools = tools
    }
}

public struct ModelResponse: Equatable, Sendable {
    public let text: String
    public let finishReason: String?
    public let usage: TokenUsage
    public let model: String?
    public let requestID: String?
    /// `message.reasoning_content`：只在内存里（P3 同回合回传用），不进账本 / 快照
    public let reasoning: String?
    /// P3.2：模型这一轮要调的工具（空 = 普通文字回复）
    public let toolCalls: [ModelToolCall]

    public init(
        text: String,
        finishReason: String? = nil,
        usage: TokenUsage = TokenUsage(),
        model: String? = nil,
        requestID: String? = nil,
        reasoning: String? = nil,
        toolCalls: [ModelToolCall] = []
    ) {
        self.text = text
        self.finishReason = finishReason
        self.usage = usage
        self.model = model
        self.requestID = requestID
        self.reasoning = reasoning
        self.toolCalls = toolCalls
    }
}

/// 网络只走这一处（技术方案① §01）：协议不因流式 / tools 改形状。
public protocol ModelClient: Sendable {
    func complete(_ request: ModelRequest) async throws -> ModelResponse
    /// P3.4：手写 loop 走流式（`request.stream == true`）；`MiniMaxClient` 覆写为 SSE 增量。
    func stream(
        _ request: ModelRequest,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> ModelResponse
    /// P3.8：带思考增量的流式入口（`onReasoning` 收 `reasoning_content` 增量；默认回退到两参版本）。
    func stream(
        _ request: ModelRequest,
        onDelta: @escaping @Sendable (String) -> Void,
        onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> ModelResponse
}

public extension ModelClient {
    /// 默认回退到 `complete`（P1 / P2b 的既有 mock / 客户端不实现流式也能跑 loop）。
    func stream(
        _ request: ModelRequest,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> ModelResponse {
        try await complete(request)
    }

    /// 默认忽略思考增量（旧 mock 只实现两参 `stream` / `complete`）。
    func stream(
        _ request: ModelRequest,
        onDelta: @escaping @Sendable (String) -> Void,
        onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> ModelResponse {
        try await stream(request, onDelta: onDelta)
    }
}

/// P1 失败口径：网络 / 429 / 5xx / 401 / 超时 60 s / 空回复（P1 §8）。
public enum ModelClientError: Error, Equatable, CustomStringConvertible {
    case missingKey
    case unauthorized(status: Int)
    case rateLimited
    case server(status: Int, message: String)
    case http(status: Int, message: String)
    case api(code: Int, message: String)
    case timeout
    case transport(String)
    case emptyReply
    case invalidResponse(String)
    case missingImage(sha256: String)
    case unknownModel(name: String)
    case unsupportedThinking(model: String, level: String)

    public var description: String {
        switch self {
        case .missingKey:
            return "还没配 key"
        case .unauthorized(let status):
            return "key 没通过校验（HTTP \(status)）"
        case .rateLimited:
            return "被限流了（429），稍后再试"
        case .server(let status, let message):
            return "模型服务出错（HTTP \(status)）：\(message)"
        case .http(let status, let message):
            return "请求被拒（HTTP \(status)）：\(message)"
        case .api(let code, let message):
            return "模型返回错误（\(code)）：\(message)"
        case .timeout:
            return "请求超时了"
        case .transport(let message):
            return "网络失败：\(message)"
        case .emptyReply:
            return "模型回了空内容"
        case .invalidResponse(let message):
            return "响应格式不对：\(message)"
        case .missingImage(let sha256):
            return "图片字节缺失（\(sha256.prefix(8))…）"
        case .unknownModel(let name):
            return "模型不在目录里：\(name)"
        case .unsupportedThinking(let model, let level):
            return "模型 \(model) 不支持思考档 \(level)"
        }
    }

    /// S 状态行用的短因（「没连上模型：<短因>」只拼一次前缀）。
    public var shortReason: String {
        switch self {
        case .missingKey:
            return "还没配 key"
        case .unauthorized:
            return "key 没通过校验（401）"
        case .rateLimited:
            return "被限流了（429）"
        case .server(let status, let message):
            return message.isEmpty ? "模型服务出错（HTTP \(status)）" : "HTTP \(status) \(message)"
        case .http(let status, let message):
            return message.isEmpty ? "请求被拒（HTTP \(status)）" : "HTTP \(status) \(message)"
        case .api(let code, let message):
            return "\(code) \(message)"
        case .timeout:
            return "超时了"
        case .transport:
            return "网络不通"
        case .emptyReply:
            return "回了空内容"
        case .invalidResponse:
            return "响应格式不对"
        case .missingImage:
            return "图片字节缺失"
        case .unknownModel:
            return "模型不在目录里"
        case .unsupportedThinking:
            return "思考档不支持"
        }
    }
}
