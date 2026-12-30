import XCTest
import MangoZKit
@testable import MangoZCore

private final class RevisionTestClock: Clock, @unchecked Sendable {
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

private final class RevisionIDBox: @unchecked Sendable {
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

private final class RevisionMockModel: ModelClient, @unchecked Sendable {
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

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        lock.lock()
        recorded.append(request)
        let index = recorded.count - 1
        lock.unlock()
        return try await handler(request, index)
    }
}

/// P6.3：7 个修订工具的 ToolExecutor 契约、确认卡批准回放、冻结门与预算。
/// （P7.6 工具瘦身：`growth_freeze` / `skill_load` 已砍——冻结走设置「成长」页开关，技能无 UI 不做）
final class RevisionToolsTests: XCTestCase {
    private var base: URL!
    private var home: URL!
    private var work: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var projector: Projector!
    private var reader: LedgerReader!
    private var clock: RevisionTestClock!
    private var center: ApprovalCenter!
    private var meter: UsageMeter!
    private var executor: ToolExecutor!
    private var persona: PersonaSpec!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-revision-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        work = base.appending(path: "work", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        persona = try TestFixtures.loadPersona()
        clock = RevisionTestClock(fixedDate)
        let ids = RevisionIDBox()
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

    // MARK: - 夹具

    private func events() throws -> [LedgerEvent] {
        try reader.readAll()
    }

    private func growthEvents() throws -> [(event: LedgerEvent, payload: GrowthPayload)] {
        try events().filter { $0.type == .growth }.map { ($0, GrowthPayload(json: $0.payload)) }
    }

    private func appendUser(_ text: String) async throws -> LedgerEvent {
        let turn = await writer.newTurnID()
        let event = try await writer.appendUserMessage(text: text, channel: "s", turn: turn)
        // 与生产路径一致：落账即折投影（修订工具的证据 / 最新 user_message 走投影查询）
        try projector.apply(event)
        return event
    }

    private func execute(
        _ tool: String, _ args: JSONValue, callID: String? = nil, turn: String? = nil
    ) async throws -> ToolExecution {
        try await executor.execute(
            callID: callID ?? "call-\(UUID().uuidString.prefix(8))",
            tool: tool, arguments: args, turn: turn
        )
    }

    private func styleArgs(
        trait: String, note: String, evidence: [Int64], conf: String? = nil
    ) -> JSONValue {
        var object: [String: JSONValue] = [
            "trait": .string(trait),
            "note": .string(note),
            "evidence": .array(evidence.map { .int($0) }),
        ]
        if let conf { object["conf"] = .string(conf) }
        return .object(object)
    }

    private func proceduralArgs(
        name: String, whenToUse: String, steps: [String]
    ) -> JSONValue {
        .object([
            "name": .string(name),
            "when_to_use": .string(whenToUse),
            "steps": .array(steps.map { .string($0) }),
        ])
    }

    private func questionArgs(question: String, options: [String]? = nil) -> JSONValue {
        var object: [String: JSONValue] = ["question": .string(question)]
        if let options {
            object["options"] = .array(options.map { .string($0) })
        }
        return .object(object)
    }

    // MARK: - 已砍工具（P7.6 工具瘦身）

    func testFrozenToolAndSkillLoadAreGone() async throws {
        XCTAssertNil(ToolRegistry.spec(named: "growth_freeze"))
        XCTAssertNil(ToolRegistry.spec(named: "skill_load"))
        let freeze = try await execute("growth_freeze", .object(["frozen": .bool(true)]))
        XCTAssertEqual(freeze.status, .error)
        XCTAssertEqual(freeze.message, "没有这个工具：growth_freeze")
        let skill = try await execute("skill_load", .object(["name": .string("demo")]))
        XCTAssertEqual(skill.status, .error)
        XCTAssertEqual(skill.message, "没有这个工具：skill_load")
        XCTAssertTrue(try growthEvents().isEmpty, "被砍工具不写 growth")
    }

    // MARK: - style_note

    func testStyleNoteObservedNeedsTwoUserEvidenceAndWritesFact() async throws {
        let u1 = try await appendUser("以后回我短一点")
        let u2 = try await appendUser("对，简短就好")
        let single = try await execute(
            "style_note", styleArgs(trait: "回复简短", note: "默认一两句", evidence: [u1.seq])
        )
        XCTAssertEqual(single.status, .error)
        XCTAssertEqual(single.errorKind, .toolInvalidArgs)
        XCTAssertTrue(single.message?.contains("单次对话不生效") ?? false, single.message ?? "")
        XCTAssertTrue(try growthEvents().isEmpty)

        let args = styleArgs(trait: "回复简短", note: "默认一两句", evidence: [u1.seq, u2.seq])
        let ok = try await execute("style_note", args)
        XCTAssertEqual(ok.status, .ok, ok.message ?? "")
        XCTAssertEqual(ok.summary, "记下一条默契：回复简短")
        let all = try events()
        let callSeq = try XCTUnwrap(all.last(where: { $0.type == .toolCall })?.seq)
        let growths = try growthEvents()
        XCTAssertEqual(growths.map(\.payload.op), ["propose", "apply"])
        XCTAssertEqual(growths[0].payload.tool, "style_note")
        XCTAssertEqual(growths[0].payload.proposalID, "gp_\(callSeq)")
        XCTAssertEqual(growths[0].payload.args, args)
        XCTAssertEqual(growths[0].payload.evidence, [u1.seq, u2.seq])
        XCTAssertEqual(growths[0].event.source, .assistant)
        XCTAssertEqual(growths[1].payload.proposalID, "gp_\(callSeq)")
        XCTAssertEqual(growths[1].payload.args, args)
        XCTAssertEqual(growths[1].payload.evidence, [u1.seq, u2.seq])
        XCTAssertEqual(growths[1].event.source, .assistant)
        let applySeq = growths[1].event.seq
        let toolResult = try XCTUnwrap(all.last(where: { $0.type == .toolResult }))
        XCTAssertGreaterThan(toolResult.seq, applySeq)

        let fact = try XCTUnwrap(try projector.facts(about: "self").first)
        XCTAssertEqual(fact.id, "f_\(applySeq)")
        XCTAssertEqual(fact.topic, "回复简短")
        XCTAssertEqual(fact.statement, "默认一两句")
        XCTAssertEqual(fact.origin, "user_said")
        XCTAssertEqual(fact.weight, 1.0, accuracy: 0.0001)
        XCTAssertEqual(fact.sourceSeq, u1.seq)
        let used = await meter.used("auto_revision")
        XCTAssertEqual(used, 1)
    }

    func testStyleNoteExplicitSingleEvidenceAndEvidenceErrorsWriteNoGrowth() async throws {
        let u1 = try await appendUser("我喜欢简短回复")
        let turn = await writer.newTurnID()
        let assistant = try await writer.appendAssistantMessage(
            text: "好的。", ctxHash: "", usage: nil, turn: turn, kind: "chat"
        )
        try projector.apply(assistant)

        let explicit = try await execute(
            "style_note",
            styleArgs(trait: "简短", note: "短回复", evidence: [u1.seq], conf: "explicit")
        )
        XCTAssertEqual(explicit.status, .ok, explicit.message ?? "")
        XCTAssertEqual(try growthEvents().count, 2)

        let own = try await execute(
            "style_note",
            styleArgs(trait: "自己", note: "自己的话", evidence: [assistant.seq], conf: "explicit")
        )
        XCTAssertEqual(own.status, .error)
        XCTAssertEqual(own.errorKind, .toolInvalidArgs)
        XCTAssertTrue(own.message?.contains("自己的话") ?? false, own.message ?? "")

        let missing = try await execute(
            "style_note",
            styleArgs(trait: "孤儿", note: "孤儿证据", evidence: [9_999_999], conf: "explicit")
        )
        XCTAssertEqual(missing.status, .error)
        XCTAssertEqual(missing.errorKind, .toolInvalidArgs)
        XCTAssertTrue(missing.message?.contains("不存在") ?? false, missing.message ?? "")

        let badConf = try await execute(
            "style_note",
            styleArgs(trait: "坏", note: "坏 conf", evidence: [u1.seq], conf: "auto")
        )
        XCTAssertEqual(badConf.status, .error)
        XCTAssertEqual(badConf.errorKind, .toolInvalidArgs)

        XCTAssertEqual(try growthEvents().count, 2, "校验失败零 growth 写入")
        XCTAssertEqual(try projector.facts(about: "self").count, 1)
    }

    func testAutoRevisionWeeklyBudgetSharedAndRejectedWithBudgetTrace() async throws {
        let u1 = try await appendUser("说一")
        let u2 = try await appendUser("说二")
        let evidence = [u1.seq, u2.seq]
        for i in 1...3 {
            let result = try await execute(
                "style_note",
                styleArgs(trait: "习惯\(i)", note: "笔记\(i)", evidence: evidence, conf: "explicit")
            )
            XCTAssertEqual(result.status, .ok, result.message ?? "")
        }
        XCTAssertEqual(try projector.facts(about: "self").count, 3)
        let growthBefore = try growthEvents().count
        XCTAssertEqual(growthBefore, 6)

        let fourthArgs = styleArgs(trait: "第四", note: "第四笔记", evidence: evidence, conf: "explicit")
        let fourth = try await execute("style_note", fourthArgs)
        XCTAssertEqual(fourth.status, .error)
        XCTAssertEqual(fourth.errorKind, .budgetExceeded)
        XCTAssertEqual(fourth.message, "这周的自动修订用完了（最多 3 条 / ISO 周）")
        let growths = try growthEvents()
        XCTAssertEqual(growths.count, growthBefore + 2)
        let callSeq4 = try XCTUnwrap(try events().last(where: { $0.type == .toolCall })?.seq)
        let propose = growths[growths.count - 2].payload
        let reject = growths[growths.count - 1].payload
        XCTAssertEqual(propose.op, "propose")
        XCTAssertEqual(propose.tool, "style_note")
        XCTAssertEqual(propose.proposalID, "gp_\(callSeq4)")
        XCTAssertEqual(propose.args, fourthArgs)
        XCTAssertEqual(propose.evidence, evidence)
        XCTAssertEqual(reject.op, "reject")
        XCTAssertEqual(reject.reason, "budget")
        XCTAssertEqual(reject.proposalID, "gp_\(callSeq4)")
        XCTAssertEqual(reject.tool, "style_note")
        XCTAssertEqual(reject.args, fourthArgs)
        XCTAssertEqual(reject.evidence, evidence)
        XCTAssertEqual(try projector.facts(about: "self").count, 3, "超预算零生效")
        let rejectedProposal = try XCTUnwrap(try projector.growthProposal(id: "gp_\(callSeq4)"))
        XCTAssertEqual(rejectedProposal.status, "rejected")
        let used = await meter.used("auto_revision")
        XCTAssertEqual(used, 3)

        // procedural_learn 与 style_note 共用 3 条 / ISO 周
        let learn = try await execute(
            "procedural_learn",
            proceduralArgs(name: "做法", whenToUse: "需要时", steps: ["一", "二"])
        )
        XCTAssertEqual(learn.status, .error)
        XCTAssertEqual(learn.errorKind, .budgetExceeded)
        XCTAssertEqual(learn.message, "这周的自动修订用完了（最多 3 条 / ISO 周）")
        XCTAssertTrue(try projector.procedures().isEmpty)
        let afterLearn = try growthEvents()
        XCTAssertEqual(afterLearn.last?.payload.op, "reject")
        XCTAssertEqual(afterLearn.last?.payload.reason, "budget")
        XCTAssertEqual(afterLearn.last?.payload.tool, "procedural_learn")

        // 跨 ISO 周重置
        clock.advance(7 * 86_400)
        let nextWeek = try await execute(
            "style_note",
            styleArgs(trait: "下周", note: "下周笔记", evidence: evidence, conf: "explicit")
        )
        XCTAssertEqual(nextWeek.status, .ok, nextWeek.message ?? "")
        XCTAssertEqual(try projector.facts(about: "self").count, 4)
    }

    // MARK: - procedural_learn

    func testProceduralLearnAutoEvidenceAndProcedureRow() async throws {
        let u = try await appendUser("以后查日志先看最后 100 行")
        let args = proceduralArgs(
            name: "查日志三步", whenToUse: "线上报错", steps: ["tail -100", "grep error", "看时间线"]
        )
        let result = try await execute("procedural_learn", args)
        XCTAssertEqual(result.status, .ok, result.message ?? "")
        XCTAssertEqual(result.summary, "学到一个做法：查日志三步")
        let growths = try growthEvents()
        XCTAssertEqual(growths.map(\.payload.op), ["propose", "apply"])
        XCTAssertEqual(growths[0].payload.tool, "procedural_learn")
        XCTAssertEqual(growths[0].payload.evidence, [u.seq])
        XCTAssertEqual(growths[0].payload.args, args)
        XCTAssertEqual(growths[1].payload.args, args)
        let applySeq = growths[1].event.seq
        let row = try XCTUnwrap(try projector.procedures().first)
        XCTAssertEqual(row.id, "pr_\(applySeq)")
        XCTAssertEqual(row.name, "查日志三步")
        XCTAssertEqual(row.whenToUse, "线上报错")
        XCTAssertEqual(row.sourceSeq ?? -1, u.seq)
        XCTAssertTrue(row.stepsText.contains("tail -100"))
        XCTAssertEqual(row.status, "active")
    }

    // MARK: - question_ask

    func testQuestionAskCreatesPendingAnswerCardLedgerAndDedup() async throws {
        let question = "你更喜欢猫还是狗？"
        let result = try await execute("question_ask", questionArgs(question: question, options: ["猫", "狗"]))
        XCTAssertEqual(result.status, .pendingAnswer, result.message ?? "")
        let askID = try XCTUnwrap(result.approvalID)
        XCTAssertTrue(askID.hasPrefix("ask_"))
        let all = try events()
        let call = try XCTUnwrap(all.first(where: { $0.type == .toolCall }))
        let callPayload = ToolCallPayload(json: call.payload)
        XCTAssertEqual(callPayload.tool, "question_ask")
        let toolResult = try XCTUnwrap(all.first(where: { $0.type == .toolResult }))
        let resultPayload = ToolResultPayload(json: toolResult.payload)
        XCTAssertEqual(resultPayload.status, .pendingAnswer)
        XCTAssertEqual(resultPayload.approval, askID)
        XCTAssertEqual(resultPayload.tool, "question_ask")
        let approvalEvent = try XCTUnwrap(all.first(where: { $0.type == .approval }))
        let approvalPayload = ApprovalPayload(json: approvalEvent.payload)
        XCTAssertEqual(approvalPayload.id, askID)
        XCTAssertEqual(approvalPayload.tool, "ask")
        XCTAssertEqual(approvalPayload.callSeq, call.seq)
        XCTAssertEqual(approvalPayload.status, .requested)
        XCTAssertEqual(approvalPayload.preview.title, question)
        XCTAssertEqual(approvalPayload.preview.lines, ["猫", "狗"])
        XCTAssertEqual(approvalPayload.preview.effect, "ask")
        XCTAssertTrue(try growthEvents().isEmpty, "问不是修订")

        var rows = QuestionLedger.rows(events: try events())
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].id, askID)
        XCTAssertEqual(rows[0].tool, "question_ask")
        XCTAssertEqual(rows[0].question, question)
        XCTAssertEqual(rows[0].options, ["猫", "狗"])
        XCTAssertEqual(rows[0].state, .pending)

