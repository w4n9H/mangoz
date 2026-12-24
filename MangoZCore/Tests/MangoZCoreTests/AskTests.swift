import XCTest
import MangoZKit
@testable import MangoZCore

private final class AskTestClock: Clock, @unchecked Sendable {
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

private final class AskIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var turn = 0
    private var entity = 0

    func nextTurn() -> String {
        lock.lock()
        defer { lock.unlock() }
        turn += 1
        return String(format: "t_%04x", turn)
    }

    func nextEntity(_ prefix: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        entity += 1
        return prefix + String(format: "%04x", entity)
    }
}

private final class AskMockModel: ModelClient, @unchecked Sendable {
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

/// P3.5：问询卡 `ask`——预算 2 次/天、同日同题不重问、过期不回答不重问、回答进入下一轮上下文。
final class AskTests: XCTestCase {
    private var base: URL!
    private var home: URL!
    private var work: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var projector: Projector!
    private var reader: LedgerReader!
    private var clock: AskTestClock!
    private var center: ApprovalCenter!
    private var meter: UsageMeter!
    private var executor: ToolExecutor!
    private var persona: PersonaSpec!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    private static let question = "你更喜欢猫还是狗？"

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-ask-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        work = base.appending(path: "work", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        persona = try TestFixtures.loadPersona()
        clock = AskTestClock(fixedDate)
        let ids = AskIDBox()
        log = EventLog(directory: base.appending(path: "ledger", directoryHint: .isDirectory))
        writer = LedgerWriter(
            log: log, clock: clock,
            idGen: IDGen(turn: { ids.nextTurn() }, entity: { ids.nextEntity($0) })
        )
        projector = try Projector(databaseURL: base.appending(path: "db/mangoz.sqlite"))
        reader = LedgerReader(log: log)
        center = ApprovalCenter(writer: writer, reader: reader, projector: projector, clock: clock)
        meter = UsageMeter(clock: clock)
        executor = ToolExecutor(
            writer: writer, reader: reader, projector: projector,
            clock: clock, idGen: IDGen(turn: { ids.nextTurn() }, entity: { ids.nextEntity($0) }),
            home: home, workspaceRoots: [work],
            deepSeekKeyProvider: { nil }, webRetry: .immediate(),
            approvalTTL: 1_800, approvals: center, usageMeter: meter
        )
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func makeRuntime(model: any ModelClient) -> AgentRuntime {
        AgentRuntime(
            root: base, writer: writer, projector: projector, model: model,
            clock: clock, persona: persona, tools: executor,
            deepSeekKeyProvider: { nil }, approvalCenter: center,
            usageMeter: meter, maxSteps: 10
        )
    }

    private static func askArgs(_ question: String, options: [String]? = nil) -> JSONValue {
        var object: [String: JSONValue] = ["question": .string(question)]
        if let options {
            object["options"] = .array(options.map { .string($0) })
        }
        return .object(object)
    }

    private static func toolCall(_ id: String, _ name: String, _ args: JSONValue) -> ModelToolCall {
        let data = (try? JSONEncoder().encode(args)) ?? Data("{}".utf8)
        return ModelToolCall(id: id, name: name, arguments: String(decoding: data, as: UTF8.self))
    }

    private func events() throws -> [LedgerEvent] {
        try reader.readAll()
    }

    // MARK: - 出卡 + 回答进上下文

    func testAskCreatesCardAndAnswerFlowsIntoNextTurnContext() async throws {
        let model = AskMockModel { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    usage: TokenUsage(prompt: 10, completion: 5),
                    toolCalls: [Self.toolCall("a1", "ask", Self.askArgs(Self.question, options: ["猫", "狗"]))]
                )
            }
            return ModelResponse(text: "好，猫。", usage: TokenUsage(prompt: 20, completion: 3))
        }
        let runtime = makeRuntime(model: model)

        let first = try await runtime.send("你想问我什么就问")
        let askID = try XCTUnwrap(first.pendingApprovalID)
        XCTAssertTrue(askID.hasPrefix("ask_"), askID)
        XCTAssertNil(first.reply, "出问询卡即停回合")
        XCTAssertNil(first.assistantSeq)

