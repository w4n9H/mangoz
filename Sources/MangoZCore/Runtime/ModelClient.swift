import Foundation

/// 一条对话消息（发给模型的形状，OpenAI 兼容 `{role, content}`）。
public struct ChatMessage: Codable, Equatable, Sendable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

public enum ModelCatalog {
    /// 对话 / 工具 loop（P1 只用它）
    public static let chat = "MiniMax-M4"
    /// 心跳 / 夜间整理等批量小活（P4 起）
    public static let flash = "MiniMax-M3.1-Flash"
}

public struct ModelRequest: Equatable, Sendable {
    public let model: String
    public let messages: [ChatMessage]
    public let stream: Bool

    public init(model: String = ModelCatalog.chat, messages: [ChatMessage], stream: Bool = false) {
        self.model = model
        self.messages = messages
        self.stream = stream
    }
}

public struct ModelResponse: Equatable, Sendable {
    public let text: String
    public let finishReason: String?
    public let usage: TokenUsage
    public let model: String?
    public let requestID: String?

    public init(
        text: String,
        finishReason: String? = nil,
        usage: TokenUsage = TokenUsage(),
        model: String? = nil,
        requestID: String? = nil
    ) {
        self.text = text
        self.finishReason = finishReason
        self.usage = usage
        self.model = model
        self.requestID = requestID
    }
}

/// 网络只走这一处（技术方案① §01）：协议不因流式 / tools 改形状。
public protocol ModelClient: Sendable {
    func complete(_ request: ModelRequest) async throws -> ModelResponse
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
        }
    }
}