        _ = try await center.answer(askID)
        let turn = await writer.newTurnID()
        let answeredUser = try await writer.appendUserMessage(
            text: "猫", channel: "s", turn: turn, askId: askID
        )
        try projector.apply(answeredUser)
        rows = QuestionLedger.rows(events: try events())
        XCTAssertEqual(rows[0].state, .answered)
        XCTAssertEqual(rows[0].answer, "猫")
        XCTAssertEqual(rows[0].answerSummary, "猫")
        XCTAssertEqual(rows[0].answeredSeq, answeredUser.seq)
        let approvalRow = try XCTUnwrap(try projector.approvals().first)
        XCTAssertEqual(approvalRow.status, "answered")

        // 同题归一化去重（历史问过；跨天仍拒）
        let duplicate = try await execute(
            "question_ask", questionArgs(question: "  你更喜欢猫还是狗？  ", options: ["A", "B"])
        )
        XCTAssertEqual(duplicate.status, .error)
        XCTAssertEqual(duplicate.errorKind, .toolInvalidArgs)
        XCTAssertTrue(duplicate.message?.contains("问过了") ?? false, duplicate.message ?? "")
        clock.advance(24 * 3_600 + 60)
        let nextDay = try await execute("question_ask", questionArgs(question: "你更喜欢猫还是狗？"))
        XCTAssertEqual(nextDay.status, .error)
        XCTAssertTrue(nextDay.message?.contains("问过了") ?? false, nextDay.message ?? "")
        XCTAssertEqual(try projector.approvals().count, 1)
    }

