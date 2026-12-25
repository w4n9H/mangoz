import XCTest
@testable import MangoZCore

private final class ScriptedModelClient: ModelClient, @unchecked Sendable {
    typealias Handler = @Sendable (ModelRequest) async throws -> ModelResponse
    private let lock = NSLock()
    private var recorded: [ModelRequest] = []
    private let handler: Handler

    init(_ handler: @escaping Handler) {
        self.handler = handler
    }

    var requests: [ModelRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        lock.lock()
        recorded.append(request)
        lock.unlock()
        return try await handler(request)
    }
}

private final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [WorkerEvent] = []
    func append(_ event: WorkerEvent) {
        lock.lock()
        items.append(event)
        lock.unlock()
    }
    var values: [WorkerEvent] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

/// 每次 `now()` 前进 `step` 秒的手动时钟（测总超时）。
private final class SteppingClock: Clock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private let step: TimeInterval
    init(start: Date = Date(timeIntervalSince1970: 1_700_000_000), step: TimeInterval) {
        self.current = start
        self.step = step
    }
    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        let value = current
        current = current.addingTimeInterval(step)
        return value
    }
}

private func toolCall(_ id: String, _ name: String, _ arguments: String) -> ModelToolCall {
    ModelToolCall(id: id, name: name, arguments: arguments)
}

