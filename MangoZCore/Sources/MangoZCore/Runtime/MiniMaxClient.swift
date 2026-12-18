import Foundation

/// MiniMax 文本端点（OpenAI 兼容 /v1/chat/completions）的 `ModelClient` 实现。
/// P1 非流式（`stream: false`，P3 接 SSE 时只加方法、不改协议）；key 由调用方从 Keychain 供。
public struct MiniMaxClient: ModelClient {
    public static let defaultBaseURL = URL(string: "https://api.minimaxi.com/v1")!
    public static let defaultTimeout: TimeInterval = 60
    /// MiniMax 固有采样参数：不传 `reasoning_split` 时思考可能混进 `content`（`[MX] ProviderPresets.swift`）
    public static let defaultSampling: JSONValue = .object(["reasoning_split": .bool(true)])

    public let baseURL: URL
    public let timeout: TimeInterval
    private let apiKeyProvider: @Sendable () -> String?
    private let session: URLSession

    public init(
        baseURL: URL = MiniMaxClient.defaultBaseURL,
        timeout: TimeInterval = MiniMaxClient.defaultTimeout,
        session: URLSession = .shared,
        apiKeyProvider: @escaping @Sendable () -> String?
    ) {
        self.baseURL = baseURL
        self.timeout = timeout
        self.session = session
        self.apiKeyProvider = apiKeyProvider
    }

    public var chatCompletionsURL: URL {
        baseURL.appendingPathComponent("chat/completions")
    }

    public func complete(_ request: ModelRequest) async throws -> ModelResponse {
        guard let key = apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            throw ModelClientError.missingKey
        }

        var urlRequest = URLRequest(url: chatCompletionsURL)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = timeout
        urlRequest.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.httpBody = try Self.encodeBody(request)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch let error as URLError where error.code == .timedOut {
            throw ModelClientError.timeout
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
            throw CancellationError()
        } catch {
            throw ModelClientError.transport(error.localizedDescription)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300:
            break
        case 401:
            throw ModelClientError.unauthorized(status: status)
        case 429:
            throw ModelClientError.rateLimited
        case 500..<600:
            throw ModelClientError.server(status: status, message: Self.errorMessage(from: data, status: status))
        default:
            throw ModelClientError.http(status: status, message: Self.errorMessage(from: data, status: status))
        }

        let envelope: ChatCompletionEnvelope
        do {
            envelope = try JSONDecoder().decode(ChatCompletionEnvelope.self, from: data)
        } catch {
            throw ModelClientError.invalidResponse("无法解析响应 JSON")
        }

        if let base = envelope.baseResp, let code = base.status_code, code != 0 {
            throw ModelClientError.api(code: Int(code), message: base.status_msg ?? "status_code \(code)")
        }
        guard let choice = envelope.choices?.first else {
            throw ModelClientError.invalidResponse("响应里没有 choices")
        }
        let text = choice.message.content ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ModelClientError.emptyReply
        }
        let reasoning: String? = choice.message.reasoning_content.flatMap { raw in
            raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : raw
        }

        let usage = TokenUsage(
            prompt: envelope.usage?.prompt_tokens ?? 0,
            completion: envelope.usage?.completion_tokens ?? 0
        )
        return ModelResponse(
            text: text,
            finishReason: choice.finish_reason,
            usage: usage,
            model: envelope.model ?? request.model,
            requestID: envelope.requestID ?? envelope.id,
            reasoning: reasoning
        )
    }

    // MARK: - 编码 / 解析

    private static func encodeBody(_ request: ModelRequest) throws -> Data {
        let messages: [JSONValue] = try request.messages.map { message in
            guard let image = message.image else {
                return .object([
                    "role": .string(message.role),
                    "content": .string(message.content),
                ])
            }
            guard let data = image.data else {
                throw ModelClientError.missingImage(sha256: image.ref.sha256)
            }
            let dataURL = "data:\(image.wireMIME);base64,\(data.base64EncodedString())"
            return .object([
                "role": .string(message.role),
                "content": .array([
                    .object(["type": .string("text"), "text": .string(message.content)]),
                    .object([
                        "type": .string("image_url"),
                        "image_url": .object(["url": .string(dataURL)]),
                    ]),
                ]),
            ])
        }
        let thinkingParams = try ThinkingEncoding.wireParams(
            requestID: request.model, thinking: request.thinking, sampling: request.sampling
        )
        var object: [String: JSONValue] = [
            "model": .string(request.model),
            "stream": .bool(request.stream),
            "messages": .array(messages),
        ]
        if let extra = thinkingParams.objectValue {
            for (key, value) in extra {
                object[key] = value
            }
        }
        let body: JSONValue = .object(object)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(body)
    }

    private static func errorMessage(from data: Data, status: Int) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = object["error"] as? [String: Any],
               let message = error["message"] as? String, !message.isEmpty {
                return truncate(message)
            }
            if let base = object["base_resp"] as? [String: Any],
               let message = base["status_msg"] as? String, !message.isEmpty {
                return truncate(message)
            }
            if let message = object["message"] as? String, !message.isEmpty {
                return truncate(message)
            }
        }
        let raw = String(data: data.prefix(200), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "HTTP \(status)" : raw
    }

    private static func truncate(_ text: String, limit: Int = 200) -> String {
        text.count <= limit ? text : String(text.prefix(limit))
    }

    private struct ChatCompletionEnvelope: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
                let reasoning_content: String?
            }
            let message: Message
            let finish_reason: String?
        }
        struct Usage: Decodable {
            let prompt_tokens: Int?
            let completion_tokens: Int?
        }
        struct BaseResp: Decodable {
            let status_code: Int?
            let status_msg: String?
        }
        let choices: [Choice]?
        let usage: Usage?
        let base_resp: BaseResp?
        let model: String?
        let request_id: String?
        let id: String?

        var baseResp: BaseResp? { base_resp }
        var requestID: String? { request_id }
    }
}