    func testQuestionAskSharesAskDailyBudget() async throws {
        let ask1 = try await execute("ask", questionArgs(question: "普通问题？"))
        XCTAssertEqual(ask1.status, .pendingAnswer)
        let q2 = try await execute("question_ask", questionArgs(question: "修订问题？"))
        XCTAssertEqual(q2.status, .pendingAnswer)
        let third = try await execute("question_ask", questionArgs(question: "第三个问题？"))
        XCTAssertEqual(third.status, .error)
        XCTAssertEqual(third.errorKind, .budgetExceeded)
        XCTAssertEqual(third.message, "今天问询次数用完了（每天最多 2 次），先不问了")
        let fourth = try await execute("ask", questionArgs(question: "第四个问题？"))
        XCTAssertEqual(fourth.status, .error)
        XCTAssertEqual(fourth.errorKind, .budgetExceeded)
        XCTAssertEqual(try projector.approvals().count, 2)
        let all = try events()
        XCTAssertEqual(QuestionLedger.askedTodayCount(events: all, now: clock.now()), 2)
        let used = await meter.used("ask")
        XCTAssertEqual(used, 2)

        clock.advance(24 * 3_600 + 60)
        let nextDay = try await execute("question_ask", questionArgs(question: "新的一天问题？"))
        XCTAssertEqual(nextDay.status, .pendingAnswer, nextDay.message ?? "")
    }

    func testQuestionAskDedupsAgainstEarlierAsk() async throws {
        let asked = try await execute("ask", questionArgs(question: "你 喜欢 猫 吗？"))
        XCTAssertEqual(asked.status, .pendingAnswer)
        let duplicate = try await execute("question_ask", questionArgs(question: "你 喜欢   猫 吗？"))
        XCTAssertEqual(duplicate.status, .error)
        XCTAssertEqual(duplicate.errorKind, .toolInvalidArgs)
        XCTAssertTrue(duplicate.message?.contains("问过了") ?? false, duplicate.message ?? "")
        XCTAssertEqual(try projector.approvals().count, 1)
    }

    // MARK: - 确认工具：prospective_add