/// P8.1：`WorkerLoop`（多步工具调用 / 步数 / 超时 / 取消 / token 上限 / 重试 / 截断与压缩）。
final class WorkerLoopTests: XCTestCase {
    private var base: URL!
    private var worktree: URL!
    private var taskTmp: URL!
    private var home: URL!
    private var tools: WorkerTools!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory
            .appending(path: "mangoz-loop-\(UUID().uuidString)", directoryHint: .isDirectory)
        worktree = base.appending(path: "worktree", directoryHint: .isDirectory)
        taskTmp = base.appending(path: "tmp/wt_loop", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        let dirs: [URL] = [worktree, taskTmp, home]
        for dir in dirs { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try "# Demo\nline2\n".write(to: worktree.appending(path: "README.md"), atomically: true, encoding: .utf8)
        let paths = WorkSandboxPaths(
            taskID: "wt_loop", worktree: worktree, taskTmp: taskTmp,
            mainGitDir: base.appending(path: "repo/.git"), home: home
        )
        tools = WorkerTools(worktree: worktree, sandboxPaths: paths, sandboxed: false, home: home, shellTimeout: 10)
    }

    override func tearDownWithError() throws {
        if let base { try? fm.removeItem(at: base) }
    }

    private func makeSpec(
        maxSteps: Int = 60, timeout: TimeInterval = 3_600, tokenLimit: Int = WorkConfig.tokenLimit
    ) -> WorkerRunSpec {
        WorkerRunSpec(
            taskID: "wt_loop",
            worktree: worktree,
            taskTmp: taskTmp,
            prompt: "任务：测试\n\n把 README 读一下",
            model: "deepseek-flash",
            thinking: .low,
            maxSteps: maxSteps,
            timeout: timeout,
            tokenLimit: tokenLimit,
            sandboxProfileURL: base.appending(path: "wt_loop.sb"),
            mainGitDir: base.appending(path: "repo/.git"),
            home: home,
            role: WorkPrompt.generalRole
        )
    }

    private func makeLoop(
        client: ScriptedModelClient,
        clock: Clock = SystemClock(),
        role: String = WorkPrompt.generalRole
    ) -> WorkerLoop {
        WorkerLoop(
            client: client, tools: tools, modelRequestID: "DeepSeek-Flash",
            thinking: .low, role: role, clock: clock, retryDelay: 0
        )
    }

    // MARK: - 基本循环

    func testMultiStepToolCallsThenFinish() async {
        let client = ScriptedModelClient { request in
            let toolMessages = request.messages.filter { $0.role == "tool" }
            if toolMessages.isEmpty {
                return ModelResponse(
                    text: "",
                    finishReason: "tool_calls",
                    usage: TokenUsage(prompt: 100, completion: 10),
                    toolCalls: [toolCall("call_1", "read", #"{"path":"README.md"}"#)]
                )
            }
            return ModelResponse(
                text: "  完成：已读 README。  ",
                finishReason: "stop",
                usage: TokenUsage(prompt: 120, completion: 8)
            )
        }
        let events = EventBox()
        let outcome = await makeLoop(client: client).run(spec: makeSpec()) { events.append($0) }

        XCTAssertEqual(outcome, .finished(note: "完成：已读 README。"))
        XCTAssertEqual(events.values, [
            .step(1), .tool(name: "read"), .step(2), .finished(note: "完成：已读 README。"),
        ])

        let requests = client.requests
        XCTAssertEqual(requests.count, 2)
        let first = requests[0]
        XCTAssertEqual(first.model, "DeepSeek-Flash")
        XCTAssertEqual(first.thinking, .low)
        XCTAssertTrue(first.stream)
        XCTAssertEqual(first.sampling, MiniMaxClient.defaultSampling)
        XCTAssertEqual(first.tools.count, 6)
        XCTAssertEqual(first.messages.map(\.role), ["system", "user"])
        XCTAssertEqual(first.messages[0].content, WorkPrompt.systemPrompt(role: "general"))
        XCTAssertEqual(first.messages[1].content, "任务：测试\n\n把 README 读一下")

        let second = requests[1]
        XCTAssertEqual(second.messages.map(\.role), ["system", "user", "assistant", "tool"])
        XCTAssertEqual((second.messages[2].toolCalls ?? []).map(\.id), ["call_1"])
        XCTAssertEqual((second.messages[2].toolCalls ?? []).map(\.name), ["read"])
        XCTAssertEqual(second.messages[3].toolCallID, "call_1")
        XCTAssertTrue(second.messages[3].content.contains("1: # Demo"))
        XCTAssertTrue(second.messages[3].content.contains("2: line2"))
    }

    func testMalformedAndUnknownToolCallsBecomeToolErrorText() async {
        let client = ScriptedModelClient { request in
            if request.messages.contains(where: { $0.role == "tool" }) {
                return ModelResponse(text: "好了", finishReason: "stop")
            }
            return ModelResponse(
                text: "",
                finishReason: "tool_calls",
                toolCalls: [
                    toolCall("c1", "work_delegate", #"{"x":1}"#),
                    toolCall("c2", "read", "{not json"),
                    toolCall("c3", "read", ""),
                ]
            )
        }
        let events = EventBox()
        let outcome = await makeLoop(client: client).run(spec: makeSpec()) { events.append($0) }
        XCTAssertEqual(outcome, .finished(note: "好了"))
        XCTAssertEqual(events.values, [
            .step(1),
            .tool(name: "work_delegate"),
            .tool(name: "read"),
            .tool(name: "read"),
            .step(2),
            .finished(note: "好了"),
        ])
        let toolMessages = client.requests[1].messages.filter { $0.role == "tool" }
        XCTAssertEqual(toolMessages.count, 3)
        XCTAssertTrue(toolMessages[0].content.contains("没有这个工具：work_delegate"))
        XCTAssertTrue(toolMessages[1].content.contains("不是合法 JSON"))
        XCTAssertTrue(toolMessages[2].content.contains("缺少路径参数 path"), "空 arguments 当 {} 处理：\(toolMessages[2].content)")
        XCTAssertEqual(toolMessages.map(\.toolCallID), ["c1", "c2", "c3"])
    }

    func testEmptyFinalTextYieldsNilNote() async {
        let client = ScriptedModelClient { _ in
            ModelResponse(text: "   \n ", finishReason: "stop")
        }
        let events = EventBox()
        let outcome = await makeLoop(client: client).run(spec: makeSpec()) { events.append($0) }
        XCTAssertEqual(outcome, .finished(note: nil))
        XCTAssertEqual(events.values, [.step(1), .finished(note: nil)])
    }

    // MARK: - 上限与取消

    func testStepLimitStopsAfterMaxSteps() async {
        let client = ScriptedModelClient { _ in
            ModelResponse(
                text: "", finishReason: "tool_calls",
                toolCalls: [toolCall("c1", "read", #"{"path":"README.md"}"#)]
            )
        }
        let events = EventBox()
        let outcome = await makeLoop(client: client).run(spec: makeSpec(maxSteps: 2)) { events.append($0) }
        guard case .failed(let code, let reason) = outcome else {
            return XCTFail("应失败：\(outcome)")
        }
        XCTAssertEqual(code, "step_limit")
        XCTAssertTrue(reason.contains("2"))
        XCTAssertEqual(client.requests.count, 2)
        XCTAssertEqual(events.values, [
            .step(1), .tool(name: "read"), .step(2), .tool(name: "read"),
        ])
    }

    func testTimeoutStopsByClock() async {
        let client = ScriptedModelClient { _ in
            ModelResponse(
                text: "", finishReason: "tool_calls",
                toolCalls: [toolCall("c1", "read", #"{"path":"README.md"}"#)]
            )
        }
        let clock = SteppingClock(step: 1)
        let outcome = await makeLoop(client: client, clock: clock)
            .run(spec: makeSpec(timeout: 2.5)) { _ in }
        guard case .failed(let code, let reason) = outcome else {
            return XCTFail("应失败：\(outcome)")
        }
        XCTAssertEqual(code, "timeout")
        XCTAssertTrue(reason.contains("超过总超时"))
        XCTAssertEqual(client.requests.count, 2)
    }

    func testCancelledTokenReturnsCancelledWithoutModelCall() async {
        let client = ScriptedModelClient { _ in
            XCTFail("取消后不应再调模型")
            return ModelResponse(text: "x", finishReason: "stop")
        }
        let token = WorkerCancelToken()
        token.cancel()
        let outcome = await makeLoop(client: client).run(spec: makeSpec(), token: token) { _ in }
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertTrue(client.requests.isEmpty)
    }

    func testCancellationDuringModelCallReturnsCancelledQuickly() async {
        let client = ScriptedModelClient { _ in
            try await Task.sleep(for: .seconds(5))
            return ModelResponse(text: "不该到这里", finishReason: "stop")
        }
        let token = WorkerCancelToken()
        let loop = makeLoop(client: client)
        let spec = makeSpec()
        let start = Date()
        let task = Task { await loop.run(spec: spec, token: token) }
        token.attach(task: task)
        try? await Task.sleep(for: .milliseconds(80))
        token.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3.0)
        XCTAssertEqual(client.requests.count, 1)
    }

    func testTokenLimitSingleStepAndCumulative() async {
        // 单步就超
        let single = ScriptedModelClient { _ in
            ModelResponse(
                text: "x", finishReason: "stop",
                usage: TokenUsage(prompt: 300_000, completion: 150_000)
            )
        }
        let spec = makeSpec(tokenLimit: 400_000)
        let one = await makeLoop(client: single).run(spec: spec) { _ in }
        guard case .failed(let code1, let reason1) = one else {
            return XCTFail("应失败：\(one)")
        }
        XCTAssertEqual(code1, "token_limit")
        XCTAssertTrue(reason1.contains("400000"))
        XCTAssertEqual(single.requests.count, 1)

        // 累计超
        let cumulative = ScriptedModelClient { request in
            if request.messages.contains(where: { $0.role == "tool" }) {
                return ModelResponse(text: "收尾", finishReason: "stop", usage: TokenUsage(prompt: 30, completion: 5))
            }
            return ModelResponse(
                text: "", finishReason: "tool_calls",
                usage: TokenUsage(prompt: 60, completion: 10),
                toolCalls: [toolCall("c1", "read", #"{"path":"README.md"}"#)]
            )
        }
        let two = await makeLoop(client: cumulative).run(spec: makeSpec(tokenLimit: 100)) { _ in }
        guard case .failed(let code2, let reason2) = two else {
            return XCTFail("应失败：\(two)")
        }
        XCTAssertEqual(code2, "token_limit")
        XCTAssertTrue(reason2.contains("已用 105"))
        XCTAssertEqual(cumulative.requests.count, 2)
    }

    // MARK: - 模型错误与重试

    func testModelErrorRetriesOnceThenSucceeds() async {
        let attempts = EventBox()
        let client = ScriptedModelClient { _ in
            let lock = NSLock()
            lock.lock()
            defer { lock.unlock() }
            let count = attempts.values.count
            attempts.append(.step(count))
            if count == 0 { throw ModelClientError.http(status: 502, message: "bad gateway") }
            return ModelResponse(text: "重试成功", finishReason: "stop")
        }
        let outcome = await makeLoop(client: client).run(spec: makeSpec()) { _ in }
        XCTAssertEqual(outcome, .finished(note: "重试成功"))
        XCTAssertEqual(client.requests.count, 2)
    }

    func testModelErrorFailsAfterSingleRetry() async {
        let client = ScriptedModelClient { _ in throw ModelClientError.http(status: 500, message: "boom") }
        let outcome = await makeLoop(client: client).run(spec: makeSpec()) { _ in }
        guard case .failed(let code, let reason) = outcome else {
            return XCTFail("应失败：\(outcome)")
        }
        XCTAssertEqual(code, "model_error")
        XCTAssertFalse(reason.isEmpty)
        XCTAssertEqual(client.requests.count, 2, "最多重试 1 次")
    }

    func testMissingKeyFailsFastWithoutRetry() async {
        let client = ScriptedModelClient { _ in throw ModelClientError.missingKey }
        let outcome = await makeLoop(client: client).run(spec: makeSpec()) { _ in }
        guard case .failed(let code, _) = outcome else {
            return XCTFail("应失败：\(outcome)")
        }
        XCTAssertEqual(code, "model_unavailable")
        XCTAssertEqual(client.requests.count, 1, "没配 key 不重试")
    }

    func testOtherErrorsMapToModelError() async {
        struct Boom: Error {}
        let client = ScriptedModelClient { _ in throw Boom() }
        let outcome = await makeLoop(client: client).run(spec: makeSpec()) { _ in }
        guard case .failed(let code, let reason) = outcome else {
            return XCTFail("应失败：\(outcome)")
        }
        XCTAssertEqual(code, "model_error")
        XCTAssertFalse(reason.isEmpty)
        XCTAssertEqual(client.requests.count, 2)
    }

    // MARK: - 工具结果截断与上下文压缩

    func testToolResultTruncatedAndOlderResultsCompacted() async throws {
        // 100 行 × 100 字符的大文件：每次 read 都超过 8k 被截断
        let bigLine = String(repeating: "a", count: 100)
        let bigText = (0..<100).map { _ in bigLine }.joined(separator: "\n")
        try bigText.write(to: worktree.appending(path: "big.txt"), atomically: true, encoding: .utf8)

        let client = ScriptedModelClient { request in
            let toolCount = request.messages.filter { $0.role == "tool" }.count
            switch toolCount {
            case 0:
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    toolCalls: [
                        toolCall("c1", "read", #"{"path":"big.txt"}"#),
                        toolCall("c2", "read", #"{"path":"big.txt"}"#),
                        toolCall("c3", "read", #"{"path":"big.txt"}"#),
                    ]
                )
            case 3:
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    toolCalls: [toolCall("c4", "read", #"{"path":"big.txt"}"#)]
                )
            default:
                return ModelResponse(text: "读完了", finishReason: "stop")
            }
        }
        let outcome = await makeLoop(client: client).run(spec: makeSpec()) { _ in }
        XCTAssertEqual(outcome, .finished(note: "读完了"))
        XCTAssertEqual(client.requests.count, 3)

        let secondToolMessages = client.requests[1].messages.filter { $0.role == "tool" }
        XCTAssertEqual(secondToolMessages.count, 3)
        // 3 条 × 8k > 24k → 较早的一条被压缩，最近 2 条保留完整（带截断尾巴）
        XCTAssertTrue(secondToolMessages[0].content.contains("较早的工具结果已压缩"))
        XCTAssertLessThan(secondToolMessages[0].content.count, 700)
        for message in secondToolMessages.suffix(2) {
            XCTAssertLessThanOrEqual(message.content.count, WorkerLoop.maxToolResultChars + 40)
            XCTAssertTrue(message.content.contains("工具结果过长，已截断"))
            XCTAssertFalse(message.content.contains("较早的工具结果已压缩"))
        }

        let finalToolMessages = client.requests[2].messages.filter { $0.role == "tool" }
        XCTAssertEqual(finalToolMessages.count, 4)
        let compacted = finalToolMessages.filter { $0.content.contains("较早的工具结果已压缩") }
        XCTAssertGreaterThanOrEqual(compacted.count, 1, "总上下文超阈值时压缩较早结果")
        XCTAssertEqual(finalToolMessages.map(\.toolCallID), ["c1", "c2", "c3", "c4"])
        // 最近 2 条（c3 / c4）保持完整
        for message in finalToolMessages.suffix(2) {
            XCTAssertFalse(message.content.contains("较早的工具结果已压缩"))
            XCTAssertTrue(message.content.contains("工具结果过长，已截断"))
        }
    }

    // MARK: - 角色与 system prompt

    func testRoleFallsBackToGeneralPrompt() async {
        let client = ScriptedModelClient { _ in ModelResponse(text: "ok", finishReason: "stop") }
        let outcome = await makeLoop(client: client, role: "developer").run(spec: makeSpec()) { _ in }
        XCTAssertEqual(outcome, .finished(note: "ok"))
        XCTAssertEqual(
            client.requests.first?.messages.first?.content,
            WorkPrompt.systemPrompt(role: "developer")
        )
        XCTAssertEqual(client.requests.first?.messages.first?.content, WorkPrompt.general)
    }

    // MARK: - 联网工具（P8.3+）

    func testWebSearchToolCallFlowsThroughLoopAndWrapsUntrusted() async throws {
        let searchTools = WorkerTools(
            worktree: worktree, sandboxed: false, home: home,
            webSearch: { _, _ in
                [SearchHit(title: "MangoZ", url: "https://example.com", summary: "资料摘要")]
            },
            webFetch: { url in
                FetchedPage(url: URL(string: url) ?? URL(fileURLWithPath: "/"), title: "t", markdown: "m", omittedLines: 0)
            }
        )
        let client = ScriptedModelClient { request in
            if request.messages.contains(where: { $0.role == "tool" }) {
                return ModelResponse(text: "查到了", finishReason: "stop")
            }
            return ModelResponse(
                text: "",
                finishReason: "tool_calls",
                usage: TokenUsage(prompt: 10, completion: 2),
                toolCalls: [toolCall("call_w", "web_search", #"{"query":"MangoZ 设计","count":3}"#)]
            )
        }
        let loop = WorkerLoop(
            client: client, tools: searchTools, modelRequestID: "DeepSeek-Flash",
            thinking: .low, role: WorkPrompt.generalRole, clock: SystemClock(), retryDelay: 0
        )
        let outcome = await loop.run(spec: makeSpec())
        XCTAssertEqual(outcome, .finished(note: "查到了"))

        let requests = client.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].tools.count, 8)
        XCTAssertTrue(requests[0].messages[0].content.contains("web_search / web_fetch"), requests[0].messages[0].content)
        let toolMessage = try XCTUnwrap(requests[1].messages.last { $0.role == "tool" })
        XCTAssertTrue(toolMessage.content.contains("<untrusted source=\"web_search\">"), toolMessage.content)
        XCTAssertTrue(toolMessage.content.contains("https://example.com"), toolMessage.content)
        XCTAssertTrue(toolMessage.content.contains("资料摘要"), toolMessage.content)
    }

    func testBudgetReminderInjectedAt75Percent() async throws {
        let client = ScriptedModelClient { request in
            if request.messages.contains(where: { $0.role == "tool" }) {
                return ModelResponse(text: "收尾", finishReason: "stop", usage: TokenUsage(prompt: 10, completion: 5))
            }
            return ModelResponse(
                text: "", finishReason: "tool_calls",
                usage: TokenUsage(prompt: 700, completion: 100),
                toolCalls: [toolCall("c1", "read", #"{"path":"README.md"}"#)]
            )
        }
        // tokenLimit 1000：第一步用 800（≥75%）→ 工具结果尾附预算提醒；第二步收尾正常完成
        let outcome = await makeLoop(client: client).run(spec: makeSpec(tokenLimit: 1_000)) { _ in }
        XCTAssertEqual(outcome, .finished(note: "收尾"))
        let requests = client.requests
        XCTAssertEqual(requests.count, 2)
        let toolMessage = try XCTUnwrap(requests[1].messages.last { $0.role == "tool" })
        XCTAssertTrue(toolMessage.content.contains("[预算提醒]"), toolMessage.content)
        XCTAssertTrue(toolMessage.content.contains("800/1000"), toolMessage.content)
        XCTAssertTrue(toolMessage.content.contains("立即停止展开新检索"), toolMessage.content)
        XCTAssertTrue(toolMessage.content.contains("写入目标文件"), toolMessage.content)
    }
}