        let afterAsk = try events()
        XCTAssertEqual(afterAsk.map(\.type), [
            .userMessage, .contextSnapshot, .toolCall, .toolResult, .approval,
        ])
        let resultPayload = ToolResultPayload(json: afterAsk[3].payload)
        XCTAssertEqual(resultPayload.status, .pendingAnswer)
        XCTAssertEqual(resultPayload.approval, askID)
        XCTAssertEqual(resultPayload.tool, "ask")
        XCTAssertEqual(resultPayload.summary, Self.question)
        let approvalPayload = ApprovalPayload(json: afterAsk[4].payload)
        XCTAssertEqual(approvalPayload.tool, "ask")
        XCTAssertEqual(approvalPayload.status, .requested)
        XCTAssertEqual(approvalPayload.preview.title, Self.question)
        XCTAssertEqual(approvalPayload.preview.lines, ["猫", "狗"])
        XCTAssertEqual(approvalPayload.preview.effect, "ask")
        let pending = try XCTUnwrap(try projector.approvals().first)
        XCTAssertEqual(pending.id, askID)
        XCTAssertEqual(pending.status, "requested")

        // 用户回答：user_message 带 ask_id → approval(answered) → 新回合上下文带【你回答的问题】
        let answered = try await runtime.send("猫", answeringAsk: askID)
        XCTAssertEqual(answered.reply, "好，猫。")
        let afterAnswer = try events()
        XCTAssertEqual(afterAnswer.map(\.type), [
            .userMessage, .contextSnapshot, .toolCall, .toolResult, .approval,
            .userMessage, .approval, .contextSnapshot, .assistantMessage,
        ])
        let answerUser = UserMessagePayload(json: afterAnswer[5].payload)
        XCTAssertEqual(answerUser.text, "猫")
        XCTAssertEqual(answerUser.askId, askID)
        let answeredEvent = afterAnswer[6]
        XCTAssertEqual(answeredEvent.type, .approval)
        let answeredPayload = ApprovalPayload(json: answeredEvent.payload)
        XCTAssertEqual(answeredPayload.id, askID)
        XCTAssertEqual(answeredPayload.status, .answered)
        let row = try XCTUnwrap(try projector.approvals().first)
        XCTAssertEqual(row.status, "answered")
        XCTAssertEqual(row.decidedSeq, answeredEvent.seq)

        let request = try XCTUnwrap(model.requests.last)
        let userMessage = try XCTUnwrap(request.messages.last { $0.role == "user" })
        XCTAssertTrue(
            userMessage.content.contains("【你回答的问题】\(Self.question) → 猫"),
            userMessage.content
        )
    }

    // MARK: - 预算 / 去重

    func testAskBudgetTwoPerDayAndSameQuestionDedupe() async throws {
        let q = Self.question
        let first = try await executor.execute(
            callID: "c1", tool: "ask", arguments: Self.askArgs(q, options: ["猫", "狗"]), turn: "t_0001"
        )
        XCTAssertEqual(first.status, .pendingAnswer)
        XCTAssertNotNil(first.approvalID)

        // 同日同题：不重问、不再出卡
        let duplicate = try await executor.execute(
            callID: "c2", tool: "ask", arguments: Self.askArgs(q, options: ["猫", "狗"]), turn: "t_0002"
        )
        XCTAssertEqual(duplicate.status, .error)
        XCTAssertEqual(duplicate.errorKind, .budgetExceeded)
        XCTAssertTrue(duplicate.message?.contains("不重问") ?? false, duplicate.message ?? "")
        XCTAssertEqual(try projector.approvals().count, 1)

        // 第 2 次（不同题）可以
        let second = try await executor.execute(
            callID: "c3", tool: "ask", arguments: Self.askArgs("今天几点睡？"), turn: "t_0003"
        )
        XCTAssertEqual(second.status, .pendingAnswer)
        XCTAssertEqual(try projector.approvals().count, 2)

        // 第 3 次（同一天）超预算
        let third = try await executor.execute(
            callID: "c4", tool: "ask", arguments: Self.askArgs("明天吃什么？"), turn: "t_0004"
        )
        XCTAssertEqual(third.status, .error)
        XCTAssertEqual(third.errorKind, .budgetExceeded)
        XCTAssertTrue(third.message?.contains("每天最多 2 次") ?? false, third.message ?? "")
        XCTAssertEqual(try projector.approvals().count, 2)

        // 跨日重置
        clock.advance(24 * 3_600)
        let nextDay = try await executor.execute(
            callID: "c5", tool: "ask", arguments: Self.askArgs("明天吃什么？"), turn: "t_0005"
        )
        XCTAssertEqual(nextDay.status, .pendingAnswer)
        XCTAssertEqual(try projector.approvals().count, 3)
    }