    func testProspectiveAddConfirmApproveAppliesProspectAndReceipt() async throws {
        let u = try await appendUser("周五提醒我交房租")
        let due = "2027-01-22T09:00:00.000+08:00"
        let expire = "2027-01-22T23:00:00.000+08:00"
        let args: JSONValue = .object([
            "kind": .string("promise"),
            "title": .string("周五交房租"),
            "due_at": .string(due),
            "expire_at": .string(expire),
        ])
        let result = try await execute("prospective_add", args)
        XCTAssertEqual(result.status, .pendingApproval, result.message ?? "")
        let approvalID = try XCTUnwrap(result.approvalID)
        XCTAssertTrue(approvalID.hasPrefix("appr_"))
        XCTAssertEqual(result.summary, "我想记住这个承诺：周五交房租")
        let all = try events()
        let callSeq = try XCTUnwrap(all.first(where: { $0.type == .toolCall })?.seq)
        let growths = try growthEvents()
        XCTAssertEqual(growths.count, 1)
        XCTAssertEqual(growths[0].payload.op, "propose")
        XCTAssertEqual(growths[0].payload.tool, "prospective_add")
        XCTAssertEqual(growths[0].payload.proposalID, "gp_\(callSeq)")
        XCTAssertEqual(growths[0].payload.args, args)
        XCTAssertEqual(growths[0].payload.evidence, [u.seq])
        XCTAssertEqual(growths[0].event.source, .assistant)
        let requested = try XCTUnwrap(all.first(where: { $0.type == .approval }))
        let payload = ApprovalPayload(json: requested.payload)
        XCTAssertEqual(payload.id, approvalID)
        XCTAssertEqual(payload.tool, "prospective_add")
        XCTAssertEqual(payload.callSeq, callSeq)
        XCTAssertEqual(payload.status, .requested)
        XCTAssertEqual(payload.preview.title, "我想记住这个承诺：周五交房租")
        let expectedDue = Timestamp.minuteString(from: try XCTUnwrap(Timestamp.parse(due)))
        let expectedExpire = Timestamp.minuteString(from: try XCTUnwrap(Timestamp.parse(expire)))
        XCTAssertEqual(payload.preview.lines, ["时间：\(expectedDue)", "到期作废：\(expectedExpire)"])
        XCTAssertFalse(payload.preview.lines.joined().contains("T"), "确认卡时间用本地可读格式，不露 ISO8601 原文")
        XCTAssertEqual(payload.preview.effect, "write")
        XCTAssertTrue(payload.preview.note.contains("30 分钟"))
        let proposal = try XCTUnwrap(try projector.growthProposal(id: "gp_\(callSeq)"))
        XCTAssertEqual(proposal.status, "proposed")
        XCTAssertEqual(proposal.evidence, [u.seq])
        XCTAssertEqual(proposal.args, args)

        let approved = try await center.approve(approvalID)
        XCTAssertEqual(approved.status, "approved")
        let replay = try await executor.executeApproved(
            approvalID: approvalID, callID: "c_approved", tool: "prospective_add",
            arguments: args, turn: nil, approvalSeq: approved.decidedSeq
        )
        XCTAssertEqual(replay.status, .ok, replay.message ?? "")
        XCTAssertEqual(replay.summary, "记住承诺：周五交房租")
        let after = try events()
        let applyEvent = try XCTUnwrap(after.last(where: {
            $0.type == .growth && GrowthPayload(json: $0.payload).op == "apply"
        }))
        let apply = GrowthPayload(json: applyEvent.payload)
        XCTAssertEqual(apply.proposalID, "gp_\(callSeq)")
        XCTAssertEqual(apply.tool, "prospective_add")
        XCTAssertEqual(apply.args, args)
        XCTAssertEqual(apply.evidence, [u.seq])
        XCTAssertEqual(applyEvent.source, .user)
        XCTAssertEqual(replay.content, "记住承诺：周五交房租（承诺 p_\(applyEvent.seq)）")
        XCTAssertEqual(replay.meta?["prospect_id"]?.stringValue, "p_\(applyEvent.seq)")
        let ok = try XCTUnwrap(after.last(where: {
            $0.type == .toolResult && ToolResultPayload(json: $0.payload).approval == approvalID
        }))
        let okPayload = ToolResultPayload(json: ok.payload)
        XCTAssertEqual(okPayload.status, .ok)
        XCTAssertEqual(okPayload.receiptID, "rcpt_" + approvalID)
        XCTAssertEqual(okPayload.summary, "记住承诺：周五交房租")
        XCTAssertEqual(try projector.growthProposal(id: "gp_\(callSeq)")?.status, "accepted")
        XCTAssertEqual(try projector.growthProposal(id: "gp_\(callSeq)")?.decidedSeq, applyEvent.seq)
        let prospect = try XCTUnwrap(try projector.prospects().first)
        XCTAssertEqual(prospect.id, "p_\(applyEvent.seq)")
        XCTAssertEqual(prospect.kind, "promise")
        XCTAssertEqual(prospect.title, "周五交房租")
        XCTAssertEqual(prospect.dueAt, due)
        XCTAssertEqual(prospect.expireAt, expire)
        XCTAssertEqual(prospect.sourceSeq, u.seq)
        XCTAssertEqual(prospect.status, "open")
        let executed = try await center.hasExecuted(approvalID: approvalID)
        XCTAssertTrue(executed)
    }

    // MARK: - 确认工具：relationship_propose

    func testRelationshipProposeApproveAndRejectWritesGrowthOnce() async throws {
        let u = try await appendUser("记住我朋友阿哲")
        let approveArgs: JSONValue = .object(["name": .string("阿哲"), "rel": .string("朋友")])
        let pending = try await execute("relationship_propose", approveArgs)
        XCTAssertEqual(pending.status, .pendingApproval, pending.message ?? "")
        XCTAssertEqual(pending.summary, "我想记下关系：阿哲")
        let pendingID = try XCTUnwrap(pending.approvalID)
        let requestedEvent = try XCTUnwrap(try events().first(where: { $0.type == .approval }))
        let requested = ApprovalPayload(json: requestedEvent.payload)
        XCTAssertEqual(requested.preview.title, "我想记下关系：阿哲")
        XCTAssertEqual(requested.preview.lines, ["关系：朋友", "隐私：normal"])
        XCTAssertEqual(requested.preview.effect, "write")
        XCTAssertEqual(requested.preview.note, "确认后不衰减、到期触发；30 分钟不点默认拒")
        let firstCallSeq = requested.callSeq
        XCTAssertEqual(try projector.growthProposal(id: "gp_\(firstCallSeq)")?.evidence, [u.seq])

        let approved = try await center.approve(pendingID)
        let replay = try await executor.executeApproved(
            approvalID: pendingID, callID: "c_appr", tool: "relationship_propose",
            arguments: approveArgs, turn: nil, approvalSeq: approved.decidedSeq
        )
        XCTAssertEqual(replay.status, .ok, replay.message ?? "")
        XCTAssertEqual(replay.summary, "记住关系：阿哲")
        let applyEvent = try XCTUnwrap(try events().last(where: {
            $0.type == .growth && GrowthPayload(json: $0.payload).op == "apply"
        }))
        let apply = GrowthPayload(json: applyEvent.payload)
        XCTAssertEqual(apply.proposalID, "gp_\(firstCallSeq)")
        XCTAssertEqual(apply.tool, "relationship_propose")
        XCTAssertEqual(applyEvent.source, .user)
        let person = try XCTUnwrap(try projector.people().first)
        XCTAssertEqual(person.id, "p_\(applyEvent.seq)")
        XCTAssertEqual(person.name, "阿哲")
        XCTAssertEqual(person.rel, "朋友")
        XCTAssertEqual(person.privacy, "normal")

        // 拒绝：新提案（不同参数避免 24h 拒绝记忆）
        let rejectArgs: JSONValue = .object([
            "name": .string("小周"), "rel": .string("同事"), "privacy": .string("private"),
        ])
        let second = try await execute("relationship_propose", rejectArgs)
        XCTAssertEqual(second.status, .pendingApproval, second.message ?? "")
        let rejectID = try XCTUnwrap(second.approvalID)
        let secondCallSeq = try XCTUnwrap(try events().last(where: { $0.type == .toolCall })?.seq)
        let rejected = try await center.reject(rejectID)
        XCTAssertEqual(rejected.status, "rejected")
        let rejectGrowths = try growthEvents().filter { $0.payload.op == "reject" }
        XCTAssertEqual(rejectGrowths.count, 1)
        XCTAssertEqual(rejectGrowths[0].payload.proposalID, "gp_\(secondCallSeq)")
        XCTAssertEqual(rejectGrowths[0].payload.tool, "relationship_propose")
        XCTAssertEqual(rejectGrowths[0].payload.reason, "user_rejected")
        XCTAssertEqual(rejectGrowths[0].payload.args, rejectArgs)
        XCTAssertEqual(rejectGrowths[0].payload.evidence, [u.seq])
        XCTAssertEqual(rejectGrowths[0].event.source, .user)
        XCTAssertEqual(try projector.growthProposal(id: "gp_\(secondCallSeq)")?.status, "rejected")
        XCTAssertEqual(try projector.people().count, 1, "拒绝不落表")
        _ = try await center.reject(rejectID)
        XCTAssertEqual(try growthEvents().filter { $0.payload.op == "reject" }.count, 1, "拒绝幂等")
    }

