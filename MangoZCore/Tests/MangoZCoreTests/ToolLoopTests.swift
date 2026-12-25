import XCTest
import MangoZKit
@testable import MangoZCore

// MARK: - 测试夹具

private final class TurnIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return String(format: "t_%04x", value)
    }
}

private final class ScriptedModelClient: ModelClient, @unchecked Sendable {
    typealias Handler = @Sendable (ModelRequest, Int) async throws -> ModelResponse
    private let lock = NSLock()
    private var recorded: [ModelRequest] = []
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var requests: [ModelRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recorded.count
    }

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        lock.lock()
        recorded.append(request)
        let index = recorded.count - 1
        lock.unlock()
        return try await handler(request, index)
    }
}

private final class TestClock: Clock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date) {
        self.current = date
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class ProgressModelClient: ModelClient, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        throw ModelClientError.invalidResponse("unused")
    }

    func stream(
        _ request: ModelRequest,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> ModelResponse {
        try await stream(request, onDelta: onDelta, onReasoning: { _ in })
    }

    func stream(
        _ request: ModelRequest,
        onDelta: @escaping @Sendable (String) -> Void,
        onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> ModelResponse {
        lock.lock()
        calls += 1
        let call = calls
        lock.unlock()
        if call == 1 {
            onReasoning("先看看文件")
            return ModelResponse(
                text: "", finishReason: "tool_calls",
                usage: TokenUsage(prompt: 10, completion: 5), reasoning: "先看看文件",
                toolCalls: [ModelToolCall(id: "c1", name: "read", arguments: "{\"path\":\"f1.txt\"}")]
            )
        }
        onReasoning("读完了")
        onDelta("读到")
        onDelta("了。")
        return ModelResponse(
            text: "读到了。", usage: TokenUsage(prompt: 10, completion: 5), reasoning: "读完了"
        )
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AgentProgress] = []

    func append(_ event: AgentProgress) {
        lock.lock()
        items.append(event)
        lock.unlock()
    }

    var values: [AgentProgress] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

/// 记录只读 / 写类工具的最大并发度；先延迟再调真实执行器（账本事件都是真的）。
private final class ConcurrencyProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var activeRead = 0
    private var activeWrite = 0
    private var _maxRead = 0
    private var _maxWrite = 0
    private var _writeOverlappedRead = false

    func enter(readOnly: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if readOnly {
            activeRead += 1
            _maxRead = max(_maxRead, activeRead)
        } else {
            activeWrite += 1
            _maxWrite = max(_maxWrite, activeWrite)
            if activeRead > 0 { _writeOverlappedRead = true }
        }
    }

    func leave(readOnly: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if readOnly {
            activeRead -= 1
        } else {
            activeWrite -= 1
        }
    }

    var maxRead: Int {
        lock.lock()
        defer { lock.unlock() }
        return _maxRead
    }

    var maxWrite: Int {
        lock.lock()
        defer { lock.unlock() }
        return _maxWrite
    }

    var writeOverlappedRead: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _writeOverlappedRead
    }
}

private struct ProbedRunner: ToolRunning {
    let inner: ToolExecutor
    let probe: ConcurrencyProbe
    let delayNanos: UInt64

    func execute(
        callID: String, tool: String, arguments: JSONValue, turn: String?
    ) async throws -> ToolExecution {
        let readOnly = inner.isReadOnly(tool: tool, arguments: arguments)
        probe.enter(readOnly: readOnly)
        defer { probe.leave(readOnly: readOnly) }
        try await Task.sleep(nanoseconds: delayNanos)
        return try await inner.execute(callID: callID, tool: tool, arguments: arguments, turn: turn)
    }

    func isReadOnly(tool: String, arguments: JSONValue) -> Bool {
        inner.isReadOnly(tool: tool, arguments: arguments)
    }
}

/// 不写账本的假执行器（只用来快速跑满默认 200 步上限）。
private struct FakeRunner: ToolRunning {
    func execute(
        callID: String, tool: String, arguments: JSONValue, turn: String?
    ) async throws -> ToolExecution {
        ToolExecution(status: .ok, content: "ok", summary: "ok", modelContent: "ok")
    }

