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