    // MARK: - 确认工具：user_model_propose

    func testUserModelProposeInferenceAndUserSaidWeights() async throws {
        let u = try await appendUser("我一般晚上写代码")
        let inferenceArgs: JSONValue = .object([
            "topic": .string("作息"),
            "statement": .string("晚上写代码"),
            "evidence": .array([.int(u.seq)]),
            "origin": .string("inference"),
        ])
        let pending = try await execute("user_model_propose", inferenceArgs)
        XCTAssertEqual(pending.status, .pendingApproval, pending.message ?? "")
        let approvalID = try XCTUnwrap(pending.approvalID)
        let requested = ApprovalPayload(json: try XCTUnwrap(try events().first(where: { $0.type == .approval })).payload)
        XCTAssertEqual(requested.preview.title, "我想记下关于你的：作息")
        XCTAssertEqual(requested.preview.lines, ["晚上写代码", "证据：seq \(u.seq)"])
        XCTAssertTrue(requested.preview.note.contains("推断不会自动升格"))
        let approved = try await center.approve(approvalID)
        let replay = try await executor.executeApproved(
            approvalID: approvalID, callID: "c_inf", tool: "user_model_propose",
            arguments: inferenceArgs, turn: nil, approvalSeq: approved.decidedSeq
        )
        XCTAssertEqual(replay.status, .ok, replay.message ?? "")
        let apply1 = try XCTUnwrap(try events().last(where: {
            $0.type == .growth && GrowthPayload(json: $0.payload).op == "apply"
        }))
        let fact1 = try XCTUnwrap(try projector.fact(id: "f_\(apply1.seq)"))
        XCTAssertEqual(fact1.topic, "作息")
        XCTAssertEqual(fact1.statement, "晚上写代码")
        XCTAssertEqual(fact1.origin, "inference")
        XCTAssertEqual(fact1.weight, 0.4, accuracy: 0.0001)
        XCTAssertEqual(fact1.sourceSeq, u.seq)

        // user_said（缺省 origin）→ 1.0
        let u2 = try await appendUser("我确实晚上写代码")
        let saidArgs: JSONValue = .object([
            "topic": .string("习惯"),
            "statement": .string("深夜写代码更专注"),
            "evidence": .array([.int(u2.seq)]),
        ])
        let second = try await execute("user_model_propose", saidArgs)
        let secondID = try XCTUnwrap(second.approvalID)
        let secondApproved = try await center.approve(secondID)
        let replay2 = try await executor.executeApproved(
            approvalID: secondID, callID: "c_said", tool: "user_model_propose",
            arguments: saidArgs, turn: nil, approvalSeq: secondApproved.decidedSeq
        )
        XCTAssertEqual(replay2.status, .ok, replay2.message ?? "")
        let apply2 = try XCTUnwrap(try events().last(where: {
            $0.type == .growth && GrowthPayload(json: $0.payload).op == "apply"
        }))
        let fact2 = try XCTUnwrap(try projector.fact(id: "f_\(apply2.seq)"))
        XCTAssertEqual(fact2.origin, "user_said")
        XCTAssertEqual(fact2.weight, 1.0, accuracy: 0.0001)

        // 自己的话作证据 → 拒且零 growth
        let turn = await writer.newTurnID()
        let assistant = try await writer.appendAssistantMessage(
            text: "我猜你晚上写代码。", ctxHash: "", usage: nil, turn: turn
        )
        try projector.apply(assistant)
        let growthBefore = try growthEvents().count
        let ownEvidence = try await execute("user_model_propose", .object([
            "topic": .string("猜"),
            "statement": .string("瞎猜"),
            "evidence": .array([.int(assistant.seq)]),
        ]))
        XCTAssertEqual(ownEvidence.status, .error)
        XCTAssertEqual(ownEvidence.errorKind, .toolInvalidArgs)
        XCTAssertTrue(ownEvidence.message?.contains("自己的话") ?? false, ownEvidence.message ?? "")
        XCTAssertEqual(try growthEvents().count, growthBefore)

        // 非法 origin：schema enum 拒，零 growth
        let badOrigin = try await execute("user_model_propose", .object([
            "topic": .string("坏"),
            "statement": .string("坏 origin"),
            "evidence": .array([.int(u.seq)]),
            "origin": .string("guess"),
        ]))
        XCTAssertEqual(badOrigin.status, .error)
        XCTAssertEqual(badOrigin.errorKind, .toolInvalidArgs)
        XCTAssertEqual(try growthEvents().count, growthBefore)
    }

    // MARK: - 记忆合并正文（A + C，2026-12-30）

