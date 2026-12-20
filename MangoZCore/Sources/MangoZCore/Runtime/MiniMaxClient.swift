import Foundation

/// 流式请求的重试策略（P3.2）：只用于 `MiniMaxClient.stream`；`complete` 保持 P1/P2b 的单次口径。
public struct StreamRetryPolicy: Sendable {
    /// 最多重试几次（默认 2 → 最多 3 次尝试）
    public var maxRetries: Int
    /// 每次重试前的等待（依次取用；默认 1s / 2s / 4s）
    public var backoff: [TimeInterval]
    /// 测试注入用；生产走默认 `Task.sleep`
    public var sleep: @Sendable (TimeInterval) async throws -> Void

    public init(
        maxRetries: Int = 2,
        backoff: [TimeInterval] = [1, 2, 4],
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.maxRetries = maxRetries
        self.backoff = backoff
        self.sleep = sleep
    }

    public static let standard = StreamRetryPolicy()

    /// 测试用：退避不真等，调用次数照样记录。
    public static func immediate() -> StreamRetryPolicy { StreamRetryPolicy(sleep: { _ in }) }

    func delay(forRetryIndex index: Int) -> TimeInterval {
        guard !backoff.isEmpty else { return 0 }
        return backoff[min(max(index, 0), backoff.count - 1)]
    }
}

/// MiniMax 文本端点（OpenAI 兼容 /v1/chat/completions）的 `ModelClient` 实现。
/// P1 非流式（`stream: false`）；P3.2 增 `stream(_:onDelta:)`（SSE + tools + tool_calls + 重试），不改 `complete` 协议形状。
/// key 由调用方从 Keychain 供。
public struct MiniMaxClient: ModelClient {
    public static let defaultBaseURL = URL(string: "https://api.minimaxi.com/v1")!
    public static let defaultTimeout: TimeInterval = 60
    /// P3.2：流空闲 60 s 没收到下一块 → 中止并退避重试
    public static let defaultStreamIdleTimeout: TimeInterval = 60
    /// P3.2：单次流式请求 300 s 总上限
    public static let defaultStreamRequestTimeout: TimeInterval = 300
    /// MiniMax 固有采样参数：不传 `reasoning_split` 时思考可能混进 `content`（`[MX] ProviderPresets.swift`）
    public static let defaultSampling: JSONValue = .object(["reasoning_split": .bool(true)])

    public let baseURL: URL
    public let timeout: TimeInterval
    public let streamIdleTimeout: TimeInterval
    public let streamRequestTimeout: TimeInterval
    public let streamRetry: StreamRetryPolicy
    private let apiKeyProvider: @Sendable () -> String?
    private let session: URLSession

    public init(
        baseURL: URL = MiniMaxClient.defaultBaseURL,
        timeout: TimeInterval = MiniMaxClient.defaultTimeout,
        session: URLSession = .shared,
        apiKeyProvider: @escaping @Sendable () -> String?,
        streamIdleTimeout: TimeInterval = MiniMaxClient.defaultStreamIdleTimeout,
        streamRequestTimeout: TimeInterval = MiniMaxClient.defaultStreamRequestTimeout,
        streamRetry: StreamRetryPolicy = .standard
    ) {
        self.baseURL = baseURL
        self.timeout = timeout
        self.session = session
        self.apiKeyProvider = apiKeyProvider
        self.streamIdleTimeout = streamIdleTimeout
        self.streamRequestTimeout = streamRequestTimeout
        self.streamRetry = streamRetry
    }

    public var chatCompletionsURL: URL {
        baseURL.appendingPathComponent("chat/completions")
    }

    // MARK: - 非流式（P1 / P2b）

