import XCTest
import MangoZKit
@testable import MangoZCore

/// P3.3：DeepSeek Search & Fetch 客户端（请求形状 / 解析 / 重试 / 失败归类）+ `TextBudget`。
final class WebToolsTests: XCTestCase {
    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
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
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: 4096)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    // MARK: - Search

    func testSearchRequestShapeAndParsing() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: """
            {"results":[
              {"title":"上海天气","url":"https://www.weather.com.cn/x","summary":"周末降温","snippet":"ignored",
               "content":"","rerank_score":2.22,"authority":4,"site_name":"中国天气网","date":"2026-12-18"},
              {"title":"无 url 的条目","summary":"应被丢弃"},
              {"title":"第二条","url":"https://example.com/b","snippet":"快照兜底","rerank_score":1.5,"authority":2}
            ]}
            """)
        }
        let client = SearchClient(key: "sk-ds", session: session, policy: .immediate())
        let hits = try await client.search("上海今天天气", count: 3, needContent: false)
        XCTAssertEqual(hits.count, 2, "没有 url 的条目要丢掉")
        XCTAssertEqual(hits[0].title, "上海天气")
        XCTAssertEqual(hits[0].url, "https://www.weather.com.cn/x")
        XCTAssertEqual(hits[0].summary, "周末降温")
        XCTAssertEqual(hits[0].score, 2.22)
        XCTAssertEqual(hits[0].authority, 4)
        XCTAssertEqual(hits[0].siteName, "中国天气网")
        XCTAssertEqual(hits[0].date, "2026-12-18")
        XCTAssertEqual(hits[1].summary, "快照兜底", "summary 缺失时用 snippet")

        let recorded = try XCTUnwrap(MockURLProtocol.lastRequest)
        XCTAssertEqual(recorded.httpMethod, "POST")
        XCTAssertEqual(recorded.url?.absoluteString, "https://api.deepseek.com/v1/tools/search")
        XCTAssertEqual(recorded.value(forHTTPHeaderField: "Authorization"), "Bearer sk-ds")
        XCTAssertEqual(recorded.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(recorded.value(forHTTPHeaderField: "Accept"), "application/json")

        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(bodyData(recorded))) as? [String: Any])
        XCTAssertEqual(json["query"] as? String, "上海今天天气")
        XCTAssertEqual(json["count"] as? Int, 3)
        XCTAssertEqual(json["need_content"] as? Bool, false)
    }

    // MARK: - Fetch

    func testFetchRequestShapeAndParsing() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 200, body: """
            {"title":"Example Domain","content":"# Example\\n这是正文"}
            """)
        }
        let client = FetchClient(key: "sk-ds", session: session, policy: .immediate())
        let page = try await client.fetch("https://example.com/page")
        XCTAssertEqual(page.title, "Example Domain")
        XCTAssertTrue(page.markdown.contains("这是正文"))
        XCTAssertEqual(page.omittedLines, 0)

        let recorded = try XCTUnwrap(MockURLProtocol.lastRequest)
        XCTAssertEqual(recorded.url?.absoluteString, "https://api.deepseek.com/v1/tools/fetch")
        XCTAssertEqual(recorded.value(forHTTPHeaderField: "Authorization"), "Bearer sk-ds")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(bodyData(recorded))) as? [String: Any])
        XCTAssertEqual(json["url"] as? String, "https://example.com/page")
    }

    func testFetchBlocksInternalHostBeforeNetwork() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in self.respond(request, status: 200, body: "{}") }
        let client = FetchClient(key: "sk-ds", session: session, policy: .immediate())
        do {
            _ = try await client.fetch("http://127.0.0.1/secret")
            XCTFail("内网地址应在本地被拒")
        } catch let error as UrlGuardError {
            guard case .internalHost = error else { return XCTFail("期望 internalHost，得到 \(error)") }
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 0, "本地拒绝不应发请求")
    }

    // MARK: - 错误 / 重试

    func testRetryOn429ThenSuccess() async throws {
        let session = makeSession()
        let counter = Counter()
        MockURLProtocol.setHandler { request in
            if counter.next() == 1 {
                return self.respond(request, status: 429, body: #"{"error":{"message":"rate limit"}}"#)
            }
            return self.respond(request, status: 200, body: #"{"results":[{"title":"ok","url":"https://a.com"}]}"#)
        }
        let client = SearchClient(key: "sk-ds", session: session, policy: RetryPolicy(maxAttempts: 3, sleep: { _ in }))
        let hits = try await client.search("q")
        XCTAssertEqual(hits.map(\.title), ["ok"])
        XCTAssertEqual(MockURLProtocol.requestCount, 2)
    }

    func testRetryExhaustionOn5xx() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { request in
            self.respond(request, status: 503, body: #"{"error":{"message":"upstream busy"}}"#)
        }
        let client = SearchClient(key: "sk-ds", session: session, policy: RetryPolicy(maxAttempts: 3, sleep: { _ in }))
        do {
            _ = try await client.search("q")
            XCTFail("应耗尽重试后抛错")
        } catch let error as WebToolError {
            guard case .server(let status, let message) = error else {
                return XCTFail("期望 server，得到 \(error)")
            }
            XCTAssertEqual(status, 503)
            XCTAssertTrue(message.contains("upstream busy"))
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 3)
    }

    func testNoRetryOn401And402() async throws {
        for status in [401, 402] {
            let session = makeSession()
            let counter = Counter()
            MockURLProtocol.setHandler { request in
                _ = counter.next()
                return self.respond(request, status: status, body: #"{"error":{"message":"nope"}}"#)
            }
            let client = SearchClient(key: "sk-ds", session: session, policy: RetryPolicy(maxAttempts: 5, sleep: { _ in }))
            do {
                _ = try await client.search("q")
                XCTFail("\(status) 不应成功")
            } catch let error as WebToolError {
                if status == 401 {
                    XCTAssertEqual(error.errorKind, .toolFailed)
                    XCTAssertTrue(error.message.contains("DeepSeek key 没通过校验（401）"), error.message)
                } else {
                    XCTAssertTrue(error.message.contains("余额不够"), error.message)
                }
            }
            XCTAssertEqual(MockURLProtocol.requestCount, 1, "\(status) 不重试")
        }
    }

    func testFetch403And404ReportUnreadablePage() async throws {
        for status in [403, 404] {
            let session = makeSession()
            MockURLProtocol.setHandler { request in
                self.respond(request, status: status, body: #"{"error":{"message":"failed to fetch URL (request_id: x)"}}"#)
            }
            let client = FetchClient(key: "sk-ds", session: session, policy: RetryPolicy(maxAttempts: 5, sleep: { _ in }))
            do {
                _ = try await client.fetch("https://www.zhihu.com/question/1")
                XCTFail("\(status) 应失败")
            } catch let error as WebToolError {
                guard case .notFound = error else { return XCTFail("期望 notFound，得到 \(error)") }
                XCTAssertEqual(error.errorKind, .toolFailed)
                XCTAssertTrue(error.message.contains("读不出正文"), error.message)
            }
            XCTAssertEqual(MockURLProtocol.requestCount, 1, "\(status) 不重试")
        }
    }

    func testNetworkErrorRetriesThenReportsNet() async throws {
        let session = makeSession()
        MockURLProtocol.setHandler { _ in
            throw URLError(.cannotConnectToHost)
        }
        let client = SearchClient(key: "sk-ds", session: session, policy: RetryPolicy(maxAttempts: 2, sleep: { _ in }))
        do {
            _ = try await client.search("q")
            XCTFail("应失败")
        } catch let error as WebToolError {
            XCTAssertEqual(error.errorKind, .net)
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 2)
    }

    // MARK: - TextBudget / ToolLimits

    func testTextBudgetTruncatesByLinesAndBytes() {
        let lines = (1...2500).map { "line \($0)" }.joined(separator: "\n")
        let trimmed = TextBudget.truncate(lines)
        XCTAssertEqual(trimmed.omittedLines, 500)
        XCTAssertEqual(trimmed.text.split(separator: "\n").count, ToolLimits.maxLines)

        let single = String(repeating: "a", count: 100_000)
        let one = TextBudget.truncate(single)
        XCTAssertEqual(one.text.utf8.count, ToolLimits.maxBytes)
        XCTAssertEqual(one.omittedLines, 1, "超长单行按整行算截掉 1 行")

        let preview = TextBudget.preview(String(repeating: "字", count: 10), limit: 4)
        XCTAssertEqual(preview, "字字字字…")
        // 多字节不被劈开
        let multibyte = String(repeating: "好", count: 50)
        let prefix = TextBudget.bytePrefix(Substring(multibyte), limit: 10)
        XCTAssertEqual(prefix, "好好好", "10 字节 = 3 个汉字（9 字节）")
    }
}

/// 线程安全的计数器（mock handler 里用）。
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
}