    func isReadOnly(tool: String, arguments: JSONValue) -> Bool {
        true
    }
}

/// P3.4：手写 loop = 流式请求 + 工具批调度 + 截断 + 绕圈 / 步数 / 墙钟收口 + 出卡即停。
final class ToolLoopTests: XCTestCase {
    private var base: URL!
    private var home: URL!
    private var work: URL!
    private var log: EventLog!
    private var turnIDs: TurnIDBox!
    private var writer: LedgerWriter!
    private var projector: Projector!
    private var reader: LedgerReader!
    private var executor: ToolExecutor!
    private var persona: PersonaSpec!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-loop-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        work = base.appending(path: "work", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        for index in 1...6 {
            try Data("file-\(index) 内容\n".utf8).write(to: work.appending(path: "f\(index).txt"))
        }
        var bigLines: [String] = []
        for index in 1...200 {
            bigLines.append("line \(index) 0123456789abcdefghij")
        }
        try Data(bigLines.joined(separator: "\n").utf8).write(to: work.appending(path: "big.txt"))
        persona = try TestFixtures.loadPersona()

        let ids = TurnIDBox()
        turnIDs = ids
        log = EventLog(directory: base.appending(path: "ledger", directoryHint: .isDirectory))
        writer = LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { ids.next() }))
        projector = try Projector(databaseURL: base.appending(path: "db/mangoz.sqlite"))
        reader = LedgerReader(log: log)
        executor = ToolExecutor(
            writer: writer, reader: reader, projector: projector,
            clock: FixedClock(fixedDate),
            idGen: IDGen(turn: { "t_0001" }, entity: { $0 + "0000abcd" }),
            home: home, workspaceRoots: [work],
            deepSeekKeyProvider: { nil },
            webRetry: .immediate(), approvalTTL: 1800
        )
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func makeRuntime(
        model: any ModelClient,
        tools: (any ToolRunning)? = nil,
        deepSeekKey: String? = nil,
        maxSteps: Int = AgentRuntime.defaultMaxSteps,
        turnTimeout: TimeInterval = AgentRuntime.defaultTurnTimeout,
        clock: Clock = FixedClock(Date(timeIntervalSince1970: 1_800_000_000)),
        onProgress: AgentProgressHandler? = nil
    ) -> AgentRuntime {
        let runner: any ToolRunning = tools ?? executor
        let key = deepSeekKey
        return AgentRuntime(
            root: base, writer: writer, projector: projector, model: model,
            clock: clock, persona: persona,
            tools: runner,
            deepSeekKeyProvider: { key },
            maxSteps: maxSteps, turnTimeout: turnTimeout,
            onProgress: onProgress
        )
    }

    private static func toolCall(_ id: String, _ name: String, _ args: JSONValue) -> ModelToolCall {
        let encoder = JSONEncoder()
        let data = (try? encoder.encode(args)) ?? Data("{}".utf8)
        return ModelToolCall(id: id, name: name, arguments: String(decoding: data, as: UTF8.self))
    }

    private func toolResults(_ events: [LedgerEvent]) -> [ToolResultPayload] {
        events.filter { $0.type == .toolResult }.map { ToolResultPayload(json: $0.payload) }
    }

    // MARK: - 上限 & 收口

    func testDefaultStepLimitIsTwoHundredSteps() {
        XCTAssertEqual(AgentRuntime.defaultMaxSteps, 200)
        XCTAssertEqual(AgentRuntime.defaultTurnTimeout, 600)
        XCTAssertEqual(AgentRuntime.maxToolResultChars, 4_000)
        XCTAssertEqual(AgentRuntime.maxTurnToolChars, 12_000)
        XCTAssertEqual(AgentRuntime.loopRepeatLimit, 3)
    }

    func testDefaultLoopStopsAfterTwoHundredStepsWithWrapUp() async throws {
        let mock = ScriptedModelClient { _, index in
            let call = ModelToolCall(
                id: "c\(index)", name: "read",
                arguments: "{\"path\":\"f\((index % 6) + 1).txt\",\"offset\":\(index + 1)}"
            )
            return ModelResponse(
                text: "", finishReason: "tool_calls",
                usage: TokenUsage(prompt: 1, completion: 1),
                toolCalls: [call]
            )
        }
        let runtime = makeRuntime(model: mock, tools: FakeRunner())
        let result = try await runtime.send("一直读")

        XCTAssertEqual(mock.callCount, 200, "默认 loop 上限是 200 步，不照旧文档的 12 步")
        XCTAssertEqual(result.reply, "这件事我绕了 200 步还没做完，先停。")
        XCTAssertEqual(result.usage, TokenUsage(prompt: 200, completion: 200))
        XCTAssertEqual(result.assistantSeq, 3)
        let events = try reader.readAll()
        XCTAssertEqual(events.map(\.type), [.userMessage, .contextSnapshot, .assistantMessage])
        XCTAssertEqual(try projector.messages().last?.text, "这件事我绕了 200 步还没做完，先停。")
        XCTAssertTrue(mock.requests.allSatisfy { $0.stream })
        XCTAssertFalse(mock.requests.first?.tools.isEmpty ?? true)
    }

    func testStepLimitWrapUpWithSmallLimitRecordsGroundingAndOrdering() async throws {
        let mock = ScriptedModelClient { _, index in
            ModelResponse(
                text: "", finishReason: "tool_calls",
                usage: TokenUsage(prompt: 10, completion: 2),
                toolCalls: [Self.toolCall("c\(index)", "read", .object(["path": .string("f\(index + 1).txt")]))]
            )
        }
        let runtime = makeRuntime(model: mock, maxSteps: 3)
        let result = try await runtime.send("读三个")

        XCTAssertEqual(mock.callCount, 3, "3 步用完不再请求模型")
        XCTAssertEqual(result.reply, "这件事我绕了 3 步还没做完，先停。")
        XCTAssertEqual(result.assistantSeq, 9)
        XCTAssertEqual(result.usage, TokenUsage(prompt: 30, completion: 6))

        let events = try reader.readAll()
        XCTAssertEqual(events.map(\.seq), [1, 2, 3, 4, 5, 6, 7, 8, 9])
        XCTAssertEqual(events.map(\.type), [
            .userMessage, .contextSnapshot,
            .toolCall, .toolResult,
            .toolCall, .toolResult,
            .toolCall, .toolResult,
            .assistantMessage,
        ])
        for offset in stride(from: 2, to: 8, by: 2) {
            let call = ToolCallPayload(json: events[offset].payload)
            let output = ToolResultPayload(json: events[offset + 1].payload)
            XCTAssertEqual(call.tool, "read")
            XCTAssertEqual(output.callID, call.callID)
            XCTAssertEqual(output.status, .ok)
            XCTAssertEqual(events[offset + 1].originSeq, events[offset].seq, "tool_result.origin_seq = tool_call.seq")
        }
        let assistant = AssistantMessagePayload(json: events[8].payload)
        XCTAssertEqual(assistant.kind, "chat")
        XCTAssertEqual(assistant.text, result.reply)
        XCTAssertEqual(assistant.ctxHash, result.ctxHash)
        XCTAssertEqual(assistant.grounding, .object([
            "recall_seqs": .array([]),
            "evidence_seqs": .array([]),
            "tool_seqs": .array([.int(4), .int(6), .int(8)]),
        ]))

        // 请求形状：全部流式 + 带当轮 tools；第 2 步请求把 assistant(tool_calls) + role:"tool" 回传
        XCTAssertEqual(mock.requests.map(\.stream), [true, true, true])
        XCTAssertEqual(mock.requests[1].messages.map(\.role), ["system", "user", "assistant", "tool"])
        XCTAssertEqual(mock.requests[1].messages[2].toolCalls?.first?.id, "c0")
        XCTAssertEqual(mock.requests[1].messages[3].toolCallID, "c0")
    }

    // MARK: - 绕圈

    func testSameCallThreeTimesInARowStopsWithoutExecutingThird() async throws {
        let args = Self.toolCall("c1", "read", .object(["path": .string("f1.txt")]))
        let mock = ScriptedModelClient { _, _ in
            ModelResponse(
                text: "", finishReason: "tool_calls",
                usage: TokenUsage(prompt: 5, completion: 1),
                toolCalls: [args]
            )
        }
        let runtime = makeRuntime(model: mock)
        let result = try await runtime.send("一直同一个调用")

        XCTAssertEqual(mock.callCount, 3, "第三次同名同参就不再请求下一步")
        XCTAssertEqual(result.reply, "这件事我绕了 3 圈还卡在同一个调用上，先停。")
        let events = try reader.readAll()
        XCTAssertEqual(events.map(\.type), [
            .userMessage, .contextSnapshot,
            .toolCall, .toolResult,
            .toolCall, .toolResult,
            .assistantMessage,
        ])
        let assistant = AssistantMessagePayload(json: events.last!.payload)
        XCTAssertEqual(assistant.grounding, .object([
            "recall_seqs": .array([]),
            "evidence_seqs": .array([]),
            "tool_seqs": .array([.int(4), .int(6)]),
        ]))
    }

    // MARK: - 并发批调度

    func testReadBatchRunsAtMostFourConcurrentlyAndWriteIsSerialAfterReads() async throws {
        let reads = (1...6).map { index in
            Self.toolCall("c\(index)", "read", .object(["path": .string("f\(index).txt")]))
        }
        let writeArgs = Self.toolCall("c8", "write", .object([
            "path": .string("out.txt"), "content": .string("written"),
        ]))
        let followRead = Self.toolCall("c9", "read", .object(["path": .string("f2.txt")]))
        let writeCall = ModelToolCall(id: writeArgs.id, name: writeArgs.name, arguments: writeArgs.arguments)
        let mock = ScriptedModelClient { _, index in
            switch index {
            case 0:
                return ModelResponse(text: "", finishReason: "tool_calls", usage: TokenUsage(prompt: 1, completion: 1), toolCalls: reads)
            case 1:
                return ModelResponse(
                    text: "", finishReason: "tool_calls", usage: TokenUsage(prompt: 1, completion: 1),
                    toolCalls: [
                        Self.toolCall("c7", "read", .object(["path": .string("f1.txt"), "offset": .int(1)])),
                        writeCall,
                        followRead,
                    ]
                )
            default:
                return ModelResponse(text: "做完了。", usage: TokenUsage(prompt: 1, completion: 1))
            }
        }
        let probe = ConcurrencyProbe()
        let runner = ProbedRunner(inner: executor, probe: probe, delayNanos: 60_000_000)
        let runtime = makeRuntime(model: mock, tools: runner)
        let result = try await runtime.send("并行读再写")

        XCTAssertEqual(result.reply, "做完了。")
        XCTAssertEqual(mock.callCount, 3)
        XCTAssertEqual(probe.maxRead, 4, "只读批最多 4 并发（且确实并发到 4）")
        XCTAssertLessThanOrEqual(probe.maxRead, 4)
        XCTAssertEqual(probe.maxWrite, 1, "写类串行")
        XCTAssertFalse(probe.writeOverlappedRead, "写之前先等已发出的只读收尾")
        XCTAssertEqual(try String(contentsOf: work.appending(path: "out.txt"), encoding: .utf8), "written")

        let events = try reader.readAll()
        let calls = events.filter { $0.type == .toolCall }
        let results = events.filter { $0.type == .toolResult }
        XCTAssertEqual(calls.count, 9)
        XCTAssertEqual(results.count, 9)
        let callSeqs = Set(calls.map(\.seq))
        for out in results {
            let origin = try XCTUnwrap(out.originSeq)
            XCTAssertTrue(callSeqs.contains(origin))
            XCTAssertLessThan(origin, out.seq, "tool_call 始终先于自己的 tool_result")
        }
        let assistant = try XCTUnwrap(events.first { $0.type == .assistantMessage })
        let grounding = AssistantMessagePayload(json: assistant.payload).grounding
        XCTAssertEqual(grounding["tool_seqs"]?.arrayValue?.count, 9)
        // 第 2 步请求的历史：一条 assistant(tool_calls ×6) + 6 条 role:"tool"
        let secondMessages = mock.requests[1].messages
        XCTAssertEqual(secondMessages.map(\.role), ["system", "user", "assistant"] + Array(repeating: "tool", count: 6))
        XCTAssertEqual(secondMessages[2].toolCalls?.map(\.id), ["c1", "c2", "c3", "c4", "c5", "c6"])
        XCTAssertEqual(secondMessages.dropFirst(3).compactMap(\.toolCallID), ["c1", "c2", "c3", "c4", "c5", "c6"])
    }

    // MARK: - 截断 + <untrusted>

    func testToolResultTruncatedTo4000CharsAndUntrustedWrappedInLoop() async throws {
        let workPath = work.path
        let mock = ScriptedModelClient { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls", usage: TokenUsage(prompt: 1, completion: 1),
                    toolCalls: [
                        Self.toolCall("c1", "read", .object(["path": .string("big.txt")])),
                        Self.toolCall("c2", "shell_run", .object([
                            "command": .string("echo hi"), "cwd": .string(workPath),
                        ])),
                    ]
                )
            }
            return ModelResponse(text: "读完了。", usage: TokenUsage(prompt: 1, completion: 1))
        }
        let runtime = makeRuntime(model: mock)
        let result = try await runtime.send("读大文件和跑命令")

        XCTAssertEqual(result.reply, "读完了。")
        let events = try reader.readAll()
        let outputs = toolResults(events)
        XCTAssertEqual(outputs.count, 2)
        let readOutput = try XCTUnwrap(outputs.first { $0.tool == "read" })
        XCTAssertEqual(readOutput.status, .ok)
        XCTAssertFalse(readOutput.content.contains("<untrusted"), "账本存原文（不包壳）")
        XCTAssertTrue(readOutput.content.contains("…（截断，原长 "), readOutput.content.suffix(40).description)
        XCTAssertTrue(readOutput.content.hasSuffix("字）"))
        XCTAssertGreaterThan(readOutput.content.count, 4_000)
        XCTAssertLessThan(readOutput.content.count, 4_100, "单条结果截断到 4k 字")

        let second = mock.requests[1]
        XCTAssertEqual(second.messages.map(\.role), ["system", "user", "assistant", "tool", "tool"])
        let readMessage = second.messages[3]
        XCTAssertEqual(readMessage.toolCallID, "c1")
        XCTAssertTrue(readMessage.content.hasPrefix("<untrusted source=\"file\">\n"))
        XCTAssertTrue(readMessage.content.hasSuffix("\n</untrusted>"))
        let unwrapped = String(
            readMessage.content
                .dropFirst("<untrusted source=\"file\">\n".count)
                .dropLast("\n</untrusted>".count)
        )
        XCTAssertEqual(unwrapped, readOutput.content, "上下文里是截断后的同一份，只是包了壳")

        let shellMessage = second.messages[4]
        XCTAssertEqual(shellMessage.toolCallID, "c2")
        XCTAssertTrue(shellMessage.content.hasPrefix("<untrusted source=\"shell:"))
        XCTAssertTrue(shellMessage.content.contains("hi"))

        let assistant = try XCTUnwrap(events.first { $0.type == .assistantMessage })
        let toolSeqs = try XCTUnwrap(
            AssistantMessagePayload(json: assistant.payload).grounding["tool_seqs"]?.arrayValue
        ).compactMap(\.intValue)
        let resultSeqs = events.filter { $0.type == .toolResult }.map(\.seq).sorted()
        XCTAssertEqual(toolSeqs.sorted(), resultSeqs, "grounding.tool_seqs = 本轮 tool_result 的 seq")
    }

    // MARK: - 出卡即停

    func testPendingApprovalCardEndsTurnWithoutNextModelRequest() async throws {
        try Data("留着".utf8).write(to: work.appending(path: "flash.txt"))
        let mock = ScriptedModelClient { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls", usage: TokenUsage(prompt: 1, completion: 1),
                    toolCalls: [Self.toolCall("c1", "trash", .object(["path": .string("flash.txt")]))]
                )
            }
            return ModelResponse(text: "不该到这。", usage: TokenUsage(prompt: 1, completion: 1))
        }
        let runtime = makeRuntime(model: mock)
        let result = try await runtime.send("删掉它")

        XCTAssertNil(result.reply, "出卡即停不写 assistant_message")
        XCTAssertNil(result.assistantSeq)
        let approvalID = try XCTUnwrap(result.pendingApprovalID)
        XCTAssertEqual(mock.callCount, 1, "出卡后不再请求下一步")
        let events = try reader.readAll()
        XCTAssertEqual(events.map(\.type), [.userMessage, .contextSnapshot, .toolCall, .toolResult, .approval])
        let output = ToolResultPayload(json: events[3].payload)
        XCTAssertEqual(output.status, .pendingApproval)
        XCTAssertEqual(output.approval, approvalID)
        let approval = ApprovalPayload(json: events[4].payload)
        XCTAssertEqual(approval.id, approvalID)
        XCTAssertEqual(approval.status, .requested)
        XCTAssertEqual(approval.tool, "trash")
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appending(path: "flash.txt").path), "出卡不执行")
    }

    // MARK: - 实时进度（P3.8）

    func testProgressEventsAndThinkingCount() async throws {
        let model = ProgressModelClient()
        let recorder = ProgressRecorder()
        let runtime = makeRuntime(model: model, onProgress: { recorder.append($0) })
        let result = try await runtime.send("看看 f1.txt", channel: "m")
        XCTAssertEqual(result.reply, "读到了。")

        let events = recorder.values
        let turn = try XCTUnwrap(events.compactMap { event -> String? in
            if case .stepStarted(let turn, _) = event { return turn }
            return nil
        }.first)
        XCTAssertEqual(events, [
            .stepStarted(turn: turn, step: 1),
            .reasoningDelta(turn: turn, text: "先看看文件"),
            .toolSettled(turn: turn),
            .stepStarted(turn: turn, step: 2),
            .reasoningDelta(turn: turn, text: "读完了"),
            .textDelta(turn: turn, text: "读到"),
            .textDelta(turn: turn, text: "了。"),
            .finished(turn: turn, reply: "读到了。", pendingApproval: false),
        ])

        let ledger = try reader.readAll()
        let assistant = try XCTUnwrap(ledger.last { $0.type == .assistantMessage })
        XCTAssertEqual(AssistantMessagePayload(json: assistant.payload).thinkingCount, 2,
                       "思考次数 = 本回合模型请求步数，落 assistant_message.thinking_count")
        XCTAssertFalse(ledger.contains { event in
            ((try? LedgerCodec.encodePayloadText(event.payload)) ?? "").contains("先看看文件")
        }, "思考原文不落账")
        XCTAssertFalse(ledger.contains { event in
            ((try? LedgerCodec.encodePayloadText(event.payload)) ?? "").contains("读完了")
        }, "思考原文不进任何事件 payload")
    }

    // MARK: - 墙钟上限

    func testTurnWallClockTimeoutWrapsUp() async throws {
        let clock = TestClock(fixedDate)
        let mock = ScriptedModelClient { _, index in
            if index == 0 {
                clock.advance(700)
                return ModelResponse(
                    text: "", finishReason: "tool_calls", usage: TokenUsage(prompt: 1, completion: 1),
                    toolCalls: [Self.toolCall("c1", "read", .object(["path": .string("f1.txt")]))]
                )
            }
            return ModelResponse(text: "不该继续。", usage: TokenUsage(prompt: 1, completion: 1))
        }
        let runtime = makeRuntime(model: mock, clock: clock)
        let result = try await runtime.send("慢回合")

        XCTAssertEqual(result.reply, "这件事超过 10 分钟了，先停。")
        XCTAssertEqual(mock.callCount, 1, "墙钟到点不再请求下一步")
        let events = try reader.readAll()
        XCTAssertEqual(events.map(\.type), [.userMessage, .contextSnapshot, .toolCall, .toolResult, .assistantMessage])
        XCTAssertEqual(try projector.messages().last?.text, "这件事超过 10 分钟了，先停。")
    }

    // MARK: - 工具约定 / 快照 tools_digest / 按 key 条件启用 web

    func testSnapshotCarriesToolsDigestAndRequestToolsFollowDeepSeekKey() async throws {
        let plain = ScriptedModelClient { _, _ in ModelResponse(text: "好。", usage: TokenUsage(prompt: 1, completion: 1)) }
        let runtimeOff = makeRuntime(model: plain, deepSeekKey: nil)
        let off = try await runtimeOff.send("没配 key")

        let roots = WorkspaceConfig.load(projector: projector).roots.map(\.path)
        let digestOff = ToolRegistry.digest(webEnabled: false, workspaceRoots: roots, workConfig: .defaults)
        XCTAssertEqual(plain.requests[0].tools.count, 28, "用户回合带常驻 13 + 按需 15（连接器 2 + 修订 6 + 工作台 7）")
        let systemOff = plain.requests[0].messages[0].content
        XCTAssertTrue(systemOff.contains("# 工具约定"))
        XCTAssertTrue(systemOff.contains("200 步"))
        XCTAssertFalse(systemOff.contains("web_search"))
        XCTAssertEqual(off.ctxHash.isEmpty, false)
        let store = SnapshotStore(directory: AppPaths.snapshotsDirectory(root: base))
        let docOff = try XCTUnwrap(try store.read(hash: off.ctxHash))
        XCTAssertEqual(docOff.toolsDigest, digestOff)
        XCTAssertEqual(docOff.systemVersion, "persona@v0.3+seed@v0.3+tools@\(digestOff.prefix(8))")

        let keyed = ScriptedModelClient { _, _ in ModelResponse(text: "好。", usage: TokenUsage(prompt: 1, completion: 1)) }
        let runtimeOn = makeRuntime(model: keyed, deepSeekKey: "sk-ds")
        let on = try await runtimeOn.send("配了 key")

        let digestOn = ToolRegistry.digest(webEnabled: true, workspaceRoots: roots, workConfig: .defaults)
        XCTAssertEqual(keyed.requests[0].tools.count, 30, "用户回合带常驻 15 + 按需 15（连接器 2 + 修订 6 + 工作台 7）")
        let systemOn = keyed.requests[0].messages[0].content
        XCTAssertTrue(systemOn.contains("web_search"))
        XCTAssertTrue(systemOn.contains("web_fetch"))
        let docOn = try XCTUnwrap(try store.read(hash: on.ctxHash))
        XCTAssertEqual(docOn.toolsDigest, digestOn)
        XCTAssertNotEqual(digestOn, digestOff)
        XCTAssertNotEqual(docOn.systemVersion, docOff.systemVersion)
    }

    // MARK: - 上下文里的最近工具结果与挂着的卡

    func testSecondTurnSeesRecentToolResultsAndPendingCardSummary() async throws {
        try Data("留着".utf8).write(to: work.appending(path: "flash.txt"))
        let first = ScriptedModelClient { _, _ in
            ModelResponse(
                text: "", finishReason: "tool_calls", usage: TokenUsage(prompt: 1, completion: 1),
                toolCalls: [Self.toolCall("c1", "trash", .object(["path": .string("flash.txt")]))]
            )
        }
        let runtime = makeRuntime(model: first)
        let firstResult = try await runtime.send("删掉它")
        XCTAssertNotNil(firstResult.pendingApprovalID)

        let second = ScriptedModelClient { _, _ in ModelResponse(text: "那先不删。", usage: TokenUsage(prompt: 1, completion: 1)) }
        let runtime2 = makeRuntime(model: second)
        _ = try await runtime2.send("算了")

        let user = second.requests[0].messages.last?.content ?? ""
        XCTAssertTrue(user.contains("【挂着的卡】"), user)
        XCTAssertTrue(user.contains("移到回收站"), user)
        XCTAssertTrue(user.contains(try XCTUnwrap(firstResult.pendingApprovalID)), user)
        XCTAssertTrue(user.contains("【最近的工具结果】"), "上一轮的 tool_result 摘要进每轮层")
        XCTAssertTrue(user.contains("trash · pending_approval"), user)
        let firstEvents = try reader.readAll()
        let resultSeq = try XCTUnwrap(firstEvents.first { $0.type == .toolResult }?.seq)
        XCTAssertTrue(user.contains("[seq \(resultSeq) · trash · pending_approval]"), user)
    }
}