    public func complete(_ request: ModelRequest) async throws -> ModelResponse {
        guard let key = resolvedKey() else {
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
        guard (200..<300).contains(status) else {
            throw Self.httpError(status: status, data: data)
        }

        let envelope: ChatCompletionEnvelope
        do {
            envelope = try JSONDecoder().decode(ChatCompletionEnvelope.self, from: data)
        } catch {
            throw ModelClientError.invalidResponse("无法解析响应 JSON")
        }

        if let base = envelope.baseResp, let code = base.status_code, code != 0 {
            throw ModelClientError.api(code: code, message: base.status_msg ?? "status_code \(code)")
        }
        guard let choice = envelope.choices?.first else {
            throw ModelClientError.invalidResponse("响应里没有 choices")
        }
        let text = choice.message.content ?? ""
        let toolCalls = Self.decodeToolCalls(choice.message.tool_calls ?? [])
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !toolCalls.isEmpty else {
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
            reasoning: reasoning,
            toolCalls: toolCalls
        )
    }

    // MARK: - 流式（P3.2）

    /// 流式请求：SSE 逐块解析；`onDelta` 收到正文增量（只做即时预览，不上 `reasoning`）。
    /// 429 / 5xx / 流断 / 流空闲 / 网络错按 `streamRetry` 退避重试；401 / 400 / 参数错 / `base_resp` 错不重试。
    public func stream(
        _ request: ModelRequest,
        onDelta: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> ModelResponse {
        try await stream(request, onDelta: onDelta, onReasoning: { _ in })
    }

    /// P3.8：额外把 `reasoning_content` 增量回调给 `onReasoning`（思考原文只在内存，不落账 / 不进快照）。
    public func stream(
        _ request: ModelRequest,
        onDelta: @escaping @Sendable (String) -> Void,
        onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> ModelResponse {
        guard let key = resolvedKey() else {
            throw ModelClientError.missingKey
        }

        let maxAttempts = max(1, streamRetry.maxRetries + 1)
        var lastError: ModelClientError?
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            do {
                return try await streamOnce(
                    request, key: key, onDelta: onDelta, onReasoning: onReasoning
                )
            } catch let error as ModelClientError {
                guard error.isRetryableStreamFailure, attempt + 1 < maxAttempts else {
                    throw error
                }
                lastError = error
                let delay = streamRetry.delay(forRetryIndex: attempt)
                try await streamRetry.sleep(delay)
            }
        }
        throw lastError ?? ModelClientError.transport("流式请求失败")
    }

    private func resolvedKey() -> String? {
        guard let key = apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            return nil
        }
        return key
    }

    private func streamOnce(
        _ request: ModelRequest,
        key: String,
        onDelta: @escaping @Sendable (String) -> Void,
        onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> ModelResponse {
        var urlRequest = URLRequest(url: chatCompletionsURL)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = streamRequestTimeout
        urlRequest.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        urlRequest.httpBody = try Self.encodeBody(request, streaming: true)

        let channel = SSEChunkChannel()
        defer { channel.close() }
        let startedAt = Date()

        let response = try await channel.start(
            urlRequest,
            configuration: session.configuration,
            timeout: max(streamRequestTimeout, 0.001)
        )

        guard (200..<300).contains(response.statusCode) else {
            let body = await Self.drainErrorBody(channel)
            throw Self.httpError(status: response.statusCode, data: body)
        }

        var parser = SSEParser()
        var text = ""
        var reasoning = ""
        var finishReason: String?
        var chunkModel: String?
        var requestID: String?
        var usage = TokenUsage()
        var toolAccums: [Int: ToolAccumulator] = [:]
        var sawDone = false

        func handle(_ event: SSEEvent) throws -> Bool {
            switch event {
            case .done:
                return true
            case .data(let payload):
                let chunk: StreamChunk
                do {
                    chunk = try JSONDecoder().decode(StreamChunk.self, from: Data(payload.utf8))
                } catch {
                    throw ModelClientError.invalidResponse("无法解析流数据块")
                }
                if let base = chunk.base_resp, let code = base.status_code, code != 0 {
                    throw ModelClientError.api(code: code, message: base.status_msg ?? "status_code \(code)")
                }
                if let model = chunk.model, !model.isEmpty { chunkModel = model }
                if let rid = chunk.request_id, !rid.isEmpty {
                    requestID = rid
                } else if requestID == nil, let id = chunk.id, !id.isEmpty {
                    requestID = id
                }
                if let u = chunk.usage {
                    usage = TokenUsage(prompt: u.prompt_tokens ?? 0, completion: u.completion_tokens ?? 0)
                }
                guard let choice = chunk.choices?.first else { return false }
                if let delta = choice.delta {
                    if let content = delta.content, !content.isEmpty {
                        text += content
                        onDelta(content)
                    }
                    if let piece = delta.reasoning_content, !piece.isEmpty {
                        reasoning += piece
                        onReasoning(piece)
                    }
                    for item in delta.tool_calls ?? [] {
                        let index = item.index ?? 0
                        var acc = toolAccums[index] ?? ToolAccumulator()
                        if let id = item.id, !id.isEmpty { acc.id = id }
                        if let name = item.function?.name, !name.isEmpty { acc.name += name }
                        if let arguments = item.function?.arguments { acc.arguments += arguments }
                        toolAccums[index] = acc
                    }
                }
                if let reason = choice.finish_reason, !reason.isEmpty {
                    finishReason = reason
                }
                return false
            }
        }

        readLoop: while true {
            try Task.checkCancellation()
            let elapsed = Date().timeIntervalSince(startedAt)
            let remaining = streamRequestTimeout - elapsed
            guard remaining > 0 else { throw ModelClientError.timeout }
            let timeout = min(streamIdleTimeout, remaining)
            guard timeout > 0 else { throw ModelClientError.timeout }

            let chunk = try await channel.nextChunk(timeout: timeout)
            if let chunk {
                for event in parser.feed(chunk) {
                    if try handle(event) {
                        sawDone = true
                        break readLoop
                    }
                }
            } else {
                for event in parser.finish() {
                    if try handle(event) {
                        sawDone = true
                        break readLoop
                    }
                }
                break readLoop
            }
        }

        if !sawDone && finishReason == nil {
            throw ModelClientError.transport("流断了")
        }

        let toolCalls = toolAccums.keys.sorted().compactMap { index -> ModelToolCall? in
            guard let acc = toolAccums[index], !acc.name.isEmpty else { return nil }
            return ModelToolCall(id: acc.id, name: acc.name, arguments: acc.arguments)
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !toolCalls.isEmpty else {
            throw ModelClientError.emptyReply
        }
        let reasoningText: String? = reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : reasoning

        return ModelResponse(
            text: text,
            finishReason: finishReason,
            usage: usage,
            model: chunkModel ?? request.model,
            requestID: requestID,
            reasoning: reasoningText,
            toolCalls: toolCalls
        )
    }

    // MARK: - 编码 / 解析（P2b + P3.2 增量）

    private static func encodeBody(_ request: ModelRequest, streaming: Bool = false) throws -> Data {
        let messages: [JSONValue] = try request.messages.map { message in
            var object: [String: JSONValue] = ["role": .string(message.role)]
            if let image = message.image {
                guard let data = image.data else {
                    throw ModelClientError.missingImage(sha256: image.ref.sha256)
                }
                let dataURL = "data:\(image.wireMIME);base64,\(data.base64EncodedString())"
                object["content"] = .array([
                    .object(["type": .string("text"), "text": .string(message.content)]),
                    .object([
                        "type": .string("image_url"),
                        "image_url": .object(["url": .string(dataURL)]),
                    ]),
                ])
            } else {
                object["content"] = .string(message.content)
            }
            if let toolCalls = message.toolCalls, !toolCalls.isEmpty {
                object["tool_calls"] = .array(toolCalls.map(\.wire))
            }
            if let toolCallID = message.toolCallID, !toolCallID.isEmpty {
                object["tool_call_id"] = .string(toolCallID)
            }
            if let reasoning = message.reasoning, !reasoning.isEmpty {
                object["reasoning_content"] = .string(reasoning)
            }
            return .object(object)
        }

        let thinkingParams = try ThinkingEncoding.wireParams(
            requestID: request.model, thinking: request.thinking, sampling: request.sampling
        )
        var object: [String: JSONValue] = [
            "model": .string(request.model),
            "stream": .bool(streaming ? true : request.stream),
            "messages": .array(messages),
        ]
        if let extra = thinkingParams.objectValue {
            for (key, value) in extra {
                object[key] = value
            }
        }
        if !request.tools.isEmpty {
            object["tools"] = .array(request.tools)
            object["tool_choice"] = .string("auto")
        }
        if streaming {
            object["stream_options"] = .object(["include_usage": .bool(true)])
        }
        let body: JSONValue = .object(object)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(body)
    }

    private static func decodeToolCalls(_ wires: [ToolCallWire]) -> [ModelToolCall] {
        wires.compactMap { wire in
            guard let name = wire.function?.name, !name.isEmpty else { return nil }
            return ModelToolCall(
                id: wire.id ?? "",
                name: name,
                arguments: wire.function?.arguments ?? ""
            )
        }
    }

    private static func httpError(status: Int, data: Data) -> ModelClientError {
        switch status {
        case 401:
            return .unauthorized(status: status)
        case 429:
            return .rateLimited
        case 500..<600:
            return .server(status: status, message: errorMessage(from: data, status: status))
        default:
            return .http(status: status, message: errorMessage(from: data, status: status))
        }
    }

    private static func drainErrorBody(_ channel: SSEChunkChannel, limit: Int = 4096) async -> Data {
        var data = Data()
        do {
            while data.count < limit, let chunk = try await channel.nextChunk(timeout: 2) {
                data.append(chunk.prefix(limit - data.count))
            }
        } catch {
            // 错误体读不到不影响错误归类
        }
        return data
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

    // MARK: - 解码类型

    private struct ToolCallWire: Decodable {
        struct Function: Decodable {
            let name: String?
            let arguments: String?
        }
        let id: String?
        let type: String?
        let function: Function?
    }

    private struct ToolAccumulator {
        var id = ""
        var name = ""
        var arguments = ""
    }

    private struct StreamChunk: Decodable {
        struct ToolCallDelta: Decodable {
            let index: Int?
            let id: String?
            let type: String?
            let function: ToolCallWire.Function?
        }
        struct Delta: Decodable {
            let content: String?
            let reasoning_content: String?
            let tool_calls: [ToolCallDelta]?
        }
        struct Choice: Decodable {
            let index: Int?
            let delta: Delta?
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
    }

    private struct ChatCompletionEnvelope: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
                let reasoning_content: String?
                let tool_calls: [ToolCallWire]?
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

// MARK: - 流式失败分类

private extension ModelClientError {
    var isRetryableStreamFailure: Bool {
        switch self {
        case .rateLimited, .server, .timeout, .transport:
            return true
        default:
            return false
        }
    }
}

// MARK: - 流式传输（URLSessionDataDelegate → 可超时的 chunk 通道）

/// 每次 `streamOnce` 一个：把 URLSessionDataDelegate 的 chunk 回调转成 async；每个 await 自带超时（空闲 / 总时长）。
private final class SSEChunkChannel: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data] = []
    private var headerWaiter: CheckedContinuation<HTTPURLResponse, Error>?
    private var chunkWaiter: CheckedContinuation<Data?, Error>?
    private var response: HTTPURLResponse?
    private var finished = false
    private var completionError: Error?
    private var dataTask: URLSessionDataTask?
    private var session: URLSession?
    private var headerTimeout: Task<Void, Never>?
    private var chunkTimeout: Task<Void, Never>?

    func start(_ request: URLRequest, configuration: URLSessionConfiguration, timeout: TimeInterval) async throws -> HTTPURLResponse {
        var config = configuration
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)
        lock.lock()
        self.session = session
        self.dataTask = task
        lock.unlock()
        task.resume()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPURLResponse, Error>) in
                var immediate: Result<HTTPURLResponse, Error>?
                lock.lock()
                if let response {
                    immediate = .success(response)
                } else if let completionError {
                    immediate = .failure(completionError)
                } else if finished {
                    immediate = .failure(ModelClientError.invalidResponse("还没收到响应就结束了"))
                } else {
                    headerWaiter = continuation
                    scheduleHeaderTimeoutLocked(timeout: timeout)
                }
                lock.unlock()
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            self.cancel(with: CancellationError())
        }
    }

    func nextChunk(timeout: TimeInterval) async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
                var immediate: Result<Data?, Error>?
                lock.lock()
                if !chunks.isEmpty {
                    immediate = .success(chunks.removeFirst())
                } else if let completionError {
                    immediate = .failure(completionError)
                } else if finished {
                    immediate = .success(nil)
                } else {
                    chunkWaiter = continuation
                    scheduleChunkTimeoutLocked(timeout: timeout)
                }
                lock.unlock()
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            self.cancel(with: CancellationError())
        }
    }

    /// 结束本次流：取消未完成的请求并释放 session；正常结束 / [DONE] 后调用也安全（幂等）。
    func close() {
        cancel(with: CancellationError())
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            let error = ModelClientError.invalidResponse("不是 HTTP 响应")
            lock.lock()
            finished = true
            completionError = error
            headerTimeout?.cancel(); headerTimeout = nil
            let waiter = headerWaiter; headerWaiter = nil
            lock.unlock()
            waiter?.resume(throwing: error)
            completionHandler(.cancel)
            return
        }
        lock.lock()
        self.response = http
        headerTimeout?.cancel(); headerTimeout = nil
        let waiter = headerWaiter; headerWaiter = nil
        lock.unlock()
        completionHandler(.allow)
        waiter?.resume(returning: http)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        chunkTimeout?.cancel(); chunkTimeout = nil
        if finished {
            lock.unlock()
            return
        }
        if let waiter = chunkWaiter {
            chunkWaiter = nil
            lock.unlock()
            waiter.resume(returning: data)
        } else {
            chunks.append(data)
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let mapped: Error? = error.map(Self.mapStreamError)
        lock.lock()
        finished = true
        if let mapped { completionError = mapped }
        headerTimeout?.cancel(); headerTimeout = nil
        chunkTimeout?.cancel(); chunkTimeout = nil
        let hw = headerWaiter; headerWaiter = nil
        let cw = chunkWaiter; chunkWaiter = nil
        let s = self.session
        self.session = nil
        self.dataTask = nil
        lock.unlock()

        if let hw {
            if let mapped {
                hw.resume(throwing: mapped)
            } else {
                hw.resume(throwing: ModelClientError.invalidResponse("还没收到响应就结束了"))
            }
        }
        if let cw {
            if let mapped {
                cw.resume(throwing: mapped)
            } else {
                cw.resume(returning: nil)
            }
        }
        s?.finishTasksAndInvalidate()
    }

    // MARK: 超时 / 取消

    private func scheduleHeaderTimeoutLocked(timeout: TimeInterval) {
        headerTimeout?.cancel()
        headerTimeout = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(max(timeout, 0.0001)))
            } catch { return }
            self?.headerTimedOut()
        }
    }

    private func scheduleChunkTimeoutLocked(timeout: TimeInterval) {
        chunkTimeout?.cancel()
        chunkTimeout = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(max(timeout, 0.0001)))
            } catch { return }
            self?.chunkTimedOut()
        }
    }

    private func headerTimedOut() {
        lock.lock()
        let waiter = headerWaiter
        headerWaiter = nil
        if waiter != nil { finished = true }
        headerTimeout = nil
        lock.unlock()
        guard let waiter else { return }
        waiter.resume(throwing: ModelClientError.timeout)
        cancel(with: CancellationError())
    }

    private func chunkTimedOut() {
        lock.lock()
        let waiter = chunkWaiter
        chunkWaiter = nil
        if waiter != nil { finished = true }
        chunkTimeout = nil
        lock.unlock()
        guard let waiter else { return }
        waiter.resume(throwing: ModelClientError.timeout)
        cancel(with: CancellationError())
    }

    private func cancel(with error: Error) {
        lock.lock()
        finished = true
        headerTimeout?.cancel(); headerTimeout = nil
        chunkTimeout?.cancel(); chunkTimeout = nil
        let hw = headerWaiter; headerWaiter = nil
        let cw = chunkWaiter; chunkWaiter = nil
        let s = session
        session = nil
        dataTask = nil
        lock.unlock()
        hw?.resume(throwing: error)
        cw?.resume(throwing: error)
        s?.invalidateAndCancel()
    }

    private static func mapStreamError(_ error: Error) -> Error {
        if error is CancellationError { return error }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled { return CancellationError() }
            if urlError.code == .timedOut { return ModelClientError.timeout }
        }
        if Task.isCancelled { return CancellationError() }
        return ModelClientError.transport(error.localizedDescription)
    }
}
