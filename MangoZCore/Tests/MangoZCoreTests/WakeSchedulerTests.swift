import XCTest
import MangoZKit
@testable import MangoZCore

/// P4.5：醒来回合（`AgentRuntime.runWake`）+ `WakeScheduler` 七路分派 / 门 1·2·3 / 只读闸 / 主动消息投影。
final class WakeSchedulerTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private var root: URL!
    private var home: URL!
    private var work: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var reader: LedgerReader!
    private var projector: Projector!
    private var meter: UsageMeter!
    private var scheduler: WakeScheduler!
    private var approvals: ApprovalCenter!
    private var executor: ToolExecutor!
    private var runtime: AgentRuntime!
    private var clock: MutableClock!
    private var model: ScriptedModel!
    private var persona: PersonaSpec!

    private final class MutableClock: Clock, @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ date: Date) { current = date }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func set(_ date: Date) {
            lock.lock()
            current = date
            lock.unlock()
        }
    }

    private final class ScriptedModel: ModelClient, @unchecked Sendable {
        typealias Handler = @Sendable (ModelRequest, Int) async throws -> ModelResponse
        private let lock = NSLock()
        private var recorded: [ModelRequest] = []
        private var handler: Handler

        init(handler: @escaping Handler) { self.handler = handler }

        func setHandler(_ handler: @escaping Handler) {
            lock.lock()
            self.handler = handler
            lock.unlock()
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
            let current = handler
            lock.unlock()
            return try await current(request, index)
        }
    }

    private final class IDSequence: @unchecked Sendable {
        private let lock = NSLock()
        private var next = 0

        func make(prefix: String) -> String {
            lock.lock()
            defer { lock.unlock() }
            next += 1
            return prefix + String(format: "%08x", next)
        }
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = tz
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = 0
        return components.date!
    }

    private var fixedNow: Date { date(2026, 12, 21, 14, 0) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-wakesched-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = root.appending(path: "home", directoryHint: .isDirectory)
        work = root.appending(path: "work", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try AppPaths.prepare(root: root)

        clock = MutableClock(fixedNow)
        let ids = IDSequence()
        let idGen = IDGen(turn: { ids.make(prefix: "t_") }, entity: { ids.make(prefix: $0) })
        log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        writer = LedgerWriter(log: log, clock: clock, idGen: idGen)
        reader = LedgerReader(log: log)
        projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
        meter = UsageMeter(clock: clock, timeZone: tz)
        scheduler = WakeScheduler(
            root: root, writer: writer, reader: reader, projector: projector,
            clock: clock, idGen: idGen, timeZone: tz, usageMeter: meter
        )
        approvals = ApprovalCenter(
            writer: writer, reader: reader, projector: projector, clock: clock, ttl: 1800
        )
        executor = ToolExecutor(
            writer: writer, reader: reader, projector: projector, clock: clock,
            idGen: idGen, home: home, workspaceRoots: [work],
            deepSeekKeyProvider: { nil }, webRetry: .immediate(), approvalTTL: 1800,
            approvals: approvals, usageMeter: meter, wakeScheduler: scheduler
        )
        persona = try TestFixtures.loadPersona()
        model = ScriptedModel { _, _ in
            throw ModelClientError.invalidResponse("model not scripted")
        }
        runtime = AgentRuntime(
            root: root, writer: writer, projector: projector, model: model,
            clock: clock, persona: persona, tools: executor,
            deepSeekKeyProvider: { nil }, approvalCenter: approvals, usageMeter: meter
        )
    }

    override func tearDownWithError() throws {
        projector.close()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - 辅助

    private func wire() async {
        await scheduler.attachRunner(runtime)
    }

    private func appendUser(_ text: String, turn: String = "t_user") async throws -> LedgerEvent {
        let event = try await writer.appendUserMessage(text: text, channel: "s", turn: turn)
        try projector.apply(event)
        return event
    }

    @discardableResult
    private func appendProspect(
        id: String, title: String = "看 CI",
        dueAt: String, expireAt: String? = "2026-12-21T23:00:00.000+08:00",
        originSeq: Int64? = nil
    ) async throws -> LedgerEvent {
        let event = try await writer.append(
            type: .prospect, source: .user, turn: "t_user", originSeq: originSeq,
            payload: ProspectPayload(
                op: "add", id: id, kind: "promise", title: title,
                dueAt: dueAt, expireAt: expireAt
            ).json
        )
        try projector.apply(event)
        return event
    }

    private func scheduleWake(
        _ prospectiveID: String,
        after: String? = "30m",
        at: String? = nil,
        expireAt: String? = nil,
        onReady: String? = nil,
        callSeq: Int64
    ) async throws -> String {
        var args: [String: JSONValue] = [
            "prospective_id": .string(prospectiveID),
            "because": .string("盯着 CI"),
            "check": .string("看 CI 跑完没有"),
        ]
        if let after { args["after"] = .string(after) }
        if let at { args["at"] = .string(at) }
        if let expireAt { args["expire_at"] = .string(expireAt) }
        if let onReady { args["on_ready"] = .string(onReady) }
        let result = await scheduler.scheduleWake(
            arguments: .object(args), callID: "call_\(callSeq)", callSeq: callSeq,
            turn: "t_user", approved: false, approvalID: nil, approvalSeq: nil
        )
        guard case .done(let content, _, _) = result else {
            XCTFail("scheduleWake 失败：\(result)")
            throw NSError(domain: "WakeSchedulerTests", code: 1)
        }
        let json = try JSONDecoder().decode(JSONValue.self, from: Data(content.utf8))
        return try XCTUnwrap(json["id"]?.stringValue)
    }

    private static func toolCall(_ id: String, _ name: String, _ args: JSONValue) -> ModelToolCall {
        let data = (try? JSONEncoder().encode(args)) ?? Data("{}".utf8)
        return ModelToolCall(id: id, name: name, arguments: String(decoding: data, as: UTF8.self))
    }

    private func readCall(_ id: String = "c_read", path: String = "ci.txt") -> ModelToolCall {
        Self.toolCall(id, "read", .object(["path": .string(path)]))
    }

    private func events() throws -> [LedgerEvent] {
        try reader.readAll()
    }

    private func wakes() throws -> [ProjectedWake] {
        try projector.wakes()
    }

    private func assistantEvents() throws -> [LedgerEvent] {
        try events().filter { $0.type == .assistantMessage }
    }

    private func prospectStatus(_ id: String) throws -> String? {
        let rows = try projector.box.rows(
            "SELECT status FROM prospects WHERE id = ?;", [.text(id)]
        )
        return rows.first?[0].stringValue
    }

    // MARK: - self_scheduled：开口（门 3 + 工具证据 + 投影收口）

    func testSelfScheduledSpeaksWithEvidenceAndWritesProactiveDone() async throws {
        await wire()
        clock.set(date(2026, 12, 21, 13, 0))
        let user = try await appendUser("盯着 CI，半小时后自己看看")
        clock.set(fixedNow)
        try await appendProspect(
            id: "p_ci", title: "看 CI",
            dueAt: "2026-12-21T14:30:00.000+08:00", originSeq: user.seq
        )
        let wakeID = try await scheduleWake("p_ci", callSeq: 1)
        XCTAssertEqual(
            scheduler.nextFireDate(after: fixedNow),
            date(2026, 12, 21, 14, 30)
        )
        try Data("all green\n".utf8).write(to: work.appending(path: "ci.txt"))

        model.setHandler { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    usage: TokenUsage(prompt: 10, completion: 5),
                    toolCalls: [self.readCall()]
                )
            }
            return ModelResponse(text: "CI 跑完了，绿的。", usage: TokenUsage(prompt: 12, completion: 6))
        }

        clock.set(date(2026, 12, 21, 14, 30))
        await scheduler.tick()

        let all = try events()
        let userEvents = all.filter { $0.type == .userMessage }
        XCTAssertEqual(userEvents.map(\.seq), [user.seq], "醒来回合不写 user_message")

        let scheduleEvent = try XCTUnwrap(all.first {
            $0.type == .wake && WakePayload(json: $0.payload).op == "schedule"
        })
        XCTAssertEqual(WakePayload(json: scheduleEvent.payload).id, wakeID)
        let fireEvent = try XCTUnwrap(all.first {
            $0.type == .wake && WakePayload(json: $0.payload).op == "fire"
        })
        XCTAssertEqual(fireEvent.originSeq, scheduleEvent.seq)
        XCTAssertEqual(fireEvent.source, .selfScheduled)
        XCTAssertEqual(WakePayload(json: fireEvent.payload).fires, 1)
        XCTAssertEqual(WakePayload(json: fireEvent.payload).source, "self_scheduled")

        let readEvent = try XCTUnwrap(all.first { $0.type == .toolResult })
        let readPayload = ToolResultPayload(json: readEvent.payload)
        XCTAssertEqual(readPayload.tool, "read")
        XCTAssertEqual(readPayload.status, .ok)
        XCTAssertTrue(readPayload.content.contains("all green"))

        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        XCTAssertEqual(assistants[0].originSeq, fireEvent.seq)
        XCTAssertEqual(assistants[0].source, .assistant)
        let assistant = AssistantMessagePayload(json: assistants[0].payload)
        XCTAssertEqual(assistant.kind, "proactive")
        XCTAssertEqual(assistant.text, "CI 跑完了，绿的。")
        let evidence = assistant.grounding["evidence_seqs"]?.arrayValue?.compactMap(\.intValue) ?? []
        XCTAssertTrue(evidence.contains(user.seq), "候选证据：前瞻 source_seq")
        XCTAssertTrue(evidence.contains(readEvent.seq), "本轮工具结果 seq 进 evidence")
        let toolSeqs = assistant.grounding["tool_seqs"]?.arrayValue?.compactMap(\.intValue) ?? []
        XCTAssertEqual(toolSeqs, [readEvent.seq])

        let done = try XCTUnwrap(all.first {
            $0.type == .wake && WakePayload(json: $0.payload).op == "done"
        })
        XCTAssertEqual(WakePayload(json: done.payload).result, "CI 跑完了，绿的。")
        XCTAssertTrue(WakePayload(json: done.payload).evidence.contains(readEvent.seq))

        let rows = try wakes()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].id, wakeID)
        XCTAssertEqual(rows[0].status, "done")
        XCTAssertEqual(rows[0].fires, 1)
        XCTAssertEqual(rows[0].firedSeq, fireEvent.seq)
        XCTAssertEqual(rows[0].result, "CI 跑完了，绿的。")
        XCTAssertEqual(try prospectStatus("p_ci"), "done")

        let messages = try projector.messages()
        XCTAssertEqual(messages.last?.role, "assistant")
        XCTAssertEqual(messages.last?.kind, "proactive")
        XCTAssertEqual(messages.last?.text, "CI 跑完了，绿的。")

        let ticks = scheduler.ticks.read()
        XCTAssertEqual(ticks.count, 1)
        XCTAssertEqual(ticks[0].kind, .selfScheduled)
        XCTAssertEqual(ticks[0].slot, "14:30")
        XCTAssertEqual(ticks[0].decision, .acted)
        XCTAssertEqual(ticks[0].why, "gate.all_pass")
        XCTAssertEqual(ticks[0].wakeID, wakeID)
        XCTAssertEqual(ticks[0].ledgerSeq, assistants[0].seq)

        let used = await meter.used("proactive_speak")
        XCTAssertEqual(used, 1)

        let requests = model.requests
        XCTAssertEqual(requests.count, 2)
        let dynamic = try XCTUnwrap(requests[0].messages.last?.content)
        XCTAssertTrue(dynamic.contains(
            "【你为什么醒】self_scheduled · 账本 seq \(scheduleEvent.seq)：盯着 CI"
        ))
        XCTAssertTrue(dynamic.contains("【这次要做的】check: 看 CI 跑完没有"))
        XCTAssertTrue(dynamic.contains(
            "【约束】只读检查；有结果才说；没结果且还要追，就再次调用 wake.schedule（同一 prospective_id）"
        ))
        XCTAssertTrue(dynamic.contains("【门禁】可开口；有结果且说得出处才说"))
        XCTAssertFalse(dynamic.contains("【用户说】"), "醒来回合不拼用户消息段")
        XCTAssertNil(scheduler.nextFireDate(after: date(2026, 12, 21, 14, 31)))
    }

    // MARK: - on_ready quiet：不写消息，结果进 wake(result) + 收口前瞻

    func testOnReadyQuietWritesResultWithoutMessage() async throws {
        await wire()
        clock.set(date(2026, 12, 21, 13, 0))
        let user = try await appendUser("盯着 CI")
        clock.set(fixedNow)
        try await appendProspect(
            id: "p_quiet", dueAt: "2026-12-21T14:30:00.000+08:00", originSeq: user.seq
        )
        let wakeID = try await scheduleWake("p_quiet", onReady: "quiet", callSeq: 1)
        try Data("still running\n".utf8).write(to: work.appending(path: "ci.txt"))
        model.setHandler { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    toolCalls: [self.readCall()]
                )
            }
            return ModelResponse(text: "还在跑，没结果。")
        }

        clock.set(date(2026, 12, 21, 14, 30))
        await scheduler.tick()

        XCTAssertTrue(try assistantEvents().isEmpty, "quiet 不写 assistant_message")
        XCTAssertEqual(try projector.messages().count, 1, "只有原来的 user_message")
        let rows = try wakes()
        XCTAssertEqual(rows[0].status, "done")
        XCTAssertEqual(rows[0].result, "还在跑，没结果。")
        let resultEvent = try XCTUnwrap(try events().first {
            $0.type == .wake && WakePayload(json: $0.payload).op == "result"
        })
        let payload = WakePayload(json: resultEvent.payload)
        XCTAssertEqual(payload.id, wakeID)
        XCTAssertEqual(payload.result, "还在跑，没结果。")
        XCTAssertFalse(payload.evidence.isEmpty)
        XCTAssertEqual(try prospectStatus("p_quiet"), "done")
        let ticks = scheduler.ticks.read()
        XCTAssertEqual(ticks[0].decision, .silent)
        XCTAssertEqual(ticks[0].why, "gate.all_pass")
        let used = await meter.used("proactive_speak")
        XCTAssertEqual(used, 0)
        let request = try XCTUnwrap(model.requests.first)
        XCTAssertTrue(
            request.messages.last?.content.contains("【门禁】静默时段只读检查，不写消息") ?? false
        )
    }

    // MARK: - 门 2 静默时段：只读检查不开口，前瞻保持 open

    func testQuietHoursOnlyCheckAndDoNotSpeak() async throws {
        await wire()
        clock.set(date(2026, 12, 21, 23, 40))
        let user = try await appendUser("晚上再看一眼 CI")
        try await appendProspect(
            id: "p_night", dueAt: "2026-12-21T23:50:00.000+08:00",
            expireAt: "2026-12-22T08:00:00.000+08:00", originSeq: user.seq
        )
        _ = try await scheduleWake("p_night", after: "10m", callSeq: 1)
        try Data("night build\n".utf8).write(to: work.appending(path: "ci.txt"))
        model.setHandler { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    toolCalls: [self.readCall()]
                )
            }
            return ModelResponse(text: "夜里看过了，绿。")
        }

        clock.set(date(2026, 12, 21, 23, 50))
        await scheduler.tick()

        XCTAssertTrue(try assistantEvents().isEmpty)
        let rows = try wakes()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].status, "done")
        XCTAssertEqual(rows[0].result, "夜里看过了，绿。")
        XCTAssertEqual(try prospectStatus("p_night"), "open", "静默只检查不交付，前瞻不 done")
        let ticks = scheduler.ticks.read()
        XCTAssertEqual(ticks[0].kind, .selfScheduled)
        XCTAssertEqual(ticks[0].decision, .silent)
        XCTAssertEqual(ticks[0].why, "gate.quiet")
        let request = try XCTUnwrap(model.requests.first)
        XCTAssertTrue(
            request.messages.last?.content.contains("【门禁】静默时段只读检查，不写消息") ?? false
        )
        let used = await meter.used("proactive_speak")
        XCTAssertEqual(used, 0)
    }

    // MARK: - 门 3：说得出处吗（候选证据不在账本 + 没工具 → 不写半条）

    func testGateThreeRejectsNoSourceAndWritesDecision() async throws {
        await wire()
        try await appendProspect(
            id: "p_bad", dueAt: "2026-12-21T14:30:00.000+08:00",
            originSeq: 999_999
        )
        _ = try await scheduleWake("p_bad", callSeq: 1)
        model.setHandler { _, _ in
            ModelResponse(text: "我觉得应该好了。")
        }

        clock.set(date(2026, 12, 21, 14, 30))
        await scheduler.tick()

        XCTAssertTrue(try assistantEvents().isEmpty, "门 3 不过不写 assistant_message")
        XCTAssertEqual(try projector.messages().count, 0)
        let all = try events()
        let decisionEvent = try XCTUnwrap(all.first { $0.type == .decision })
        let decision = DecisionPayload(json: decisionEvent.payload)
        XCTAssertEqual(decision.gate, "evidence")
        XCTAssertFalse(decision.passed)
        XCTAssertEqual(decision.reason, "no_source")
        XCTAssertEqual(decision.wakeID, "wk_00000001")
        XCTAssertEqual(decision.evidence, [999_999])
        XCTAssertEqual(decisionEvent.originSeq, all.first {
            $0.type == .wake && WakePayload(json: $0.payload).op == "fire"
        }?.seq)
        let rows = try wakes()
        XCTAssertEqual(rows[0].status, "done")
        XCTAssertEqual(rows[0].result, "没说出处，没开口")
        let ticks = scheduler.ticks.read()
        XCTAssertEqual(ticks[0].decision, .silent)
        XCTAssertEqual(ticks[0].why, "gate.no_source")
        XCTAssertEqual(ticks[0].ledgerSeq, decisionEvent.seq)
        XCTAssertEqual(try prospectStatus("p_bad"), "open")
        XCTAssertEqual(model.requests.count, 1, "只请求一次，没有工具往返")
    }

    // MARK: - 醒来回合只读闸：写类工具被拒（不执行），read 放行

    func testWakeTurnRejectsWriteToolWithoutExecuting() async throws {
        await wire()
        clock.set(date(2026, 12, 21, 13, 0))
        let user = try await appendUser("盯着 CI")
        clock.set(fixedNow)
        try await appendProspect(
            id: "p_ro", dueAt: "2026-12-21T14:30:00.000+08:00", originSeq: user.seq
        )
        _ = try await scheduleWake("p_ro", callSeq: 1)
        try Data("green\n".utf8).write(to: work.appending(path: "ci.txt"))
        model.setHandler { _, index in
            switch index {
            case 0:
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    toolCalls: [Self.toolCall("c_w", "write", .object([
                        "path": .string("blocked.txt"), "content": .string("nope"),
                    ]))]
                )
            case 1:
                return ModelResponse(
                    text: "", finishReason: "tool_calls", toolCalls: [self.readCall("c_r")]
                )
            default:
                return ModelResponse(text: "查过了，CI 是绿的。")
            }
        }

        clock.set(date(2026, 12, 21, 14, 30))
        await scheduler.tick()

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: work.appending(path: "blocked.txt").path),
            "写类工具在醒来回合不执行"
        )
        let results = try events().filter { $0.type == .toolResult }.map {
            ToolResultPayload(json: $0.payload)
        }
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].tool, "write")
        XCTAssertEqual(results[0].status, .error)
        XCTAssertTrue(results[0].message?.contains("醒来回合只读") ?? false)
        XCTAssertEqual(results[1].tool, "read")
        XCTAssertEqual(results[1].status, .ok)
        let writeCall = try XCTUnwrap(try events().first {
            $0.type == .toolCall && ToolCallPayload(json: $0.payload).tool == "write"
        })
        XCTAssertEqual(ToolCallPayload(json: writeCall.payload).effect, .write)

        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        let assistant = AssistantMessagePayload(json: assistants[0].payload)
        XCTAssertEqual(assistant.kind, "proactive")
        let evidence = assistant.grounding["evidence_seqs"]?.arrayValue?.compactMap(\.intValue) ?? []
        let readSeq = try XCTUnwrap(try events().last { $0.type == .toolResult && $0.seq > writeCall.seq })
        XCTAssertTrue(evidence.contains(user.seq))
        XCTAssertTrue(evidence.contains(readSeq.seq))
        XCTAssertEqual(scheduler.ticks.read().first?.decision, .acted)
    }

    // MARK: - 醒来回合再次 wake.schedule（同一前瞻）：旧 wake done、前瞻保持 open

    func testWakeTurnRescheduleKeepsProspectOpenAndSupersedesOldWake() async throws {
        await wire()
        clock.set(date(2026, 12, 21, 13, 0))
        let user = try await appendUser("盯着 CI，多等一会")
        clock.set(fixedNow)
        try await appendProspect(
            id: "p_again", dueAt: "2026-12-21T14:30:00.000+08:00", originSeq: user.seq
        )
        let oldWakeID = try await scheduleWake("p_again", callSeq: 1)
        try Data("still running\n".utf8).write(to: work.appending(path: "ci.txt"))
        model.setHandler { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    toolCalls: [Self.toolCall("c_resched", "wake.schedule", .object([
                        "prospective_id": .string("p_again"),
                        "because": .string("再等等 CI"),
                        "check": .string("再跑一次看"),
                        "after": .string("30m"),
                    ]))]
                )
            }
            return ModelResponse(text: "还没好，半小时后再看。")
        }

        clock.set(date(2026, 12, 21, 14, 30))
        await scheduler.tick()

        let rows = try wakes().sorted { $0.createdSeq < $1.createdSeq }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].id, oldWakeID)
        XCTAssertEqual(rows[0].status, "done")
        XCTAssertEqual(rows[0].result, "还没好，半小时后再看。")
        XCTAssertEqual(rows[1].status, "armed")
        XCTAssertEqual(rows[1].dueAt, "2026-12-21T16:00:00.000+08:00", "第 2 次退避 3× · 1.5h")
        XCTAssertEqual(rows[1].baseInterval, 1800)
        XCTAssertEqual(try prospectStatus("p_again"), "open", "改期不关前瞻")
        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        XCTAssertEqual(AssistantMessagePayload(json: assistants[0].payload).kind, "proactive")
        XCTAssertEqual(scheduler.ticks.read().first?.decision, .acted)
        let used = await meter.used("self_wake")
        XCTAssertEqual(used, 2)
        let message = try XCTUnwrap(model.requests.first?.messages.last?.content)
        XCTAssertTrue(message.contains("只读检查；有结果才说；没结果且还要追，就再次调用 wake.schedule"))
    }

    // MARK: - 过期：wake(expired) + prospect(expire) + 「没赶上，不追了」

    func testExpiredWakeWritesExpiredAndTemplateMessage() async throws {
        await wire()
        try await appendProspect(
            id: "p_late", dueAt: "2026-12-21T14:30:00.000+08:00",
            expireAt: "2026-12-21T14:35:00.000+08:00"
        )
        _ = try await scheduleWake(
            "p_late", expireAt: "2026-12-21T14:35:00.000+08:00", callSeq: 1
        )
        model.setHandler { _, _ in
            throw ModelClientError.invalidResponse("过期不该调模型")
        }

        clock.set(date(2026, 12, 21, 14, 40))
        await scheduler.tick()

        XCTAssertTrue(model.requests.isEmpty, "过期不跑醒来回合")
        let rows = try wakes()
        XCTAssertEqual(rows[0].status, "expired")
        XCTAssertEqual(rows[0].result, "过期没追上")
        XCTAssertEqual(try prospectStatus("p_late"), "expired")
        let all = try events()
        XCTAssertNotNil(all.first {
            $0.type == .wake && WakePayload(json: $0.payload).op == "expired"
        })
        XCTAssertNotNil(all.first {
            $0.type == .prospect && ProspectPayload(json: $0.payload).op == "expire"
        })
        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        let assistant = AssistantMessagePayload(json: assistants[0].payload)
        XCTAssertEqual(assistant.kind, "proactive")
        XCTAssertEqual(assistant.text, "没赶上，不追了")
        let evidence = assistant.grounding["evidence_seqs"]?.arrayValue?.compactMap(\.intValue) ?? []
        let scheduleEvent = try XCTUnwrap(all.first {
            $0.type == .wake && WakePayload(json: $0.payload).op == "schedule"
        })
        XCTAssertEqual(evidence, [scheduleEvent.seq])
        let ticks = scheduler.ticks.read()
        XCTAssertEqual(ticks.count, 1)
        XCTAssertEqual(ticks[0].decision, .expired)
        XCTAssertEqual(ticks[0].why, "gate.all_pass")
        XCTAssertEqual(ticks[0].ledgerSeq, assistants[0].seq)
        let used = await meter.used("proactive_speak")
        XCTAssertEqual(used, 1)
    }

    // MARK: - 门 2 刚聊过 / 用户优先：延后不出模型；让位解除后恢复

    func testGateTwoRecentChatAndUserBusyDeferThenFire() async throws {
        await wire()
        _ = try await appendUser("我先说一句")
        try await appendProspect(
            id: "p_chat", dueAt: "2026-12-21T14:30:00.000+08:00"
        )
        let wakeID = try await scheduleWake("p_chat", callSeq: 1)
        model.setHandler { _, _ in
            ModelResponse(text: "有结果了。")
        }

        // 14:20 刚聊过 → 14:30 的醒被延后
        clock.set(date(2026, 12, 21, 14, 20))
        _ = try await appendUser("再聊一句")
        clock.set(date(2026, 12, 21, 14, 30))
        await scheduler.tick()
        XCTAssertTrue(model.requests.isEmpty)
        XCTAssertEqual(try wakes()[0].status, "armed")
        XCTAssertEqual(scheduler.ticks.read().last?.decision, .deferred)
        XCTAssertEqual(scheduler.ticks.read().last?.why, "gate.recent_chat")
        XCTAssertNil(try events().first {
            $0.type == .wake && WakePayload(json: $0.payload).op == "fire"
        })

        // 15:25 已过 1h，但用户正在输入 → user_busy 延后
        clock.set(date(2026, 12, 21, 15, 25))
        await scheduler.yieldToUser()
        await scheduler.tick()
        XCTAssertTrue(model.requests.isEmpty)
        XCTAssertEqual(scheduler.ticks.read().last?.why, "gate.user_busy")
        XCTAssertEqual(try wakes()[0].status, "armed")

        // 用户回合结束 → 同刻 tick 受理
        await scheduler.endUserTurn()
        await scheduler.tick()
        let rows = try wakes()
        XCTAssertEqual(rows[0].id, wakeID)
        XCTAssertEqual(rows[0].status, "done")
        XCTAssertEqual(model.requests.count, 1)
        XCTAssertEqual(scheduler.ticks.read().last?.decision, .acted)
        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        XCTAssertEqual(AssistantMessagePayload(json: assistants[0].payload).kind, "proactive")
    }

    // MARK: - prospective_due：到期前瞻提醒一次 + 标 remind（不重复）

    func testProspectiveDueRemindsOnce() async throws {
        await wire()
        clock.set(date(2026, 12, 21, 14, 0))
        let user = try await appendUser("提醒我交房租")
        try await appendProspect(
            id: "p_rent", title: "交房租",
            dueAt: "2026-12-21T14:10:00.000+08:00", originSeq: user.seq
        )
        model.setHandler { _, _ in
            ModelResponse(text: "到点了，该交房租了。")
        }

        clock.set(date(2026, 12, 21, 15, 5))
        await scheduler.tick()

        let all = try events()
        let fire = try XCTUnwrap(all.first {
            $0.type == .wake && WakePayload(json: $0.payload).op == "fire"
        })
        let firePayload = WakePayload(json: fire.payload)
        XCTAssertEqual(firePayload.prospectiveID, "p_rent")
        XCTAssertEqual(firePayload.source, "prospective_due")
        XCTAssertEqual(fire.source, .prospectiveDue)
        let remind = try XCTUnwrap(all.first {
            $0.type == .prospect && ProspectPayload(json: $0.payload).op == "remind"
        })
        XCTAssertEqual(ProspectPayload(json: remind.payload).id, "p_rent")
        let remindedRow = try XCTUnwrap(projector.box.rows(
            "SELECT remind_count, status FROM prospects WHERE id = 'p_rent';"
        ).first)
        XCTAssertEqual(remindedRow[0].intValue, 1)
        XCTAssertEqual(remindedRow[1].stringValue, "open")
        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        XCTAssertEqual(AssistantMessagePayload(json: assistants[0].payload).kind, "proactive")
        let ticks = scheduler.ticks.read()
        XCTAssertEqual(ticks.count, 1)
        XCTAssertEqual(ticks[0].kind, .prospectiveDue)
        XCTAssertEqual(ticks[0].slot, "14:10")
        XCTAssertEqual(ticks[0].decision, .acted)
        XCTAssertEqual(ticks[0].why, "gate.all_pass")
        XCTAssertEqual(ticks[0].ledgerSeq, assistants[0].seq)
        let request = try XCTUnwrap(model.requests.first)
        XCTAssertTrue(
            request.messages.last?.content.contains("【你为什么醒】prospective_due") ?? false
        )
        XCTAssertTrue(
            request.messages.last?.content.contains("到期前瞻：交房租") ?? false
        )

        // 再 tick 不重复提醒
        clock.set(date(2026, 12, 21, 15, 6))
        await scheduler.tick()
        XCTAssertEqual(model.requests.count, 1)
        XCTAssertEqual(scheduler.ticks.read().count, 1)
    }

    // MARK: - 醒来回合第 6 次 wake.schedule：出审批卡即停，不写半条

    func testWakeTurnSixthScheduleStopsAtApprovalCard() async throws {
        await wire()
        clock.set(date(2026, 12, 21, 13, 0))
        let user = try await appendUser("把这几件都盯着")
        clock.set(fixedNow)
        let due = "2026-12-21T16:00:00.000+08:00"
        for index in 1...4 {
            try await appendProspect(id: "p_other\(index)", dueAt: due, originSeq: user.seq)
            _ = try await scheduleWake("p_other\(index)", after: "2h", callSeq: Int64(index))
        }
        try await appendProspect(
            id: "p_sixth", dueAt: "2026-12-21T14:30:00.000+08:00", originSeq: user.seq
        )
        _ = try await scheduleWake("p_sixth", after: "30m", callSeq: 5)
        let usedBefore = await meter.used("self_wake")
        XCTAssertEqual(usedBefore, 5)

        model.setHandler { _, _ in
            ModelResponse(
                text: "", finishReason: "tool_calls",
                toolCalls: [Self.toolCall("c_6", "wake.schedule", .object([
                    "prospective_id": .string("p_sixth"),
                    "because": .string("再追一次"),
                    "check": .string("再看 CI"),
                    "after": .string("30m"),
                ]))]
            )
        }

        clock.set(date(2026, 12, 21, 14, 30))
        await scheduler.tick()

        let all = try events()
        let approvalEvent = try XCTUnwrap(all.first { $0.type == .approval })
        let approval = ApprovalPayload(json: approvalEvent.payload)
        XCTAssertEqual(approval.tool, "wake.schedule")
        XCTAssertEqual(approval.status, .requested)
        XCTAssertEqual(approval.preview.title, "第 6 次自定唤醒")
        XCTAssertTrue(try assistantEvents().isEmpty, "出卡即停，不写半条回复")
        XCTAssertEqual(model.requests.count, 1)
        let myWake = try XCTUnwrap(try wakes().first { $0.prospectiveID == "p_sixth" })
        XCTAssertEqual(myWake.status, "done", "当前 fired 行收口")
        XCTAssertEqual(myWake.result, "等你批准下一次唤醒")
        let tick = try XCTUnwrap(scheduler.ticks.read().last)
        XCTAssertEqual(tick.decision, .acted)
        XCTAssertEqual(tick.why, "approval_pending")
        XCTAssertEqual(try prospectStatus("p_sixth"), "open")
        let usedAfter = await meter.used("self_wake")
        XCTAssertEqual(usedAfter, 5, "出卡不扣预算")
    }
}