    /// 发起确认型提案 → 用户点头 → 批准回放；返回回执。
    private func proposeApproveReplay(
        _ tool: String, _ args: JSONValue, callID: String
    ) async throws -> ToolExecution {
        let pending = try await execute(tool, args)
        XCTAssertEqual(pending.status, .pendingApproval, "\(tool): \(pending.message ?? "")")
        let approvalID = try XCTUnwrap(pending.approvalID)
        let approved = try await center.approve(approvalID)
        return try await executor.executeApproved(
            approvalID: approvalID, callID: callID, tool: tool,
            arguments: args, turn: nil, approvalSeq: approved.decidedSeq
        )
    }

    /// 最后一条 `growth(apply)` 的 seq（合并 / 用户模型新事实 id 规则：`f_<apply seq>`）。
    private func lastApplySeq() throws -> Int64 {
        try XCTUnwrap(try events().last(where: {
            $0.type == .growth && GrowthPayload(json: $0.payload).op == "apply"
        })?.seq)
    }

    private func mergeArgs(
        ids: [String], topic: String, statement: String, evidence: [Int64]
    ) -> JSONValue {
        .object([
            "ids": .array(ids.map { .string($0) }),
            "topic": .string(topic),
            "statement": .string(statement),
            "evidence": .array(evidence.map { .int($0) }),
        ])
    }

    func testMemoryMergeProposeApproveSupersedesOldFactsAndWritesMergedFact() async throws {
        let u1 = try await appendUser("我一般晚上写代码")
        let u2 = try await appendUser("周末喜欢安静待着")
        let first = try await proposeApproveReplay(
            "user_model_propose",
            .object([
                "topic": .string("作息"), "statement": .string("晚上写代码"),
                "evidence": .array([.int(u1.seq)]), "origin": .string("inference"),
            ]),
            callID: "c_f1"
        )
        XCTAssertEqual(first.status, .ok, first.message ?? "")
        let oldOne = "f_\(try lastApplySeq())"
        let second = try await proposeApproveReplay(
            "user_model_propose",
            .object([
                "topic": .string("周末"), "statement": .string("周末喜欢安静"),
                "evidence": .array([.int(u2.seq)]),
            ]),
            callID: "c_f2"
        )
        XCTAssertEqual(second.status, .ok, second.message ?? "")
        let oldTwo = "f_\(try lastApplySeq())"
        XCTAssertEqual(try projector.facts(about: "self").count, 2)

        let args = mergeArgs(
            ids: [oldOne, oldTwo], topic: "作息",
            statement: "晚上写代码，周末喜欢安静", evidence: [u1.seq, u2.seq]
        )
        let pending = try await execute("memory_merge", args)
        XCTAssertEqual(pending.status, .pendingApproval, pending.message ?? "")
        let approvalID = try XCTUnwrap(pending.approvalID)
        let requested = ApprovalPayload(json: try XCTUnwrap(
            try events().last(where: { $0.type == .approval })?.payload
        ))
        XCTAssertEqual(requested.preview.title, "我想把关于你的 2 条合并成一条：作息")
        XCTAssertEqual(requested.preview.lines, [
            "· 晚上写代码", "· 周末喜欢安静",
            "→ 晚上写代码，周末喜欢安静",
            "证据：seq \(u1.seq)、seq \(u2.seq)",
        ])
        XCTAssertTrue(requested.preview.note.contains("旧的几条不再记得"))
        XCTAssertTrue(requested.tool == "memory_merge")
        let proposal = try XCTUnwrap(try projector.growthProposal(id: "gp_\(requested.callSeq)"))
        XCTAssertEqual(proposal.status, "proposed")

        let approved = try await center.approve(approvalID)
        let replay = try await executor.executeApproved(
            approvalID: approvalID, callID: "c_merge", tool: "memory_merge",
            arguments: args, turn: nil, approvalSeq: approved.decidedSeq
        )
        XCTAssertEqual(replay.status, .ok, replay.message ?? "")
        XCTAssertEqual(replay.summary, "合并了 2 条关于你的记忆：作息")
        let applySeq = try lastApplySeq()
        let mergedID = "f_\(applySeq)"
        XCTAssertEqual(replay.meta?.objectValue?["fact_id"]?.stringValue, mergedID)
        XCTAssertTrue(replay.content.contains("新事实 \(mergedID)"), replay.content)

        let oldOneAfter = try XCTUnwrap(try projector.fact(id: oldOne))
        XCTAssertEqual(oldOneAfter.status, "superseded")
        XCTAssertEqual(oldOneAfter.supersededBy, applySeq)
        XCTAssertEqual(try projector.fact(id: oldTwo)?.status, "superseded")
        let active = try projector.facts(about: "self")
        XCTAssertEqual(active.map(\.id), [mergedID])
        let merged = try XCTUnwrap(active.first)
        XCTAssertEqual(merged.topic, "作息")
        XCTAssertEqual(merged.statement, "晚上写代码，周末喜欢安静")
        XCTAssertEqual(merged.origin, "user_said", "任一条 user_said → 合并后 user_said")
        XCTAssertEqual(merged.weight, 1.0, accuracy: 0.0001)
        XCTAssertEqual(merged.sourceSeq, u1.seq)
        // 旧的几条不再被 narrative_read 列出
        let listed = try await execute("narrative_read", .object(["table": .string("facts")]))
        XCTAssertTrue(listed.content.contains(mergedID), listed.content)
        XCTAssertFalse(listed.content.contains(oldOne))
        XCTAssertFalse(listed.content.contains(oldTwo))
    }

    func testMemoryMergeAllInferenceKeepsInferenceAndValidationWritesNothing() async throws {
        let u = try await appendUser("我大概晚上效率高")
        let single = try await proposeApproveReplay(
            "user_model_propose",
            .object([
                "topic": .string("作息"), "statement": .string("大概晚上效率高"),
                "evidence": .array([.int(u.seq)]), "origin": .string("inference"),
            ]),
            callID: "c_inf1"
        )
        XCTAssertEqual(single.status, .ok, single.message ?? "")
        let oldID = "f_\(try lastApplySeq())"

        // 不存在的 id / 重复 id / 缺 topic → 拒且零 growth（不出卡）
        let growthBefore = try growthEvents().count
        let approvalsBefore = try projector.approvals().count
        let missing = try await execute(
            "memory_merge",
            mergeArgs(ids: [oldID, "f_99999"], topic: "作息", statement: "合并", evidence: [u.seq])
        )
        XCTAssertEqual(missing.status, .error)
        XCTAssertEqual(missing.errorKind, .toolInvalidArgs)
        XCTAssertTrue(missing.message?.contains("f_99999") ?? false, missing.message ?? "")
        let duplicate = try await execute(
            "memory_merge",
            mergeArgs(ids: [oldID, oldID], topic: "作息", statement: "合并", evidence: [u.seq])
        )
        XCTAssertEqual(duplicate.status, .error)
        XCTAssertEqual(duplicate.errorKind, .toolInvalidArgs)
        let emptyTopic = try await execute(
            "memory_merge",
            mergeArgs(ids: [oldID], topic: "  ", statement: "合并", evidence: [u.seq])
        )
        XCTAssertEqual(emptyTopic.status, .error)
        XCTAssertEqual(try growthEvents().count, growthBefore)
        XCTAssertEqual(try projector.approvals().count, approvalsBefore)

        // 单条改写：全是 inference → 合并后仍 inference（weight 0.4）
        let replay = try await proposeApproveReplay(
            "memory_merge",
            mergeArgs(ids: [oldID], topic: "效率", statement: "晚上效率更高", evidence: [u.seq]),
            callID: "c_inf_merge"
        )
        XCTAssertEqual(replay.status, .ok, replay.message ?? "")
        XCTAssertEqual(replay.summary, "合并了 1 条关于你的记忆：效率")
        let applySeq = try lastApplySeq()
        let merged = try XCTUnwrap(try projector.fact(id: "f_\(applySeq)"))
        XCTAssertEqual(merged.origin, "inference")
        XCTAssertEqual(merged.weight, 0.4, accuracy: 0.0001)
        XCTAssertEqual(merged.topic, "效率")
        XCTAssertEqual(merged.statement, "晚上效率更高")
        XCTAssertEqual(try projector.fact(id: oldID)?.status, "superseded")
    }

