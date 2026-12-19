import XCTest
@testable import MangoZCore

final class MockURLProtocol: URLProtocol {
    typealias Handler = (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static var handler: Handler?
    private static var _lastRequest: URLRequest?
    private static var _requestCount = 0

    static func setHandler(_ handler: @escaping Handler) {
        lock.lock()
        self.handler = handler
        _lastRequest = nil
        _requestCount = 0
        lock.unlock()
    }

    static var lastRequest: URLRequest? {
        lock.lock()
        defer { lock.unlock() }
        return _lastRequest
    }

    static var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _requestCount
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        MockURLProtocol.lock.lock()
        MockURLProtocol._requestCount += 1
        MockURLProtocol._lastRequest = request
        let handler = MockURLProtocol.handler
        MockURLProtocol.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class MiniMaxClientTests: XCTestCase {
    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func client(apiKey: String? = "sk-test", session: URLSession) -> MiniMaxClient {
        MiniMaxClient(session: session, apiKeyProvider: { apiKey })
    }

    private func respond(_ request: URLRequest, status: Int, body: String) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (response, Data(body.utf8))
    }

    private func bodyData(_ request: URLRequest?) -> Data? {
        guard let request else { return nil }
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let capacity = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: capacity)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    func testDefaultEndpointAndTimeout() {
        let client = MiniMaxClient(apiKeyProvider: { nil })
        XCTAssertEqual(client.baseURL.absoluteString, "https://api.minimaxi.com/v1")
        XCTAssertEqual(client.chatCompletionsURL.absoluteString, "https://api.minimaxi.com/v1/chat/completions")
        XCTAssertEqual(client.timeout, 60)
    }

    func testRequestShapeAndResponseParsing() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: """
            {"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"早。"}}],
             "usage":{"prompt_tokens":12,"completion_tokens":3},
             "model":"MiniMax-M4","request_id":"req_1",
             "base_resp":{"status_code":0,"status_msg":"success"}}
            """)
        }
        let request = ModelRequest(
            model: ModelCatalog.chat,
            messages: [
                ChatMessage(role: "system", content: "sys"),
                ChatMessage(role: "user", content: "【用户说】早"),
            ],
            stream: false
        )
        let response = try await client(session: session).complete(request)

        XCTAssertEqual(response.text, "早。")
        XCTAssertEqual(response.finishReason, "stop")
        XCTAssertEqual(response.usage, TokenUsage(prompt: 12, completion: 3))
        XCTAssertEqual(response.model, "MiniMax-M4")
        XCTAssertEqual(response.requestID, "req_1")

        let recorded = try XCTUnwrap(MockURLProtocol.lastRequest)
        XCTAssertEqual(recorded.httpMethod, "POST")
        XCTAssertEqual(recorded.url?.absoluteString, "https://api.minimaxi.com/v1/chat/completions")
        XCTAssertEqual(recorded.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        XCTAssertEqual(recorded.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(recorded.timeoutInterval, 60)

        let body = try XCTUnwrap(bodyData(recorded))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "MiniMax-M4")
        XCTAssertEqual(json["stream"] as? Bool, false)
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["role"] as? String, "system")
        XCTAssertEqual(messages[1]["content"] as? String, "【用户说】早")
        XCTAssertNil(json["tools"], "P1 不发送 tools 字段")
    }

    func testMissingKeyDoesNotSendRequest() async {
        let session = makeSession()
        MockURLProtocol.setHandler { request in self.respond(request, status: 200, body: "{}") }
        do {
            _ = try await client(apiKey: nil, session: session).complete(
                ModelRequest(messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("没 key 必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .missingKey)
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 0)
    }

    func testUnauthorized401() async {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 401, body: #"{"type":"error","error":{"type":"authorized_error","message":"login fail (1004)"}}"#)
        }
        do {
            _ = try await client(session: session).complete(
                ModelRequest(messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("401 必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .unauthorized(status: 401))
        }
    }

    func testRateLimited429() async {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 429, body: #"{"error":{"message":"rate limit"}}"#)
        }
        do {
            _ = try await client(session: session).complete(
                ModelRequest(messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("429 必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .rateLimited)
        }
    }

    func testServer500CarriesMessage() async {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 500, body: #"{"error":{"message":"boom"}}"#)
        }
        do {
            _ = try await client(session: session).complete(
                ModelRequest(messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("500 必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .server(status: 500, message: "boom"))
        }
    }

    func testHTTP200WithBaseRespErrorIsAPIError() async {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: #"{"base_resp":{"status_code":1004,"status_msg":"login fail"}}"#)
        }
        do {
            _ = try await client(session: session).complete(
                ModelRequest(messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("base_resp 非零必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .api(code: 1004, message: "login fail"))
        }
    }

    func testEmptyReplyIsReported() async {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: #"{"choices":[{"message":{"content":"  \n"}}]}"#)
        }
        do {
            _ = try await client(session: session).complete(
                ModelRequest(messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("空回复必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .emptyReply)
        }
    }

    func testMissingChoicesIsInvalidResponse() async {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: #"{"usage":{"prompt_tokens":1}}"#)
        }
        do {
            _ = try await client(session: session).complete(
                ModelRequest(messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("没有 choices 必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .invalidResponse("响应里没有 choices"))
        }
    }

    func testTimeoutIsMapped() async {
        let session = makeSession()
        MockURLProtocol.setHandler { _ in throw URLError(.timedOut) }
        do {
            _ = try await client(session: session).complete(
                ModelRequest(messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("超时必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .timeout)
        }
    }

    func testTransportErrorIsMapped() async {
        let session = makeSession()
        MockURLProtocol.setHandler { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await client(session: session).complete(
                ModelRequest(messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("网络错误必须失败")
        } catch {
            guard case .transport = error as? ModelClientError else {
                return XCTFail("应为 transport，实际 \(error)")
            }
        }
    }

    // MARK: - P2b.2 思考强度 / 采样参数 / reasoning_content

    private func okBody(content: String = "早。", reasoning: String? = nil) -> String {
        let reasoningField = reasoning.map { #","reasoning_content":"\#($0)""# } ?? ""
        return """
        {"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"\(content)"\(reasoningField)}}],
         "usage":{"prompt_tokens":12,"completion_tokens":3},"model":"MiniMax-M4","request_id":"req_1"}
        """
    }

    func testBodyCarriesThinkingAndSamplingForM4() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: self.okBody(reasoning: "先想想"))
        }
        let request = ModelRequest(
            model: "MiniMax-M4",
            messages: [ChatMessage(role: "user", content: "早")],
            stream: false,
            thinking: .high,
            sampling: MiniMaxClient.defaultSampling
        )
        let response = try await client(session: session).complete(request)
        XCTAssertEqual(response.text, "早。")
        XCTAssertEqual(response.reasoning, "先想想")
        XCTAssertEqual(response.usage, TokenUsage(prompt: 12, completion: 3))

        let body = try XCTUnwrap(bodyData(MockURLProtocol.lastRequest))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "MiniMax-M4")
        XCTAssertEqual(json["reasoning_effort"] as? String, "high")
        XCTAssertEqual(json["reasoning_split"] as? Bool, true)
        XCTAssertEqual(json["stream"] as? Bool, false)
    }

    func testThinkingNilOmitsFieldAndReasoningNilWhenAbsent() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: self.okBody())
        }
        let response = try await client(session: session).complete(
            ModelRequest(
                model: "MiniMax-M4",
                messages: [ChatMessage(role: "user", content: "早")],
                sampling: MiniMaxClient.defaultSampling
            )
        )
        XCTAssertNil(response.reasoning)
        let body = try XCTUnwrap(bodyData(MockURLProtocol.lastRequest))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["reasoning_effort"])
        XCTAssertEqual(json["reasoning_split"] as? Bool, true)
    }

    func testDeepSeekOffSendsNone() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: self.okBody())
        }
        _ = try await client(session: session).complete(
            ModelRequest(
                model: "DeepSeek-Flash",
                messages: [ChatMessage(role: "user", content: "早")],
                thinking: .off,
                sampling: MiniMaxClient.defaultSampling
            )
        )
        let body = try XCTUnwrap(bodyData(MockURLProtocol.lastRequest))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "DeepSeek-Flash")
        XCTAssertEqual(json["reasoning_effort"] as? String, "none")
        XCTAssertEqual(json["reasoning_split"] as? Bool, true)
    }

    func testReasoningContentDoesNotLeakIntoText() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: self.okBody(content: "答案。", reasoning: "草稿"))
        }
        let response = try await client(session: session).complete(
            ModelRequest(model: "MiniMax-M4", messages: [ChatMessage(role: "user", content: "早")])
        )
        XCTAssertEqual(response.text, "答案。")
        XCTAssertEqual(response.reasoning, "草稿")
        XCTAssertFalse(response.text.contains("草稿"))
    }

    func testUnknownModelThrowsWithoutNetwork() async {
        let session = makeSession()
        MockURLProtocol.setHandler { request in self.respond(request, status: 200, body: self.okBody()) }
        do {
            _ = try await client(session: session).complete(
                ModelRequest(model: "MiniMax-M3", messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("目录外模型必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .unknownModel(name: "MiniMax-M3"))
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 0)
    }

    func testUnsupportedThinkingThrowsWithoutNetwork() async {
        let session = makeSession()
        MockURLProtocol.setHandler { request in self.respond(request, status: 200, body: self.okBody()) }
        do {
            _ = try await client(session: session).complete(
                ModelRequest(
                    model: "MiniMax-M4",
                    messages: [ChatMessage(role: "user", content: "早")],
                    thinking: .off
                )
            )
            XCTFail("不支持的思考档必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .unsupportedThinking(model: "MiniMax-M4", level: "off"))
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 0)
    }

    func testNoAutomaticFallbackOn404() async {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 404, body: #"{"error":{"message":"not found"}}"#)
        }
        do {
            _ = try await client(session: session).complete(
                ModelRequest(model: "DeepSeek-Flash", messages: [ChatMessage(role: "user", content: "早")], thinking: .low)
            )
            XCTFail("404 必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .http(status: 404, message: "not found"))
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 1, "不得自动换模型重试")
    }

    func testNoAutomaticFallbackOn401() async {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 401, body: #"{"error":{"message":"login fail"}}"#)
        }
        do {
            _ = try await client(session: session).complete(
                ModelRequest(model: "MiniMax-M3.1-Flash", messages: [ChatMessage(role: "user", content: "早")], thinking: .low)
            )
            XCTFail("401 必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .unauthorized(status: 401))
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 1, "不得自动换模型重试")
    }
}

// MARK: - P3.2 流式请求层（SSE / tools / tool_calls / 重试）

private final class P32Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
}

private final class P32DelayRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [TimeInterval] = []
    func append(_ delay: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        storage.append(delay)
    }
    var delays: [TimeInterval] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}

extension MiniMaxClientTests {
    private func sseEvent(_ json: String) -> String { "data: \(json)\n\n" }
    private var sseDone: String { "data: [DONE]\n\n" }

    private func respondSSE(_ request: URLRequest, status: Int = 200, body: String) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream; charset=utf-8"]
        )!
        return (response, Data(body.utf8))
    }

    private func okStreamBody(text: String = "好。") -> String {
        sseEvent(#"{"id":"r1","model":"MiniMax-M4","choices":[{"index":0,"delta":{"content":"\#(text)"}}]}"#)
            + sseEvent(#"{"id":"r1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":3},"base_resp":{"status_code":0,"status_msg":""}}"#)
            + sseDone
    }

    private func bodyJSON(_ request: URLRequest?) throws -> [String: Any] {
        let data = try XCTUnwrap(bodyData(request))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testP32StreamDefaults() {
        let client = MiniMaxClient(apiKeyProvider: { nil })
        XCTAssertEqual(client.streamIdleTimeout, 60)
        XCTAssertEqual(client.streamRequestTimeout, 300)
        XCTAssertEqual(client.streamRetry.maxRetries, 2)
        XCTAssertEqual(client.streamRetry.backoff, [1, 2, 4])
    }

    func testStreamRequestShapeAndContentDeltas() async throws {
        let session = makeSession()
        let body = sseEvent(#"{"id":"r1","model":"MiniMax-M4","choices":[{"index":0,"delta":{"role":"assistant","reasoning_content":"先想"}}],"usage":null}"#)
            + sseEvent(#"{"id":"r1","choices":[{"index":0,"delta":{"reasoning_content":"想","content":"你"}}]}"#)
            + sseEvent(#"{"id":"r1","choices":[{"index":0,"delta":{"content":"好"},"finish_reason":"stop"}]}"#)
            + sseEvent(#"{"id":"r1","choices":[],"usage":{"prompt_tokens":12,"completion_tokens":3},"base_resp":{"status_code":0,"status_msg":""}}"#)
            + sseDone
        MockURLProtocol.setHandler { request in self.respondSSE(request, body: body) }

        let deltas = P32DelayRecorder()
        let request = ModelRequest(
            model: "MiniMax-M4",
            messages: [ChatMessage(role: "user", content: "早")],
            stream: true,
            thinking: .low,
            sampling: MiniMaxClient.defaultSampling
        )
        let response = try await client(session: session).stream(request) { delta in
            deltas.append(1) // 只记录调用次数；文本顺序用单独数组下面不验
            XCTAssertFalse(delta.isEmpty)
        }

        XCTAssertEqual(response.text, "你好")
        XCTAssertEqual(response.reasoning, "先想想")
        XCTAssertEqual(response.finishReason, "stop")
        XCTAssertEqual(response.usage, TokenUsage(prompt: 12, completion: 3))
        XCTAssertEqual(response.model, "MiniMax-M4")
        XCTAssertEqual(response.requestID, "r1")
        XCTAssertTrue(response.toolCalls.isEmpty)
        XCTAssertEqual(deltas.delays.count, 2, "两个 content delta 各回调一次")

        let json = try bodyJSON(MockURLProtocol.lastRequest)
        XCTAssertEqual(json["stream"] as? Bool, true)
        let options = try XCTUnwrap(json["stream_options"] as? [String: Any])
        XCTAssertEqual(options["include_usage"] as? Bool, true)
        XCTAssertEqual(json["reasoning_effort"] as? String, "low")
        XCTAssertEqual(json["reasoning_split"] as? Bool, true)
        XCTAssertNil(json["tools"])
        XCTAssertNil(json["tool_choice"])
        XCTAssertNotNil(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization"))
    }

    func testStreamToolCallsFragmentedAcrossChunks() async throws {
        let session = makeSession()
        let body = sseEvent(#"{"id":"r2","model":"MiniMax-M4","choices":[{"index":0,"delta":{"reasoning_content":"要查"}}]}"#)
            + sseEvent(#"{"id":"r2","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"get_","arguments":"{\"a\""}}]}}]}"#)
            + sseEvent(#"{"id":"r2","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"name":"time","arguments":":1}"}}]}}]}"#)
            + sseEvent(#"{"id":"r2","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}"#)
            + sseEvent(#"{"choices":[],"usage":{"prompt_tokens":20,"completion_tokens":8},"base_resp":{"status_code":0,"status_msg":""}}"#)
            + sseDone
        MockURLProtocol.setHandler { request in self.respondSSE(request, body: body) }

        let response = try await client(session: session).stream(
            ModelRequest(model: "MiniMax-M4", messages: [ChatMessage(role: "user", content: "几点")], stream: true)
        )
        XCTAssertEqual(response.text, "")
        XCTAssertEqual(response.toolCalls, [ModelToolCall(id: "call_1", name: "get_time", arguments: "{\"a\":1}")])
        XCTAssertEqual(response.finishReason, "tool_calls")
        XCTAssertEqual(response.usage, TokenUsage(prompt: 20, completion: 8))
        XCTAssertEqual(response.reasoning, "要查")
    }

    func testStreamEncodesToolsAndTranscriptMessages() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in self.respondSSE(request, body: self.okStreamBody(text: "好。")) }
        let readSpec = try XCTUnwrap(ToolRegistry.spec(named: "read"))

        let request = ModelRequest(
            model: "MiniMax-M4",
            messages: [
                ChatMessage(role: "system", content: "sys"),
                ChatMessage(role: "user", content: "看文件"),
                ChatMessage(
                    role: "assistant", content: "",
                    toolCalls: [ModelToolCall(id: "call_1", name: "get_time", arguments: "{}")],
                    reasoning: "先想想"
                ),
                ChatMessage(role: "tool", content: "{\"ok\":true}", toolCallID: "call_1"),
            ],
            stream: true,
            tools: [readSpec.wire]
        )
        _ = try await client(session: session).stream(request)

        let json = try bodyJSON(MockURLProtocol.lastRequest)
        XCTAssertEqual(json["stream"] as? Bool, true)
        let tools = try XCTUnwrap(json["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, 1)
        XCTAssertEqual(tools[0]["type"] as? String, "function")
        let fn = try XCTUnwrap(tools[0]["function"] as? [String: Any])
        XCTAssertEqual(fn["name"] as? String, "read")
        let params = try XCTUnwrap(fn["parameters"] as? [String: Any])
        XCTAssertEqual(params["type"] as? String, "object")
        XCTAssertEqual(json["tool_choice"] as? String, "auto")

        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 4)
        let assistant = messages[2]
        XCTAssertEqual(assistant["role"] as? String, "assistant")
        XCTAssertEqual(assistant["content"] as? String, "")
        XCTAssertEqual(assistant["reasoning_content"] as? String, "先想想")
        let calls = try XCTUnwrap(assistant["tool_calls"] as? [[String: Any]])
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0]["id"] as? String, "call_1")
        XCTAssertEqual(calls[0]["type"] as? String, "function")
        let callFn = try XCTUnwrap(calls[0]["function"] as? [String: Any])
        XCTAssertEqual(callFn["name"] as? String, "get_time")
        XCTAssertEqual(callFn["arguments"] as? String, "{}")

        let tool = messages[3]
        XCTAssertEqual(tool["role"] as? String, "tool")
        XCTAssertEqual(tool["tool_call_id"] as? String, "call_1")
        XCTAssertEqual(tool["content"] as? String, "{\"ok\":true}")
        XCTAssertNil(tool["reasoning_content"])
        XCTAssertNil(tool["tool_calls"])
    }

    func testChatMessageCodableSkipsMemoryOnlyFields() throws {
        let message = ChatMessage(
            role: "assistant", content: "",
            toolCallID: "call_1",
            toolCalls: [ModelToolCall(id: "call_1", name: "get_time", arguments: "{}")],
            reasoning: "先想想"
        )
        let data = try JSONEncoder().encode(message)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["role", "content"])
        XCTAssertNil(object["tool_calls"])
        XCTAssertNil(object["tool_call_id"])
        XCTAssertNil(object["reasoning_content"])

        let decoded = try JSONDecoder().decode(ChatMessage.self, from: Data(#"{"role":"user","content":"早"}"#.utf8))
        XCTAssertNil(decoded.toolCallID)
        XCTAssertNil(decoded.toolCalls)
        XCTAssertNil(decoded.reasoning)
        XCTAssertEqual(decoded.content, "早")
    }

    func testStreamRetriesOn429ThenSucceeds() async throws {
        let session = makeSession()
        let counter = P32Counter()
        MockURLProtocol.setHandler { request in
            if counter.next() == 1 {
                return self.respond(request, status: 429, body: #"{"error":{"message":"rate limit"}}"#)
            }
            return self.respondSSE(request, body: self.okStreamBody(text: "重试成功"))
        }
        let recorder = P32DelayRecorder()
        let policy = StreamRetryPolicy(sleep: { recorder.append($0) })
        let client = MiniMaxClient(session: session, apiKeyProvider: { "sk-test" }, streamRetry: policy)
        let response = try await client.stream(
            ModelRequest(model: "MiniMax-M4", messages: [ChatMessage(role: "user", content: "早")])
        )
        XCTAssertEqual(response.text, "重试成功")
        XCTAssertEqual(MockURLProtocol.requestCount, 2)
        XCTAssertEqual(recorder.delays, [1])
    }

    func testStreamRetriesOn5xxAndExhaustsAfterTwoRetries() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 503, body: #"{"error":{"message":"boom"}}"#)
        }
        let recorder = P32DelayRecorder()
        let policy = StreamRetryPolicy(sleep: { recorder.append($0) })
        let client = MiniMaxClient(session: session, apiKeyProvider: { "sk-test" }, streamRetry: policy)
        do {
            _ = try await client.stream(
                ModelRequest(model: "MiniMax-M4", messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("503 必须最终失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .server(status: 503, message: "boom"))
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 3, "首次 + 最多 2 次重试")
        XCTAssertEqual(recorder.delays, [1, 2])
    }

    func testStreamDoesNotRetry401() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 401, body: #"{"error":{"message":"login fail"}}"#)
        }
        let recorder = P32DelayRecorder()
        let policy = StreamRetryPolicy(sleep: { recorder.append($0) })
        let client = MiniMaxClient(session: session, apiKeyProvider: { "sk-test" }, streamRetry: policy)
        do {
            _ = try await client.stream(
                ModelRequest(model: "MiniMax-M4", messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("401 必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .unauthorized(status: 401))
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 1)
        XCTAssertTrue(recorder.delays.isEmpty)
    }

    func testStreamRetriesOnTruncatedStream() async throws {
        let session = makeSession()
        let counter = P32Counter()
        MockURLProtocol.setHandler { request in
            if counter.next() == 1 {
                // 只有半条 content，没有 finish_reason 也没有 [DONE]：断流
                return self.respondSSE(
                    request,
                    body: self.sseEvent(#"{"id":"r1","choices":[{"index":0,"delta":{"content":"半"}}]}"#)
                )
            }
            return self.respondSSE(request, body: self.okStreamBody(text: "完整"))
        }
        let recorder = P32DelayRecorder()
        let policy = StreamRetryPolicy(sleep: { recorder.append($0) })
        let client = MiniMaxClient(session: session, apiKeyProvider: { "sk-test" }, streamRetry: policy)
        let response = try await client.stream(
            ModelRequest(model: "MiniMax-M4", messages: [ChatMessage(role: "user", content: "早")])
        )
        XCTAssertEqual(response.text, "完整")
        XCTAssertEqual(MockURLProtocol.requestCount, 2)
        XCTAssertEqual(recorder.delays, [1])
    }

    func testStreamTruncatedExhaustionReportsTransport() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respondSSE(request, body: self.sseEvent(#"{"id":"r1","choices":[{"index":0,"delta":{"content":"半"}}]}"#))
        }
        let recorder = P32DelayRecorder()
        let policy = StreamRetryPolicy(sleep: { recorder.append($0) })
        let client = MiniMaxClient(session: session, apiKeyProvider: { "sk-test" }, streamRetry: policy)
        do {
            _ = try await client.stream(
                ModelRequest(model: "MiniMax-M4", messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("断流耗尽必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .transport("流断了"))
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 3)
        XCTAssertEqual(recorder.delays, [1, 2])
    }

    func testStreamBaseRespErrorIsAPINotRetried() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respondSSE(
                request,
                body: self.sseEvent(#"{"base_resp":{"status_code":1004,"status_msg":"login fail"}}"#) + self.sseDone
            )
        }
        let recorder = P32DelayRecorder()
        let policy = StreamRetryPolicy(sleep: { recorder.append($0) })
        let client = MiniMaxClient(session: session, apiKeyProvider: { "sk-test" }, streamRetry: policy)
        do {
            _ = try await client.stream(
                ModelRequest(model: "MiniMax-M4", messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("base_resp 非零必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .api(code: 1004, message: "login fail"))
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 1)
        XCTAssertTrue(recorder.delays.isEmpty)
    }

    func testStreamEmptyReplyIsReportedWithoutRetry() async throws {
        let session = makeSession()
        let body = sseEvent(#"{"id":"r1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":0}}"#) + sseDone
        MockURLProtocol.setHandler { request in self.respondSSE(request, body: body) }
        do {
            _ = try await client(session: session).stream(
                ModelRequest(model: "MiniMax-M4", messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("空回复必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .emptyReply)
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 1)
    }

    func testStreamMissingKeyDoesNotSend() async {
        let session = makeSession()
        MockURLProtocol.setHandler { request in self.respondSSE(request, body: self.okStreamBody()) }
        do {
            _ = try await client(apiKey: nil, session: session).stream(
                ModelRequest(model: "MiniMax-M4", messages: [ChatMessage(role: "user", content: "早")])
            )
            XCTFail("没 key 必须失败")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .missingKey)
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 0)
    }
}

// MARK: - P3.2 流空闲超时（URLProtocol 中途停发 chunk）

private final class P32StallProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var callCount = 0

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        callCount = 0
    }

    static var calls: Int {
        lock.lock(); defer { lock.unlock() }
        return callCount
    }

    private static func nextCall() -> Int {
        lock.lock(); defer { lock.unlock() }
        callCount += 1
        return callCount
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let call = Self.nextCall()
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream; charset=utf-8"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

        if call == 1 {
            // 先发半条 content，然后一直不发下一块（卡住等流空闲超时）
            let partial = "data: {\"id\":\"r1\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"半\"}}]}\n\n"
            client?.urlProtocol(self, didLoad: Data(partial.utf8))
        } else {
            let body = "data: {\"id\":\"r1\",\"model\":\"MiniMax-M4\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"完整\"}}]}\n\n"
                + "data: {\"id\":\"r1\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2}}\n\n"
                + "data: [DONE]\n\n"
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

extension MiniMaxClientTests {
    func testStreamIdleTimeoutRetries() async throws {
        P32StallProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [P32StallProtocol.self]
        let session = URLSession(configuration: configuration)
        let recorder = P32DelayRecorder()
        let policy = StreamRetryPolicy(sleep: { recorder.append($0) })
        let client = MiniMaxClient(
            baseURL: URL(string: "https://stall.test/v1")!,
            session: session,
            apiKeyProvider: { "sk-test" },
            streamIdleTimeout: 0.05,
            streamRetry: policy
        )
        let response = try await client.stream(
            ModelRequest(model: "MiniMax-M4", messages: [ChatMessage(role: "user", content: "早")])
        )
        XCTAssertEqual(response.text, "完整")
        XCTAssertEqual(response.usage, TokenUsage(prompt: 5, completion: 2))
        XCTAssertEqual(P32StallProtocol.calls, 2, "第一次卡住 0.05 s 后应超时并重试")
        XCTAssertEqual(recorder.delays, [1])
    }
}