    // MARK: - 与 question_ask 共用预算

    func testAskSharesDailyBudgetWithQuestionAskAndHydrateDoesNotReset() async throws {
        let first = try await executor.execute(
            callID: "c1", tool: "ask", arguments: Self.askArgs("先问一个？"), turn: "t_0001"
        )
        XCTAssertEqual(first.status, .pendingAnswer)
        let second = try await executor.execute(
            callID: "c2", tool: "question_ask",
            arguments: .object(["question": .string("再问一个？")]), turn: "t_0002"
        )
        XCTAssertEqual(second.status, .pendingAnswer, "\(second.message ?? "")")
        let third = try await executor.execute(
            callID: "c3", tool: "question_ask",
            arguments: .object(["question": .string("第三个？")]), turn: "t_0003"
        )
        XCTAssertEqual(third.status, .error)
        XCTAssertEqual(third.errorKind, .budgetExceeded)
        XCTAssertTrue(third.message?.contains("每天最多 2 次") ?? false, third.message ?? "")
        XCTAssertEqual(try projector.approvals().count, 2)

        let all = try events()
        let todayCount = QuestionLedger.askedTodayCount(events: all, now: clock.now())
        XCTAssertEqual(todayCount, 2)
        let used = await meter.used("ask")
        XCTAssertEqual(used, 2)

        // 重启模拟：新 meter 按账本回填后预算不重置
        let restarted = UsageMeter(clock: clock)
        await restarted.hydrate(kind: "ask", used: todayCount)
        let remaining = await restarted.remaining("ask")
        XCTAssertEqual(remaining, 0)
        let blocked = await restarted.tryConsume("ask")
        XCTAssertFalse(blocked)
    }

    // MARK: - 过期

    func testExpiredAskIsNotAnsweredAndSameQuestionNotReasked() async throws {
        let q = Self.question
        let first = try await executor.execute(
            callID: "c1", tool: "ask", arguments: Self.askArgs(q, options: ["猫", "狗"]), turn: "t_0001"
        )
        let askID = try XCTUnwrap(first.approvalID)

        clock.advance(31 * 60)
        let expired = try await center.reconcileExpired()
        XCTAssertEqual(expired.count, 1)
        XCTAssertEqual(try projector.approvals().first?.status, "expired")

        // 过期后同日同题不重问
        let reask = try await executor.execute(
            callID: "c2", tool: "ask", arguments: Self.askArgs(q, options: ["猫", "狗"]), turn: "t_0002"
        )
        XCTAssertEqual(reask.status, .error)
        XCTAssertEqual(reask.errorKind, .budgetExceeded)
        XCTAssertTrue(reask.message?.contains("不重问") ?? false, reask.message ?? "")
        XCTAssertEqual(try projector.approvals().count, 1)

        // 过期卡后的回答不再标 answered、不进【你回答的问题】
        let model = AskMockModel { _, _ in
            ModelResponse(text: "好。", usage: TokenUsage(prompt: 5, completion: 1))
        }
        let runtime = makeRuntime(model: model)
        let result = try await runtime.send("猫", answeringAsk: askID)
        XCTAssertEqual(result.reply, "好。")
        XCTAssertEqual(try projector.approvals().first?.status, "expired")
        XCTAssertEqual(
            try events().filter { $0.type == .approval }.count,
            2,
            "requested + expired；不再写 answered"
        )
        let request = try XCTUnwrap(model.requests.last)
        let userMessage = try XCTUnwrap(request.messages.last { $0.role == "user" })
        XCTAssertFalse(userMessage.content.contains("【你回答的问题】"), userMessage.content)
    }
}