    func testUserModelProposeAndStyleNoteRejectDuplicateTopicAndPointToMerge() async throws {
        let u1 = try await appendUser("我一般晚上写代码")
        let u2 = try await appendUser("确实，晚上写")
        let first = try await proposeApproveReplay(
            "user_model_propose",
            .object([
                "topic": .string("作息"), "statement": .string("晚上写代码"),
                "evidence": .array([.int(u1.seq)]),
            ]),
            callID: "c_dup_seed"
        )
        XCTAssertEqual(first.status, .ok, first.message ?? "")
        let existingID = "f_\(try lastApplySeq())"

        // 同 topic 再叠一条 → 拒（tool_invalid_args），指向现有 id + memory_merge，零 growth
        let growthBefore = try growthEvents().count
        let dupModel = try await execute(
            "user_model_propose",
            .object([
                "topic": .string(" 作息 "), "statement": .string("晚上写代码比较多"),
                "evidence": .array([.int(u2.seq)]),
            ])
        )
        XCTAssertEqual(dupModel.status, .error)
        XCTAssertEqual(dupModel.errorKind, .toolInvalidArgs)
        XCTAssertTrue(dupModel.message?.contains(existingID) ?? false, dupModel.message ?? "")
        XCTAssertTrue(dupModel.message?.contains("memory_merge") ?? false, dupModel.message ?? "")

        // 同说法（statement）也拒：不同 topic 但说法一样
        let dupStatement = try await execute(
            "user_model_propose",
            .object([
                "topic": .string("别的"), "statement": .string("晚上写代码"),
                "evidence": .array([.int(u2.seq)]),
            ])
        )
        XCTAssertEqual(dupStatement.status, .error)
        XCTAssertTrue(dupStatement.message?.contains(existingID) ?? false, dupStatement.message ?? "")

        // style_note 同 trait 也拒
        let dupStyle = try await execute(
            "style_note",
            styleArgs(trait: "作息", note: "晚上写代码多一点", evidence: [u1.seq, u2.seq], conf: "explicit")
        )
        XCTAssertEqual(dupStyle.status, .error)
        XCTAssertEqual(dupStyle.errorKind, .toolInvalidArgs)
        XCTAssertTrue(dupStyle.message?.contains("memory_merge") ?? false, dupStyle.message ?? "")
        XCTAssertEqual(try growthEvents().count, growthBefore, "去重拒绝零 growth 写入")

        // 被拒后走 memory_merge 改写同一 id → 出卡（改写是合法出路）
        let rewrite = try await execute(
            "memory_merge",
            mergeArgs(ids: [existingID], topic: "作息", statement: "晚上写代码比较多", evidence: [u2.seq])
        )
        XCTAssertEqual(rewrite.status, .pendingApproval, rewrite.message ?? "")
    }

    // MARK: - 24h 拒绝记忆

    func testConfirmToolRejectMemoryBlocksSameArgsFor24hWithoutGrowth() async throws {
        _ = try await appendUser("周五提醒我交房租")
        let args: JSONValue = .object(["kind": .string("promise"), "title": .string("周五交房租")])
        let first = try await execute("prospective_add", args)
        XCTAssertEqual(first.status, .pendingApproval, first.message ?? "")
        let id = try XCTUnwrap(first.approvalID)
        _ = try await center.reject(id)
        let proposesBefore = try growthEvents().filter { $0.payload.op == "propose" }.count
        XCTAssertEqual(proposesBefore, 1)

        let again = try await execute("prospective_add", args)
        XCTAssertEqual(again.status, .denied)
        XCTAssertTrue(again.message?.contains("24 小时") ?? false, again.message ?? "")
        XCTAssertEqual(try growthEvents().filter { $0.payload.op == "propose" }.count, proposesBefore)
        XCTAssertEqual(try projector.approvals().count, 1)

        // 不同参数可出卡
        let different = try await execute(
            "prospective_add", .object(["kind": .string("promise"), "title": .string("周六交房租")])
        )
        XCTAssertEqual(different.status, .pendingApproval, different.message ?? "")
        XCTAssertEqual(try growthEvents().filter { $0.payload.op == "propose" }.count, proposesBefore + 1)

        // 过 24h：同参数重新出卡
        clock.advance(24 * 3_600 + 1)
        let fresh = try await execute("prospective_add", args)
        XCTAssertEqual(fresh.status, .pendingApproval, fresh.message ?? "")
        XCTAssertEqual(try growthEvents().filter { $0.payload.op == "propose" }.count, proposesBefore + 2)
    }

    // MARK: - 冻结

    /// 直接写账本冻结 / 解冻事件（与设置「成长」页开关同路径：`GrowthActions.setFrozen`）。
    private func writeFreeze(_ frozen: Bool) async throws {
        let event = try await writer.appendGrowth(
            op: frozen ? "freeze" : "unfreeze", tool: "growth_freeze",
            args: .object(["frozen": .bool(frozen)]), source: .user
        )
        try projector.apply(event)
    }

    func testFrozenBlocksAllRevisionToolsAndUnfreezeRestores() async throws {
        let u1 = try await appendUser("短一点")
        let u2 = try await appendUser("简短回复")
        try await writeFreeze(true)
        var growths = try growthEvents()
        XCTAssertEqual(growths.count, 1)
        XCTAssertEqual(growths[0].payload.op, "freeze")
        XCTAssertEqual(growths[0].payload.tool, "growth_freeze")
        XCTAssertEqual(growths[0].payload.args, .object(["frozen": .bool(true)]))
        XCTAssertEqual(growths[0].payload.proposalID, "")
        XCTAssertEqual(growths[0].payload.evidence, [])
        XCTAssertTrue(try projector.growthProposals().isEmpty, "freeze 不插提案")

        let calls: [(String, JSONValue)] = [
            ("style_note", styleArgs(trait: "短", note: "短回复", evidence: [u1.seq, u2.seq], conf: "explicit")),
            ("procedural_learn", proceduralArgs(name: "做法", whenToUse: "需要时", steps: ["一"])),
            ("question_ask", questionArgs(question: "冻着还能问吗？")),
            ("prospective_add", .object(["kind": .string("promise"), "title": .string("冻着还能记吗")])),
            ("relationship_propose", .object(["name": .string("冻"), "rel": .string("测试")])),
            ("user_model_propose", .object([
                "topic": .string("冻"), "statement": .string("冻结中"),
                "evidence": .array([.int(u1.seq)]),
            ])),
            ("memory_merge", .object([
                "ids": .array([.string("f_1"), .string("f_2")]),
                "topic": .string("冻"), "statement": .string("冻结中"),
                "evidence": .array([.int(u1.seq)]),
            ])),
        ]
        for (tool, args) in calls {
            let result = try await execute(tool, args)
            XCTAssertEqual(result.status, .error, tool)
            XCTAssertEqual(result.errorKind, .toolFailed, tool)
            XCTAssertTrue(result.message?.contains("成长已冻结") ?? false, "\(tool): \(result.message ?? "")")
        }
        XCTAssertEqual(try growthEvents().count, 1, "冻结期修订零 growth 写入")
        XCTAssertTrue(try projector.approvals().isEmpty, "冻结期不出卡")
        XCTAssertTrue(try projector.facts(about: "self").isEmpty)
        XCTAssertTrue(try projector.procedures().isEmpty)

        try await writeFreeze(false)
        growths = try growthEvents()
        XCTAssertEqual(growths.count, 2)
        XCTAssertEqual(growths[1].payload.op, "unfreeze")
        XCTAssertEqual(growths[1].payload.args, .object(["frozen": .bool(false)]))
        XCTAssertEqual(RevisionState.isFrozen(events: try events()), false)

        let style = try await execute(
            "style_note",
            styleArgs(trait: "短", note: "短回复", evidence: [u1.seq, u2.seq], conf: "explicit")
        )
        XCTAssertEqual(style.status, .ok, style.message ?? "")
        XCTAssertEqual(try projector.facts(about: "self").count, 1)
    }

    func testApproveReplayWhileFrozenErrorsAndKeepsProposalProposed() async throws {
        _ = try await appendUser("周五提醒我交房租")
        let args: JSONValue = .object(["kind": .string("promise"), "title": .string("周五交房租")])
        let pending = try await execute("prospective_add", args)
        XCTAssertEqual(pending.status, .pendingApproval)
        let approvalID = try XCTUnwrap(pending.approvalID)
        let requested = ApprovalPayload(json: try XCTUnwrap(try events().first(where: { $0.type == .approval })).payload)
        let proposalID = "gp_\(requested.callSeq)"

        try await writeFreeze(true)
        let approved = try await center.approve(approvalID)
        XCTAssertEqual(approved.status, "approved")
        let replay = try await executor.executeApproved(
            approvalID: approvalID, callID: "c_appr_frozen", tool: "prospective_add",
            arguments: args, turn: nil, approvalSeq: approved.decidedSeq
        )
        XCTAssertEqual(replay.status, .error)
        XCTAssertEqual(replay.errorKind, .toolFailed)
        XCTAssertTrue(replay.message?.contains("成长已冻结") ?? false, replay.message ?? "")
        XCTAssertEqual(try projector.growthProposal(id: proposalID)?.status, "proposed", "提案保持 proposed")
        XCTAssertTrue(try projector.prospects().isEmpty)
        XCTAssertEqual(try growthEvents().filter { $0.payload.op == "apply" }.count, 0)
        XCTAssertEqual(try growthEvents().filter { $0.payload.op == "freeze" }.count, 1)
    }

    // MARK: - 用户回合工具表 + 假模型冻结回合

    func testUserTurnExposesRevisionToolsAndFrozenModelCallIsRejected() async throws {
        let setupUser = try await appendUser("先记一句")
        let callArgs = styleArgs(trait: "短", note: "短回复", evidence: [setupUser.seq], conf: "explicit")
        let argsText = String(decoding: try JSONEncoder().encode(callArgs), as: UTF8.self)
        let freezeEvent = try await writer.appendGrowth(
            op: "freeze", tool: "growth_freeze",
            args: .object(["frozen": .bool(true)]), source: .assistant
        )
        try projector.apply(freezeEvent)

        let model = RevisionMockModel { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    usage: TokenUsage(prompt: 10, completion: 5),
                    toolCalls: [ModelToolCall(id: "m1", name: "style_note", arguments: argsText)]
                )
            }
            return ModelResponse(text: "好。", usage: TokenUsage(prompt: 20, completion: 4))
        }
        let runtime = AgentRuntime(
            root: base, writer: writer, projector: projector, model: model,
            clock: clock, persona: persona, tools: executor,
            deepSeekKeyProvider: { nil }, approvalCenter: center,
            usageMeter: meter, maxSteps: 10
        )
        let result = try await runtime.send("以后回我短一点")
        XCTAssertEqual(result.reply, "好。")
        let firstRequest = try XCTUnwrap(model.requests.first)
        XCTAssertEqual(firstRequest.tools.count, 31, "用户回合：常驻 15 + 按需 16（连接器 2 + 修订 7 + 工作台 7，无 DeepSeek key）")
        let toolNames = firstRequest.tools.compactMap {
            $0.objectValue?["function"]?.objectValue?["name"]?.stringValue
        }
        for name in ToolRegistry.revisionToolNames {
            XCTAssertTrue(toolNames.contains(name), name)
        }
        let all = try events()
        let reject = try XCTUnwrap(all.last(where: {
            $0.type == .toolResult && ToolResultPayload(json: $0.payload).tool == "style_note"
        }))
        let payload = ToolResultPayload(json: reject.payload)
        XCTAssertEqual(payload.status, .error)
        XCTAssertTrue(payload.message?.contains("成长已冻结") ?? false, payload.message ?? "")
        let growthOps = all.filter { $0.type == .growth }.map { GrowthPayload(json: $0.payload).op }
        XCTAssertEqual(growthOps, ["freeze"], "冻结回合零修订生效")
    }
}
