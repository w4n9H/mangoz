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

    private final class SpyDriftProbes: DriftProbing, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [(now: Date?, force: Bool)] = []

        var calls: [(now: Date?, force: Bool)] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }

        func runIfDue(now: Date?, force: Bool) async -> DriftProbeReport? {
            lock.lock()
            recorded.append((now, force))
            lock.unlock()
            return nil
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

    // MARK: - P11.2 自记自唤醒辅助

    @discardableResult
    private func appendSelfNote(
        id: String, kind: String = "say", text: String = "想问他昨晚说的方案后来咋样了",
        sourceSeqs: [Int64], expireAt: String? = "2026-12-21T20:00:00.000+08:00"
    ) async throws -> LedgerEvent {
        let event = try await writer.appendSelfNote(
            op: "add", id: id, kind: kind, text: text,
            sourceSeqs: sourceSeqs, expireAt: expireAt, source: .assistant, turn: "t_user"
        )
        try projector.apply(event)
        return event
    }

    private func scheduleSelfNoteWake(
        _ noteID: String, at: String? = nil, after: String? = nil,
        onReady: String? = nil, callSeq: Int64
    ) async throws -> String {
        var args: [String: JSONValue] = [
            "self_note_id": .string(noteID),
            "because": .string("想问他昨晚说的方案"),
            "check": .string("看要不要说"),
        ]
        if let at { args["at"] = .string(at) }
        if let after { args["after"] = .string(after) }
        if let onReady { args["on_ready"] = .string(onReady) }
        let result = await scheduler.scheduleWake(
            arguments: .object(args), callID: "call_\(callSeq)", callSeq: callSeq,
            turn: "t_user", approved: false, approvalID: nil, approvalSeq: nil
        )
        guard case .done(let content, _, _) = result else {
            XCTFail("scheduleSelfNoteWake 失败：\(result)")
            throw NSError(domain: "WakeSchedulerTests", code: 1)
        }
        let json = try JSONDecoder().decode(JSONValue.self, from: Data(content.utf8))
        return try XCTUnwrap(json["id"]?.stringValue)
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
        XCTAssertEqual(ticks.filter { $0.kind == .selfScheduled }.count, 1)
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
            "【你为什么醒】self_scheduled · 承诺 p_ci · 账本 seq \(scheduleEvent.seq)：盯着 CI"
        ))
        XCTAssertTrue(dynamic.contains("【这次要做的】check: 看 CI 跑完没有"))
        XCTAssertTrue(dynamic.contains(
            "【约束】只读检查；有结果才说；没结果且还要追，就再次调用 wake_schedule 沿用本次承诺（prospective_id=p_ci，省略也默认沿用）"
        ))
        XCTAssertTrue(dynamic.contains("【门禁】可开口；有结果且说得出处才说"))
        XCTAssertFalse(dynamic.contains("【用户说】"), "醒来回合不拼用户消息段")
        XCTAssertEqual(
            scheduler.nextFireDate(after: date(2026, 12, 21, 14, 31)),
            date(2026, 12, 21, 15, 0)
        )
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

    /// 允许完全访问模式（`meta.access == full_access`）：醒来回合放开写类工具，且不出审批卡。
    func testWakeTurnAllowsWriteToolInFullAccessMode() async throws {
        await wire()
        clock.set(date(2026, 12, 21, 13, 0))
        let user = try await appendUser("盯着 CI")
        clock.set(fixedNow)
        try await appendProspect(
            id: "p_fa", dueAt: "2026-12-21T14:30:00.000+08:00", originSeq: user.seq
        )
        _ = try await scheduleWake("p_fa", callSeq: 1)
        try Data("green\n".utf8).write(to: work.appending(path: "ci.txt"))
        let configEvent = try await writer.appendSystemConfig(
            key: "access", value: AccessConfig(mode: .fullAccess).json
        )
        try projector.apply(configEvent)
        model.setHandler { _, index in
            switch index {
            case 0:
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    toolCalls: [Self.toolCall("c_w", "write", .object([
                        "path": .string("auto.txt"), "content": .string("ok"),
                    ]))]
                )
            case 1:
                return ModelResponse(
                    text: "", finishReason: "tool_calls", toolCalls: [self.readCall("c_r")]
                )
            default:
                return ModelResponse(text: "写好了，CI 也绿了。")
            }
        }

        clock.set(date(2026, 12, 21, 14, 30))
        await scheduler.tick()

        XCTAssertEqual(
            try String(contentsOf: work.appending(path: "auto.txt"), encoding: .utf8), "ok",
            "完全访问模式下醒来回合写工具照常执行"
        )
        let results = try events().filter { $0.type == .toolResult }.map {
            ToolResultPayload(json: $0.payload)
        }
        XCTAssertEqual(results.map(\.tool), ["write", "read"])
        XCTAssertEqual(results[0].status, .ok, results[0].message ?? "")
        XCTAssertEqual(results[1].status, .ok)
        XCTAssertTrue(try events().filter { $0.type == .approval }.isEmpty, "完全访问不出审批卡")
        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        XCTAssertEqual(AssistantMessagePayload(json: assistants[0].payload).kind, "proactive")
    }

    /// 允许完全访问模式：wake_schedule 每日 5 次预算溢出也不出审批卡，直接按已批准受理并计入溢出。
    func testFullAccessWakeScheduleOverflowSkipsCard() async throws {
        clock.set(date(2026, 12, 21, 13, 0))
        let user = try await appendUser("盯着 CI")
        try await appendProspect(
            id: "p_wa", dueAt: "2026-12-21T14:30:00.000+08:00", originSeq: user.seq
        )
        clock.set(fixedNow)
        for _ in 0..<5 { _ = await meter.tryConsume("self_wake") }
        let usedBefore = await meter.used("self_wake")
        XCTAssertEqual(usedBefore, 5)
        let configEvent = try await writer.appendSystemConfig(
            key: "access", value: AccessConfig(mode: .fullAccess).json
        )
        try projector.apply(configEvent)

        let result = try await executor.execute(
            callID: "c_ws", tool: "wake_schedule",
            arguments: .object([
                "prospective_id": .string("p_wa"),
                "because": .string("再等等 CI"),
                "check": .string("看 CI 跑完没有"),
                "after": .string("10m"),
            ]),
            turn: "t_user"
        )
        XCTAssertEqual(result.status, .ok, result.message ?? "")
        XCTAssertNil(result.approvalID)
        let usedAfter = await meter.used("self_wake")
        XCTAssertEqual(usedAfter, 6, "溢出计入预算")
        XCTAssertTrue(try events().filter { $0.type == .approval }.isEmpty, "完全访问不出审批卡")
        XCTAssertEqual(try wakes().filter { $0.status == "armed" }.count, 1)
    }

    // MARK: - 醒来回合再次 wake_schedule（同一前瞻）：旧 wake done、前瞻保持 open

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
                    toolCalls: [Self.toolCall("c_resched", "wake_schedule", .object([
                        // 2026-12-31（B）：醒来回合省略 prospective_id，默认沿用本次承诺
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
        XCTAssertTrue(message.contains(
            "【你为什么醒】self_scheduled · 承诺 p_again · 账本 seq "), message
        )
        XCTAssertTrue(message.contains(
            "再次调用 wake_schedule 沿用本次承诺（prospective_id=p_again，省略也默认沿用）"), message
        )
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
        XCTAssertEqual(ticks.filter { $0.kind == .selfScheduled }.count, 1)
        XCTAssertEqual(ticks[0].decision, .expired)
        XCTAssertEqual(ticks[0].why, "gate.all_pass")
        XCTAssertEqual(ticks[0].ledgerSeq, assistants[0].seq)
        let used = await meter.used("proactive_speak")
        XCTAssertEqual(used, 1)
    }

    // MARK: - 门 2 用户优先：延后不出模型；让位解除后恢复；约好的定时事不被刚聊过挡住

    func testScheduledWakeIgnoresRecentChatButDefersWhileUserBusy() async throws {
        await wire()
        _ = try await appendUser("我先说一句")
        try await appendProspect(
            id: "p_chat", dueAt: "2026-12-21T14:30:00.000+08:00"
        )
        let wakeID = try await scheduleWake("p_chat", callSeq: 1)
        model.setHandler { _, _ in
            ModelResponse(text: "有结果了。")
        }

        // 14:20 刚聊过 + 用户正在输入 → 14:30 的醒被 user_busy 延后
        clock.set(date(2026, 12, 21, 14, 20))
        _ = try await appendUser("再聊一句")
        clock.set(date(2026, 12, 21, 14, 30))
        await scheduler.yieldToUser()
        await scheduler.tick()
        XCTAssertTrue(model.requests.isEmpty)
        XCTAssertEqual(try wakes()[0].status, "armed")
        let deferredTick = scheduler.ticks.read().last { $0.kind == .selfScheduled }
        XCTAssertEqual(deferredTick?.decision, .deferred)
        XCTAssertEqual(deferredTick?.why, "gate.user_busy")
        XCTAssertNil(try events().first {
            $0.type == .wake && WakePayload(json: $0.payload).op == "fire"
        })

        // 用户回合结束 → 同刻 tick 受理；此时距上次对话仅 10 分钟，自醒不受「刚聊过 1h」冷却阻塞
        await scheduler.endUserTurn()
        await scheduler.tick()
        let rows = try wakes()
        XCTAssertEqual(rows[0].id, wakeID)
        XCTAssertEqual(rows[0].status, "done")
        XCTAssertEqual(model.requests.count, 1)
        XCTAssertEqual(
            scheduler.ticks.read().last { $0.kind == .selfScheduled }?.decision, .acted
        )
        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        XCTAssertEqual(AssistantMessagePayload(json: assistants[0].payload).kind, "proactive")
    }

    /// 预算延后把唤醒 snooze 到次日时，过了 expire_at 仍要收口为 expired + 前瞻 expire，
    /// `nextFireDate` 也要把 expire_at 算成候选（否则旧实现会一直 armed 到 snooze 时刻）。
    func testDeferredWakeStillExpiresAtWindowEnd() async throws {
        await wire()
        clock.set(date(2026, 12, 21, 14, 0))
        _ = try await appendUser("半小时后提醒我")
        try await appendProspect(
            id: "p_late", title: "午后的自醒",
            dueAt: "2026-12-21T14:30:00.000+08:00",
            expireAt: "2026-12-21T14:45:00.000+08:00"
        )
        let wakeID = try await scheduleWake(
            "p_late", expireAt: "2026-12-21T14:45:00.000+08:00", callSeq: 1
        )
        model.setHandler { _, _ in
            throw ModelClientError.invalidResponse("过期不该调模型")
        }

        // 当日主动预算已用完（3 条 proactive）→ 14:30 的醒被延到次日 08:00
        for index in 0..<WakeLimits.proactiveSpeakDailyLimit {
            let message = try await writer.appendAssistantMessage(
                text: "主动 \(index)", ctxHash: "", usage: nil, turn: "t_budget",
                kind: "proactive"
            )
            try projector.apply(message)
        }
        clock.set(date(2026, 12, 21, 14, 30))
        await scheduler.tick()
        XCTAssertEqual(try wakes()[0].status, "armed", "预算延后先不动")
        XCTAssertEqual(
            scheduler.ticks.read().last { $0.kind == .selfScheduled }?.why, "gate.budget"
        )

        XCTAssertEqual(
            scheduler.nextFireDate(after: date(2026, 12, 21, 14, 40)),
            date(2026, 12, 21, 14, 45),
            "已到点但被 snooze 的 armed 唤醒要给出 expire_at 作为下一次 tick 时刻"
        )
        clock.set(date(2026, 12, 21, 14, 46))
        await scheduler.tick()
        let row = try XCTUnwrap(try wakes().first { $0.id == wakeID })
        XCTAssertEqual(row.status, "expired")
        XCTAssertEqual(row.result, "过期没追上")
        XCTAssertEqual(try prospectStatus("p_late"), "expired")
        XCTAssertEqual(
            scheduler.ticks.read().last { $0.kind == .selfScheduled }?.decision, .expired
        )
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
        XCTAssertEqual(ticks.filter { $0.kind == .prospectiveDue }.count, 1)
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
        XCTAssertEqual(
            scheduler.ticks.read().filter { $0.kind == .prospectiveDue }.count, 1
        )
    }

    // MARK: - 醒来回合超限 wake_schedule：出审批卡即停，不写半条

    func testWakeTurnSixthScheduleStopsAtApprovalCard() async throws {
        await wire()
        clock.set(date(2026, 12, 21, 13, 0))
        let user = try await appendUser("把这几件都盯着")
        clock.set(fixedNow)
        let due = "2026-12-21T16:00:00.000+08:00"
        for index in 1...(WakeLimits.selfWakeDailyLimit - 1) {
            try await appendProspect(id: "p_other\(index)", dueAt: due, originSeq: user.seq)
            _ = try await scheduleWake("p_other\(index)", after: "2h", callSeq: Int64(index))
        }
        try await appendProspect(
            id: "p_sixth", dueAt: "2026-12-21T14:30:00.000+08:00", originSeq: user.seq
        )
        _ = try await scheduleWake("p_sixth", after: "30m", callSeq: Int64(WakeLimits.selfWakeDailyLimit))
        let usedBefore = await meter.used("self_wake")
        XCTAssertEqual(usedBefore, WakeLimits.selfWakeDailyLimit)

        model.setHandler { _, _ in
            ModelResponse(
                text: "", finishReason: "tool_calls",
                toolCalls: [Self.toolCall("c_6", "wake_schedule", .object([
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
        XCTAssertEqual(approval.tool, "wake_schedule")
        XCTAssertEqual(approval.status, .requested)
        XCTAssertEqual(approval.preview.title, "第 \(WakeLimits.selfWakeDailyLimit + 1) 次自定唤醒")
        XCTAssertTrue(try assistantEvents().isEmpty, "出卡即停，不写半条回复")
        XCTAssertEqual(model.requests.count, 1)
        let myWake = try XCTUnwrap(try wakes().first { $0.prospectiveID == "p_sixth" })
        XCTAssertEqual(myWake.status, "done", "当前 fired 行收口")
        XCTAssertEqual(myWake.result, "等你批准下一次唤醒")
        let tick = try XCTUnwrap(scheduler.ticks.read().last { $0.kind == .selfScheduled })
        XCTAssertEqual(tick.decision, .acted)
        XCTAssertEqual(tick.why, "approval_pending")
        XCTAssertEqual(try prospectStatus("p_sixth"), "open")
        let usedAfter = await meter.used("self_wake")
        XCTAssertEqual(usedAfter, WakeLimits.selfWakeDailyLimit, "出卡不扣预算")
    }

    // MARK: - P4.6 辅助：判定器 / 夜间整理

    final class ScriptedJudge: WakeJudging, @unchecked Sendable {
        typealias ConnectorHandler = @Sendable (ConnectorEvent) async -> ConnectorVerdict?
        typealias HeartbeatHandler = @Sendable ([HeartbeatCandidate]) async -> HeartbeatVerdict?

        private let lock = NSLock()
        private var connectorHandler: ConnectorHandler
        private var heartbeatHandler: HeartbeatHandler
        private var connectorLog: [ConnectorEvent] = []
        private var heartbeatLog: [[HeartbeatCandidate]] = []

        init(
            connector: @escaping ConnectorHandler = { _ in nil },
            heartbeat: @escaping HeartbeatHandler = { _ in nil }
        ) {
            self.connectorHandler = connector
            self.heartbeatHandler = heartbeat
        }

        func setHeartbeat(_ handler: @escaping HeartbeatHandler) {
            lock.lock()
            heartbeatHandler = handler
            lock.unlock()
        }

        func judgeConnector(_ event: ConnectorEvent) async -> ConnectorVerdict? {
            lock.lock()
            connectorLog.append(event)
            let handler = connectorHandler
            lock.unlock()
            return await handler(event)
        }

        func judgeHeartbeat(_ candidates: [HeartbeatCandidate]) async -> HeartbeatVerdict? {
            lock.lock()
            heartbeatLog.append(candidates)
            let handler = heartbeatHandler
            lock.unlock()
            return await handler(candidates)
        }

        var connectorEvents: [ConnectorEvent] {
            lock.lock()
            defer { lock.unlock() }
            return connectorLog
        }

        var heartbeatCalls: [[HeartbeatCandidate]] {
            lock.lock()
            defer { lock.unlock() }
            return heartbeatLog
        }
    }

    final class FakeNightly: NightlyRunning, @unchecked Sendable {
        private let lock = NSLock()
        private var status: NightlyOrganizer.RunOutcome.Status
        private var count = 0

        init(status: NightlyOrganizer.RunOutcome.Status = .ok) {
            self.status = status
        }

        func setStatus(_ status: NightlyOrganizer.RunOutcome.Status) {
            lock.lock()
            self.status = status
            lock.unlock()
        }

        func runDueNightly(now: Date) async -> NightlyOrganizer.RunOutcome {
            lock.lock()
            count += 1
            let current = status
            lock.unlock()
            return NightlyOrganizer.RunOutcome(day: Timestamp.dayString(from: now, timeZone: .current), status: current, payload: nil)
        }

        var callCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }

    // MARK: - P4.6 24h 模拟：纯静默日 31 格 + 夜间 1 行、0 主动消息

    func testPureSilentDayWrites31SlotRowsAndNoProactiveMessages() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        let nightly = FakeNightly(status: .notDue)
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(nightly)
        model.setHandler { _, _ in
            throw ModelClientError.invalidResponse("silent day should not call model")
        }

        let start = date(2026, 12, 21, 8, 0)
        for step in 0...30 {
            clock.set(start.addingTimeInterval(TimeInterval(step) * 1800))
            await scheduler.tick()
        }
        clock.set(date(2026, 12, 21, 23, 30))
        await scheduler.tick()

        let ticks = scheduler.ticks.read()
        XCTAssertEqual(ticks.count, 32, "31 格 + 23:30 夜间 1 行")
        let morning = try XCTUnwrap(ticks.first { $0.kind == .dayRhythmMorning })
        XCTAssertEqual(morning.slot, "08:00")
        XCTAssertEqual(morning.decision, .silent)
        XCTAssertEqual(morning.why, "gate.empty_brief")
        let beats = ticks.filter { $0.kind == .heartbeat }
        XCTAssertEqual(beats.count, 30)
        XCTAssertEqual(beats.first?.slot, "08:30")
        XCTAssertEqual(beats.last?.slot, "23:00")
        XCTAssertTrue(beats.contains { $0.why == "backoff" }, "连续静默退避跳过模型")
        let nights = ticks.filter { $0.kind == .dayRhythmNight }
        XCTAssertEqual(nights.count, 1)
        XCTAssertEqual(nights[0].decision, .nightly)
        XCTAssertEqual(nights[0].why, "nightly.not_due")

        XCTAssertTrue(try assistantEvents().isEmpty)
        XCTAssertEqual(try projector.messages().count, 0)
        let proactive = await meter.used("proactive_speak")
        XCTAssertEqual(proactive, 0)
        XCTAssertEqual(model.requests.count, 0)
        XCTAssertEqual(judge.heartbeatCalls.count, 0, "空候选不调判定模型")
        XCTAssertEqual(nightly.callCount, 1)
        XCTAssertEqual(
            scheduler.nextFireDate(after: date(2026, 12, 21, 23, 31)),
            date(2026, 12, 22, 8, 0)
        )
    }

    // MARK: - P4.6 心跳：判定 no_matter / 退避 / 用户开口重置 / matter 醒来开口

    func testHeartbeatNoMatterBackoffThenMatterWakes() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        let nightly = FakeNightly(status: .notDue)
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(nightly)
        model.setHandler { _, _ in ModelResponse(text: "昨夜提案想请你点头。") }

        clock.set(date(2026, 12, 21, 9, 30))
        let growth = try await writer.appendGrowth(
            op: "propose", tool: "style_note", proposalID: "gp_1",
            args: .object(["trait": .string("t"), "note": .string("少用感叹号")]),
            source: .nightly
        )
        try projector.apply(growth)

        // 10:00 候选非空 → 判定 matter=false（错过格合并巡查），不调 chat 模型
        clock.set(date(2026, 12, 21, 10, 0))
        await scheduler.tick()
        let firstBeat = scheduler.ticks.read().last { $0.kind == .heartbeat }
        XCTAssertEqual(firstBeat?.why, "catchup_merged")
        XCTAssertEqual(judge.heartbeatCalls.count, 1)
        XCTAssertTrue(judge.heartbeatCalls[0].contains { $0.kind == "growth" })
        XCTAssertTrue(try assistantEvents().isEmpty)

        // 10:30 退避：跳过判定
        clock.set(date(2026, 12, 21, 10, 30))
        await scheduler.tick()
        XCTAssertEqual(scheduler.ticks.read().last { $0.kind == .heartbeat }?.why, "backoff")
        XCTAssertEqual(judge.heartbeatCalls.count, 1)

        // 用户开口重置退避 → 11:00 立刻判定，matter=true → 醒来开口
        await scheduler.noteUserActivity(now: date(2026, 12, 21, 10, 35))
        judge.setHeartbeat { _ in
            HeartbeatVerdict(
                matter: true,
                items: [HeartbeatItem(refSeq: growth.seq, why: "昨夜提案等你点头")]
            )
        }
        clock.set(date(2026, 12, 21, 11, 0))
        await scheduler.tick()

        XCTAssertEqual(judge.heartbeatCalls.count, 2)
        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        let assistant = AssistantMessagePayload(json: assistants[0].payload)
        XCTAssertEqual(assistant.kind, "proactive")
        XCTAssertEqual(assistant.text, "昨夜提案想请你点头。")
        let beatTick = scheduler.ticks.read().last { $0.kind == .heartbeat }
        XCTAssertEqual(beatTick?.slot, "11:00")
        XCTAssertEqual(beatTick?.decision, .acted)
        XCTAssertEqual(beatTick?.why, "gate.all_pass")
        XCTAssertEqual(beatTick?.ledgerSeq, assistants[0].seq)
        let used = await meter.used("proactive_speak")
        XCTAssertEqual(used, 1)
        let fire = try events().first {
            $0.type == .wake && WakePayload(json: $0.payload).op == "fire"
                && WakePayload(json: $0.payload).source == "heartbeat"
        }
        XCTAssertEqual(fire?.source, .heartbeat)
        let request = try XCTUnwrap(model.requests.first)
        XCTAssertTrue(request.messages.last?.content.contains("【你为什么醒】heartbeat") ?? false)
        XCTAssertTrue(request.messages.last?.content.contains("昨夜提案等你点头") ?? false)
    }

    // MARK: - P4.6 清晨简报：派生清单开口 brief，同日不再第二份

    func testMorningBriefDerivesItemsSpeaksBriefAndIsOncePerDay() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        let nightly = FakeNightly(status: .notDue)
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(nightly)
        clock.set(date(2026, 12, 21, 6, 0))
        let user = try await appendUser("今天提醒我交房租")
        try await appendProspect(
            id: "p_today", title: "交房租",
            dueAt: "2026-12-21T10:00:00.000+08:00",
            expireAt: "2026-12-21T23:00:00.000+08:00",
            originSeq: user.seq
        )
        model.setHandler { _, _ in ModelResponse(text: "早上好，今天 10 点要交房租。") }

        clock.set(date(2026, 12, 21, 8, 0))
        await scheduler.tick()

        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        let payload = AssistantMessagePayload(json: assistants[0].payload)
        XCTAssertEqual(payload.kind, "brief")
        XCTAssertEqual(payload.text, "早上好，今天 10 点要交房租。")
        let morningTick = try XCTUnwrap(scheduler.ticks.read().last { $0.kind == .dayRhythmMorning })
        XCTAssertEqual(morningTick.slot, "08:00")
        XCTAssertEqual(morningTick.decision, .acted)
        XCTAssertEqual(morningTick.why, "gate.all_pass")
        XCTAssertEqual(morningTick.ledgerSeq, assistants[0].seq)
        let usedProactive = await meter.used("proactive_speak")
        let usedBrief = await meter.used("morning_brief")
        XCTAssertEqual(usedProactive, 1)
        XCTAssertEqual(usedBrief, 1)
        let fire = try events().first {
            $0.type == .wake && WakePayload(json: $0.payload).op == "fire"
                && WakePayload(json: $0.payload).source == "day_rhythm_morning"
        }
        XCTAssertEqual(fire?.source, .rhythm)
        let request = try XCTUnwrap(model.requests.first)
        let dynamic = try XCTUnwrap(request.messages.last?.content)
        XCTAssertTrue(dynamic.contains("【你为什么醒】day_rhythm_morning"))
        XCTAssertTrue(dynamic.contains("今天到期：交房租"))

        // 同日 08:30 不再出清晨简报；心跳空候选不调判定
        clock.set(date(2026, 12, 21, 8, 30))
        await scheduler.tick()
        XCTAssertEqual(try assistantEvents().count, 1)
        XCTAssertEqual(
            scheduler.ticks.read().filter { $0.kind == .dayRhythmMorning }.count, 1
        )
        XCTAssertEqual(judge.heartbeatCalls.count, 0)
    }

    // MARK: - P4.6 预算：同日第 3 条后第 4 条被 gate.budget 延后且不反复刷侧账

    func testFourthProactiveDeferredByBudgetAndDoesNotSpam() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        let nightly = FakeNightly(status: .notDue)
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(nightly)
        clock.set(date(2026, 12, 21, 6, 0))
        _ = try await appendUser("四件事")
        let dueTimes = [(9, 0), (10, 5), (11, 10), (12, 15)]
        for (index, time) in dueTimes.enumerated() {
            try await appendProspect(
                id: "p_\(index + 1)", title: "事\(index + 1)",
                dueAt: String(format: "2026-12-21T%02d:%02d:00.000+08:00", time.0, time.1),
                expireAt: "2026-12-21T23:00:00.000+08:00"
            )
        }
        model.setHandler { _, _ in ModelResponse(text: "到点了。") }

        for time in dueTimes {
            clock.set(date(2026, 12, 21, time.0, time.1))
            await scheduler.tick()
        }
        XCTAssertEqual(try assistantEvents().count, 3)
        let proactive = await meter.used("proactive_speak")
        XCTAssertEqual(proactive, 3)
        let prospectTicks = scheduler.ticks.read().filter { $0.kind == .prospectiveDue }
        XCTAssertEqual(prospectTicks.map(\.decision), [.acted, .acted, .acted, .deferred])
        XCTAssertEqual(prospectTicks.last?.why, "gate.budget")
        let p4Row = try XCTUnwrap(projector.box.rows(
            "SELECT remind_count, status FROM prospects WHERE id = 'p_4';"
        ).first)
        XCTAssertEqual(p4Row[0].intValue, 0)
        XCTAssertEqual(p4Row[1].stringValue, "open")
        XCTAssertEqual(model.requests.count, 3)

        // 12:25 同刻再 tick：延后到次日 08:00，不重复写侧账 / 不重复调模型
        let tickCountBefore = scheduler.ticks.read().count
        clock.set(date(2026, 12, 21, 12, 25))
        await scheduler.tick()
        XCTAssertEqual(scheduler.ticks.read().count, tickCountBefore)
        XCTAssertEqual(model.requests.count, 3)
    }

    // MARK: - P4.6 静默时段只读 + 次日 08:00 最多 1 条 urgent

    func testQuietHoursOnlyChecksAndNextMorningDeliversAtMostOneUrgent() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        let nightly = FakeNightly(status: .notDue)
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(nightly)
        clock.set(date(2026, 12, 21, 23, 0))
        let user = try await appendUser("夜里也有两件到期")
        try await appendProspect(
            id: "p_n1", title: "夜间药",
            dueAt: "2026-12-21T23:35:00.000+08:00",
            expireAt: "2026-12-22T08:00:00.000+08:00",
            originSeq: user.seq
        )
        try await appendProspect(
            id: "p_n2", title: "夜间信",
            dueAt: "2026-12-21T23:40:00.000+08:00",
            expireAt: "2026-12-22T08:00:00.000+08:00",
            originSeq: user.seq
        )
        model.setHandler { _, index in
            if index == 0 { return ModelResponse(text: "夜里看过了，药还在。") }
            if index == 1 { return ModelResponse(text: "夜里又看过了，信还在。") }
            return ModelResponse(text: "早上好，夜里有一件到期：夜间药。")
        }

        clock.set(date(2026, 12, 21, 23, 35))
        await scheduler.tick()
        clock.set(date(2026, 12, 21, 23, 40))
        await scheduler.tick()

        XCTAssertTrue(try assistantEvents().isEmpty, "静默时段只读不开口")
        let quietTicks = scheduler.ticks.read().filter {
            $0.kind == .prospectiveDue && $0.why == "gate.quiet"
        }
        XCTAssertEqual(quietTicks.count, 2)
        let nightProactive = await meter.used("proactive_speak")
        XCTAssertEqual(nightProactive, 0)
        for id in ["p_n1", "p_n2"] {
            let row = try XCTUnwrap(projector.box.rows(
                "SELECT remind_count FROM prospects WHERE id = ?;", [.text(id)]
            ).first)
            XCTAssertEqual(row[0].intValue, 1)
        }

        // 次日 08:00 清晨简报：两条夜间到期只放 1 条 urgent
        clock.set(date(2026, 12, 22, 8, 0))
        await scheduler.tick()
        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        let payload = AssistantMessagePayload(json: assistants[0].payload)
        XCTAssertEqual(payload.kind, "brief")
        XCTAssertEqual(payload.text, "早上好，夜里有一件到期：夜间药。")
        let usedBrief = await meter.used("morning_brief")
        let usedUrgent = await meter.used("urgent_reminder")
        XCTAssertEqual(usedBrief, 1)
        XCTAssertEqual(usedUrgent, 1)
        let request = try XCTUnwrap(model.requests.last)
        let dynamic = try XCTUnwrap(request.messages.last?.content)
        XCTAssertTrue(dynamic.contains("夜间到期：夜间药"))
        XCTAssertFalse(dynamic.contains("夜间信"), "每天最多 1 条 urgent")
    }

    // MARK: - P4.6 合盖补账：跨 3 心跳 + 1 到期 + 1 过期自定

    func testLidClosedCatchUpMergesHeartbeatsHandlesDueAndExpiredOnce() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        let nightly = FakeNightly(status: .notDue)
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(nightly)
        clock.set(date(2026, 12, 21, 11, 0))
        let user = try await appendUser("交房租，还要自己看 CI")
        try await appendProspect(
            id: "p_due", title: "交房租",
            dueAt: "2026-12-21T13:00:00.000+08:00",
            expireAt: "2026-12-21T20:00:00.000+08:00",
            originSeq: user.seq
        )
        try await appendProspect(
            id: "p_self", title: "看 CI",
            dueAt: "2026-12-21T13:30:00.000+08:00",
            expireAt: "2026-12-21T14:00:00.000+08:00",
            originSeq: user.seq
        )
        _ = try await scheduleWake(
            "p_self", after: "150m", expireAt: "2026-12-21T14:00:00.000+08:00",
            onReady: "quiet", callSeq: 1
        )
        // 合盖前暖场：建立 11:00 心跳基线
        await scheduler.tick()
        let baseline = scheduler.ticks.read().count
        XCTAssertEqual(baseline, 1)

        model.setHandler { _, _ in ModelResponse(text: "交房租时间到了。") }
        clock.set(date(2026, 12, 21, 15, 10))
        await scheduler.tick()

        let ticksAfter = scheduler.ticks.read()
        XCTAssertEqual(ticksAfter.count, baseline + 3)
        let newTicks = Array(ticksAfter.dropFirst(baseline))
        XCTAssertEqual(newTicks.map(\.kind), [.prospectiveDue, .selfScheduled, .heartbeat])
        XCTAssertEqual(newTicks[0].decision, .acted)
        XCTAssertEqual(newTicks[0].slot, "13:00")
        XCTAssertEqual(newTicks[1].decision, .expired)
        XCTAssertEqual(newTicks[1].why, "expired")
        XCTAssertEqual(newTicks[2].why, "catchup_merged")
        XCTAssertEqual(newTicks[2].slot, "15:00")
        XCTAssertEqual(judge.heartbeatCalls.count, 0, "错过多格合并一次且空候选不调模型")

        let dueRow = try XCTUnwrap(projector.box.rows(
            "SELECT remind_count, status FROM prospects WHERE id = 'p_due';"
        ).first)
        XCTAssertEqual(dueRow[0].intValue, 1, "到期前瞻补 1 次")
        XCTAssertEqual(dueRow[1].stringValue, "open")

        let selfWake = try XCTUnwrap(try wakes().first { $0.prospectiveID == "p_self" })
        XCTAssertEqual(selfWake.status, "expired")
        XCTAssertEqual(try prospectStatus("p_self"), "expired")
        let all = try events()
        XCTAssertTrue(all.contains {
            $0.type == .wake && WakePayload(json: $0.payload).op == "expired"
                && WakePayload(json: $0.payload).id == selfWake.id
        })
        XCTAssertFalse(all.contains {
            $0.type == .wake && WakePayload(json: $0.payload).op == "fire"
                && WakePayload(json: $0.payload).prospectiveID == "p_self"
        })
        XCTAssertEqual(try assistantEvents().count, 1)
        XCTAssertEqual(model.requests.count, 1)

        // 再 tick 不重复补账
        clock.set(date(2026, 12, 21, 15, 11))
        await scheduler.tick()
        XCTAssertEqual(scheduler.ticks.read().count, baseline + 3)
        XCTAssertEqual(try assistantEvents().count, 1)
        XCTAssertEqual(model.requests.count, 1)
    }

    // MARK: - 夜间补跑：关了几天应用后回来

    func testMissedOlderNightIsBackfilledOnNextTick() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        let nightly = FakeNightly(status: .ok)
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(nightly)

        clock.set(date(2026, 12, 19, 10, 0))
        _ = try await appendUser("旧账")
        clock.set(date(2026, 12, 21, 14, 0))
        await scheduler.tick()
        XCTAssertEqual(nightly.callCount, 1, "关了几天：更早漏掉的业务日也要补跑夜间整理")
        XCTAssertEqual(scheduler.ticks.read().last { $0.kind == .dayRhythmNight }?.decision, .nightly)

        await scheduler.tick()
        XCTAssertEqual(nightly.callCount, 1, "同一夜间格不重复补")
    }

    // MARK: - P4.6 连接器注入：同 id 去重、不相关静默、判定失败静默、相关开口

    func testConnectorEventDedupeIrrelevantJudgeFailedAndRelevantSpeaks() async throws {
        await wire()
        let judge = ScriptedJudge { event in
            switch event.id {
            case "ev_rel":
                return ConnectorVerdict(relevant: true, why: "你关心的会")
            case "ev_bad":
                return nil
            default:
                return ConnectorVerdict(relevant: false, why: "无关")
            }
        } heartbeat: { _ in
            HeartbeatVerdict(matter: false)
        }
        let nightly = FakeNightly(status: .notDue)
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(nightly)
        clock.set(date(2026, 12, 21, 9, 30))
        let user = try await appendUser("明天下午三点开会")
        await scheduler.tick()

        let irr = ConnectorEvent(
            id: "ev_irr", kind: "calendar", title: "无关推送", summary: "促销",
            at: date(2026, 12, 21, 10, 10), evidenceSeqs: [user.seq]
        )
        let firstAdd = await scheduler.enqueueConnectorEvent(irr)
        let secondAdd = await scheduler.enqueueConnectorEvent(irr)
        XCTAssertTrue(firstAdd)
        XCTAssertFalse(secondAdd, "同 id 二次忽略")
        clock.set(date(2026, 12, 21, 10, 31))
        await scheduler.tick()
        let irrTick = scheduler.ticks.read().last { $0.kind == .connectorEvent }
        XCTAssertEqual(irrTick?.decision, .silent)
        XCTAssertEqual(irrTick?.why, "gate.not_relevant")
        XCTAssertTrue(try assistantEvents().isEmpty)

        let bad = ConnectorEvent(
            id: "ev_bad", kind: "mail", title: "坏判定", summary: "",
            at: date(2026, 12, 21, 10, 32), evidenceSeqs: [user.seq]
        )
        let badAdded = await scheduler.enqueueConnectorEvent(bad)
        XCTAssertTrue(badAdded)
        clock.set(date(2026, 12, 21, 10, 33))
        await scheduler.tick()
        XCTAssertEqual(
            scheduler.ticks.read().last { $0.kind == .connectorEvent }?.why,
            "gate.judge_failed"
        )
        XCTAssertTrue(try assistantEvents().isEmpty)

        let rel = ConnectorEvent(
            id: "ev_rel", kind: "calendar", title: "会议安排变了",
            summary: "明天下午三点的会改到四点",
            at: date(2026, 12, 21, 10, 34), evidenceSeqs: [user.seq]
        )
        let relAdded = await scheduler.enqueueConnectorEvent(rel)
        XCTAssertTrue(relAdded)
        model.setHandler { _, _ in ModelResponse(text: "你明天下午的会改到四点了。") }
        clock.set(date(2026, 12, 21, 10, 35))
        await scheduler.tick()

        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        let assistant = AssistantMessagePayload(json: assistants[0].payload)
        XCTAssertEqual(assistant.kind, "proactive")
        XCTAssertEqual(assistant.text, "你明天下午的会改到四点了。")
        let acted = scheduler.ticks.read().last { $0.kind == .connectorEvent }
        XCTAssertEqual(acted?.decision, .acted)
        XCTAssertEqual(acted?.why, "gate.all_pass")
        XCTAssertEqual(acted?.ledgerSeq, assistants[0].seq)
        let fire = try events().first {
            $0.type == .wake && WakePayload(json: $0.payload).op == "fire"
                && WakePayload(json: $0.payload).source == "connector_event"
        }
        XCTAssertEqual(fire?.source, .connector)
        let request = try XCTUnwrap(model.requests.first)
        let dynamic = try XCTUnwrap(request.messages.last?.content)
        XCTAssertTrue(dynamic.contains("【你为什么醒】connector_event"))
        XCTAssertTrue(dynamic.contains("会议安排变了"))
        let used = await meter.used("proactive_speak")
        XCTAssertEqual(used, 1)
        XCTAssertEqual(judge.connectorEvents.map(\.id), ["ev_irr", "ev_bad", "ev_rel"])
    }

    // MARK: - P5.6 周记投递（周一 08:00，不调模型）

    /// 上周四造业务事件（user + growth apply）→ 本周一（2026-12-21）可生成周记。
    private func seedLastWeekActivity() async throws -> [LedgerEvent] {
        clock.set(date(2026, 12, 17, 10, 0))
        let user = try await appendUser("上周聊了重启计划")
        let growth = try await writer.append(
            type: .growth, source: .nightly, turn: nil, originSeq: nil,
            payload: GrowthPayload(
                op: "apply", tool: "style_note", proposalID: "gp_1",
                args: .object(["note": .string("先给结论再说理由")]),
                evidence: [user.seq]
            ).json
        )
        try projector.apply(growth)
        clock.set(date(2026, 12, 21, 7, 0))
        return [user, growth]
    }

    private func weeklyMessages() throws -> [LedgerEvent] {
        try assistantEvents().filter {
            AssistantMessagePayload(json: $0.payload).kind == "weekly"
        }
    }

    func testWeeklyDeliveredOnMondayMorningOnceAndDoesNotCallModel() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(FakeNightly(status: .notDue))
        _ = try await seedLastWeekActivity()

        clock.set(date(2026, 12, 21, 8, 0))
        await scheduler.tick()

        let weekly = try weeklyMessages()
        XCTAssertEqual(weekly.count, 1)
        let payload = AssistantMessagePayload(json: weekly[0].payload)
        XCTAssertEqual(payload.ctxHash, "")
        XCTAssertTrue(payload.text.contains("上周：聊了 1 轮"), "正文：\(payload.text)")
        XCTAssertTrue(payload.text.contains("这周我学到的事：先给结论再说理由"), "正文：\(payload.text)")
        let evidence = payload.grounding["evidence_seqs"]?.arrayValue?.compactMap(\.intValue) ?? []
        XCTAssertFalse(evidence.isEmpty, "grounding.evidence_seqs 非空")
        XCTAssertEqual(payload.grounding["recall_seqs"]?.arrayValue?.count, 0)
        let allSeqs = Set(try events().map(\.seq))
        XCTAssertTrue(evidence.allSatisfy { allSeqs.contains($0) }, "evidence 全在账本")

        let morningTicks = scheduler.ticks.read().filter { $0.kind == .dayRhythmMorning }
        XCTAssertEqual(morningTicks.count, 1, "侧账只记一条（不双写 gate.empty_brief）")
        XCTAssertEqual(morningTicks[0].slot, "08:00")
        XCTAssertEqual(morningTicks[0].decision, .acted)
        XCTAssertEqual(morningTicks[0].why, "weekly.sent")
        XCTAssertEqual(morningTicks[0].ledgerSeq, weekly[0].seq)
        XCTAssertFalse(morningTicks.contains { $0.why == "gate.empty_brief" })
        let usedProactive = await meter.used("proactive_speak")
        XCTAssertEqual(usedProactive, 1)
        let usedBrief = await meter.used("morning_brief")
        XCTAssertEqual(usedBrief, 0)
        XCTAssertTrue(model.requests.isEmpty, "周记不调模型")

        // 同日 08:30 / 09:00 心跳：幂等，不重发
        clock.set(date(2026, 12, 21, 8, 30))
        await scheduler.tick()
        clock.set(date(2026, 12, 21, 9, 0))
        await scheduler.tick()
        XCTAssertEqual(try weeklyMessages().count, 1)
        XCTAssertEqual(scheduler.ticks.read().filter { $0.why == "weekly.sent" }.count, 1)
    }

    func testWeeklyDisabledByConfigOrEmptyWeekOrNonMonday() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(FakeNightly(status: .notDue))

        // 空周：上周无业务事件 → 不发
        clock.set(date(2026, 12, 21, 8, 0))
        await scheduler.tick()
        XCTAssertTrue(try weeklyMessages().isEmpty, "空周不发")

        // 配置关闭：weekly:false → 不发
        _ = try await LookbackConfig.save(
            LookbackConfig(weekly: false), via: writer, projector: projector
        )
        _ = try await seedLastWeekActivity()
        clock.set(date(2026, 12, 21, 8, 0))
        await scheduler.tick()
        XCTAssertTrue(try weeklyMessages().isEmpty, "关闭后不发")
    }

    func testWeeklyNonMondayDoesNotSendAndTuesdayDoesNotCatchUp() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(FakeNightly(status: .notDue))
        _ = try await seedLastWeekActivity()

        // 周二 08:00：不补
        clock.set(date(2026, 12, 22, 8, 0))
        await scheduler.tick()
        XCTAssertTrue(try weeklyMessages().isEmpty, "周二不补")

        // 周三 08:00（上周仍有事件）：非周一不发
        clock.set(date(2026, 12, 23, 8, 0))
        await scheduler.tick()
        XCTAssertTrue(try weeklyMessages().isEmpty, "非周一不发")
    }

    func testWeeklyDeferredByRecentChatRetriesAtNextSlot() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(FakeNightly(status: .notDue))
        _ = try await seedLastWeekActivity()

        clock.set(date(2026, 12, 21, 7, 30))
        _ = try await appendUser("早起聊两句")
        clock.set(date(2026, 12, 21, 8, 0))
        await scheduler.tick()

        XCTAssertTrue(try weeklyMessages().isEmpty, "07:30 刚聊过 → 08:00 延后")
        let deferred = try XCTUnwrap(scheduler.ticks.read().last { $0.kind == .dayRhythmMorning })
        XCTAssertEqual(deferred.decision, .deferred)
        XCTAssertEqual(deferred.why, "gate.recent_chat")

        // 09:00 心跳格再试 → 发出
        clock.set(date(2026, 12, 21, 9, 0))
        await scheduler.tick()
        let weekly = try weeklyMessages()
        XCTAssertEqual(weekly.count, 1)
        let acted = try XCTUnwrap(scheduler.ticks.read().last { $0.kind == .dayRhythmMorning })
        XCTAssertEqual(acted.slot, "09:00")
        XCTAssertEqual(acted.decision, .acted)
        XCTAssertEqual(acted.why, "weekly.sent")
        XCTAssertEqual(acted.ledgerSeq, weekly[0].seq)
        XCTAssertTrue(model.requests.isEmpty)
    }

    func testWeeklyStillSentAfterMorningBriefExemptsBriefCooldown() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(FakeNightly(status: .notDue))
        _ = try await seedLastWeekActivity()
        clock.set(date(2026, 12, 21, 7, 0))
        try await appendProspect(
            id: "p_today", title: "交房租",
            dueAt: "2026-12-21T10:00:00.000+08:00",
            expireAt: "2026-12-21T23:00:00.000+08:00"
        )
        model.setHandler { _, _ in ModelResponse(text: "早上好，今天 10 点要交房租。") }

        clock.set(date(2026, 12, 21, 8, 0))
        await scheduler.tick()

        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 2, "08:00 brief + 周记同一次醒来发出")
        let kinds = assistants.map { AssistantMessagePayload(json: $0.payload).kind }
        XCTAssertEqual(kinds, ["brief", "weekly"])
        XCTAssertEqual(try weeklyMessages().count, 1)
        XCTAssertEqual(model.requests.count, 1, "只有 brief 调模型")
        let usedProactive = await meter.used("proactive_speak")
        XCTAssertEqual(usedProactive, 2)
        let usedBrief = await meter.used("morning_brief")
        XCTAssertEqual(usedBrief, 1)
        let morningTicks = scheduler.ticks.read().filter { $0.kind == .dayRhythmMorning }
        XCTAssertEqual(morningTicks.map(\.decision), [.acted, .acted])
        XCTAssertEqual(morningTicks.map(\.why), ["gate.all_pass", "weekly.sent"])
    }

    func testWeeklyDeferredByBudgetExpiresAfterMonday23() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(FakeNightly(status: .notDue))
        _ = try await seedLastWeekActivity()
        // 当日已用满 3 条主动开口预算
        for (index, minute) in [0, 5, 10].enumerated() {
            clock.set(date(2026, 12, 21, 6, minute))
            let message = try await writer.appendAssistantMessage(
                text: "今日主动 \(index + 1)", ctxHash: "", usage: nil,
                turn: "t_budget", kind: "proactive"
            )
            try projector.apply(message)
        }

        clock.set(date(2026, 12, 21, 8, 0))
        await scheduler.tick()
        XCTAssertTrue(try weeklyMessages().isEmpty, "预算已满 → 延后")
        let deferred = try XCTUnwrap(scheduler.ticks.read().last { $0.kind == .dayRhythmMorning })
        XCTAssertEqual(deferred.decision, .deferred)
        XCTAssertEqual(deferred.why, "gate.budget")

        // 过 23:00 过期；周二 08:00 不补（即使预算重置）
        clock.set(date(2026, 12, 21, 23, 5))
        await scheduler.tick()
        clock.set(date(2026, 12, 22, 8, 0))
        await scheduler.tick()
        XCTAssertTrue(try weeklyMessages().isEmpty, "周一 23:00 后过期、周二不补")
        XCTAssertEqual(try assistantEvents().count, 3)
    }

    func testWeeklyGateThreeRejectsEvidenceNotInLedger() async throws {
        await wire()
        let bogus = WeeklyReport(
            weekStart: "2026-12-14", weekEnd: "2026-12-21",
            turns: 1, actions: 0, proactive: 0, mistakes: 0, fixed: 0, promisesDone: 0,
            learned: nil, evidenceSeqs: [999_999], text: "上周：聊了 1 轮，做了 0 件，主动开口 0 次。"
        )
        let outcome = await scheduler.deliverWeekly(
            bogus, now: date(2026, 12, 21, 8, 0), started: clock.now(), slot: "08:00",
            lastChatAt: nil
        )
        XCTAssertEqual(outcome, .silent("gate.no_source"))
        XCTAssertTrue(try assistantEvents().isEmpty, "门 3 不过不写消息")
        let tick = try XCTUnwrap(scheduler.ticks.read().last { $0.kind == .dayRhythmMorning })
        XCTAssertEqual(tick.decision, .silent)
        XCTAssertEqual(tick.why, "gate.no_source")
    }

    // MARK: - P6.5 清晨挂漂移探针 / 偏好从 onboarding 生效

    func testMorningTickTriggersDriftProbesOnce() async throws {
        await wire()
        let spy = SpyDriftProbes()
        await scheduler.attachDriftProbes(spy)
        await scheduler.attachJudge(ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) }))
        await scheduler.attachNightly(FakeNightly(status: .notDue))

        clock.set(date(2026, 12, 21, 8, 0))
        await scheduler.tick()
        XCTAssertEqual(spy.calls.count, 1)
        XCTAssertEqual(spy.calls[0].now, date(2026, 12, 21, 8, 0))
        XCTAssertFalse(spy.calls[0].force)

        // 同日上午继续 tick：清晨只处理一次，不再重复调探针
        clock.set(date(2026, 12, 21, 8, 30))
        await scheduler.tick()
        clock.set(date(2026, 12, 21, 9, 0))
        await scheduler.tick()
        XCTAssertEqual(spy.calls.count, 1)
    }

    func testMorningTickWithoutDriftProbesStillWorks() async throws {
        await wire()
        await scheduler.attachJudge(ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) }))
        await scheduler.attachNightly(FakeNightly(status: .notDue))
        clock.set(date(2026, 12, 21, 8, 0))
        await scheduler.tick()
        XCTAssertTrue(try assistantEvents().isEmpty, "空清晨不写消息")
        XCTAssertTrue(scheduler.ticks.read().contains { $0.kind == .dayRhythmMorning })
    }

    func testOnboardingQuietWindowDefersAndAllowsAtCustomEnd() async throws {
        await wire()
        await scheduler.attachJudge(ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) }))
        await scheduler.attachNightly(FakeNightly(status: .notDue))
        let onboarding = try await writer.appendOnboarding(
            OnboardingAnswers(
                quietStart: "22:00", quietEnd: "07:00",
                skipped: ["name", "focus", "avoid", "ritual", "proactive"]
            )
        )
        try projector.apply(onboarding)
        clock.set(date(2026, 12, 21, 22, 30))
        let user = try await appendUser("夜里十点半提醒我")
        try await appendProspect(
            id: "p_night", title: "夜里看信",
            dueAt: "2026-12-21T22:45:00.000+08:00",
            expireAt: "2026-12-22T07:30:00.000+08:00",
            originSeq: user.seq
        )
        try await appendProspect(
            id: "p_early", title: "七点提醒",
            dueAt: "2026-12-22T07:00:00.000+08:00",
            expireAt: "2026-12-22T08:00:00.000+08:00",
            originSeq: user.seq
        )
        model.setHandler { _, _ in ModelResponse(text: "到点了，看看这封信。") }

        clock.set(date(2026, 12, 21, 22, 45))
        await scheduler.tick()
        XCTAssertTrue(try assistantEvents().isEmpty, "自定义静默 22:00–07:00 内不开口")
        XCTAssertTrue(scheduler.ticks.read().contains {
            $0.kind == .prospectiveDue && $0.why == "gate.quiet"
        })

        clock.set(date(2026, 12, 22, 6, 30))
        await scheduler.tick()
        XCTAssertTrue(try assistantEvents().isEmpty, "06:30 仍在静默")

        clock.set(date(2026, 12, 22, 7, 0))
        await scheduler.tick()
        let messages = try assistantEvents()
        XCTAssertEqual(messages.count, 1, "07:00 自定义静默结束即可开口（默认档仍静默）")
        XCTAssertEqual(AssistantMessagePayload(json: messages[0].payload).kind, "proactive")
    }

    func testOnboardingActiveProactiveLimitAllowsFourthMessage() async throws {
        await wire()
        await scheduler.attachJudge(ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) }))
        await scheduler.attachNightly(FakeNightly(status: .notDue))
        let onboarding = try await writer.appendOnboarding(
            OnboardingAnswers(
                proactive: .active,
                skipped: ["name", "focus", "avoid", "ritual", "quiet_start", "quiet_end"]
            )
        )
        try projector.apply(onboarding)
        clock.set(date(2026, 12, 21, 6, 0))
        _ = try await appendUser("今天四件事")
        for (index, time) in [(9, 0), (10, 5), (11, 10), (12, 15)].enumerated() {
            try await appendProspect(
                id: "p_\(index + 1)", title: "事\(index + 1)",
                dueAt: String(format: "2026-12-21T%02d:%02d:00.000+08:00", time.0, time.1),
                expireAt: "2026-12-21T23:00:00.000+08:00"
            )
        }
        model.setHandler { _, _ in ModelResponse(text: "到点了。") }

        for time in [(9, 0), (10, 5), (11, 10), (12, 15)] {
            clock.set(date(2026, 12, 21, time.0, time.1))
            await scheduler.tick()
        }
        XCTAssertEqual(try assistantEvents().count, 4, "积极档 5 次/天，第 4 条仍可开口")
        let proactive = await meter.used("proactive_speak")
        XCTAssertEqual(proactive, 4)
        XCTAssertFalse(scheduler.ticks.read().contains { $0.why == "gate.budget" })
    }

    func testOnboardingQuietProactiveLimitDefersSecondMessage() async throws {
        await wire()
        await scheduler.attachJudge(ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) }))
        await scheduler.attachNightly(FakeNightly(status: .notDue))
        let onboarding = try await writer.appendOnboarding(
            OnboardingAnswers(
                proactive: .quiet,
                skipped: ["name", "focus", "avoid", "ritual", "quiet_start", "quiet_end"]
            )
        )
        try projector.apply(onboarding)
        clock.set(date(2026, 12, 21, 6, 0))
        _ = try await appendUser("今天两件事")
        for (index, time) in [(9, 0), (10, 5)].enumerated() {
            try await appendProspect(
                id: "p_q\(index + 1)", title: "事\(index + 1)",
                dueAt: String(format: "2026-12-21T%02d:%02d:00.000+08:00", time.0, time.1),
                expireAt: "2026-12-21T23:00:00.000+08:00"
            )
        }
        model.setHandler { _, _ in ModelResponse(text: "到点了。") }

        for time in [(9, 0), (10, 5)] {
            clock.set(date(2026, 12, 21, time.0, time.1))
            await scheduler.tick()
        }
        XCTAssertEqual(try assistantEvents().count, 1, "安静档 1 次/天，第 2 条被预算延后")
        let deferred = try XCTUnwrap(
            scheduler.ticks.read().last { $0.kind == .prospectiveDue }
        )
        XCTAssertEqual(deferred.decision, .deferred)
        XCTAssertEqual(deferred.why, "gate.budget")
    }

    // MARK: - P11.2 自记自唤醒：10–11–12 硬验收

    func testSelfNoteTenElevenTwelveWakesAndCancelByWakeManage() async throws {
        await wire()
        clock.set(date(2026, 12, 21, 9, 0))
        let user = try await appendUser("昨晚聊的那个方案你觉得咋样")
        let created = try await executor.execute(
            callID: "call_sn", tool: "self_note",
            arguments: .object([
                "action": .string("add"),
                "kind": .string("say"),
                "text": .string("想问他昨晚说的方案后来咋样了"),
            ]),
            turn: "t_user"
        )
        XCTAssertEqual(created.status, .ok, created.message ?? "")
        let noteID = try XCTUnwrap(try projector.selfNotes().last?.id)
        let createdNote = try XCTUnwrap(try projector.selfNote(id: noteID))
        XCTAssertEqual(createdNote.sourceSeqs, [user.seq], "缺省由头 = 本轮用户消息 seq")

        let w1 = try await scheduleSelfNoteWake(noteID, at: "10:00", callSeq: 1)
        let w2 = try await scheduleSelfNoteWake(noteID, at: "11:00", callSeq: 2)
        let w3 = try await scheduleSelfNoteWake(noteID, at: "12:00", callSeq: 3)
        let armed = try projector.armedWakes()
        XCTAssertEqual(armed.map(\.id), [w1, w2, w3])
        XCTAssertTrue(armed.allSatisfy { $0.ownerKind == "self_note" && $0.selfNoteID == noteID })
        let usedBefore = await meter.used("self_wake")
        XCTAssertEqual(usedBefore, 3)

        model.setHandler { _, index in
            if index == 0 {
                return ModelResponse(
                    text: "", finishReason: "tool_calls",
                    usage: TokenUsage(prompt: 10, completion: 5),
                    toolCalls: [
                        Self.toolCall("c_m1", "wake_manage", .object([
                            "action": .string("cancel"), "wake_id": .string(w2),
                        ])),
                        Self.toolCall("c_m2", "wake_manage", .object([
                            "action": .string("cancel"), "wake_id": .string(w3),
                        ])),
                    ]
                )
            }
            return ModelResponse(
                text: "就说一句：昨晚那个方案我觉得靠谱。",
                usage: TokenUsage(prompt: 12, completion: 6)
            )
        }

        clock.set(date(2026, 12, 21, 10, 0))
        await scheduler.tick()

        let firstDynamic = try XCTUnwrap(model.requests.first?.messages.last?.content)
        XCTAssertTrue(firstDynamic.contains("【你为什么醒】self_scheduled · 自记 \(noteID) [say] · 账本 seq "))
        XCTAssertTrue(firstDynamic.contains("【来自你的自记】想问他昨晚说的方案后来咋样了（由头 seq \(user.seq)）"))
        XCTAssertTrue(firstDynamic.contains("【今日额度】自唤醒 3 / 10 · 随口说 0 / 4 · 自记新记 1 / 12"))
        XCTAssertTrue(firstDynamic.contains("【接下来已约的自唤醒】（用 wake_manage 可改/可取消）"))
        XCTAssertTrue(firstDynamic.contains(
            "- \(w2)  11:00 自记 \(noteID)「想问他昨晚说的方案后来咋样了」· 因为想问他昨晚说的方案"
        ), firstDynamic)
        XCTAssertTrue(firstDynamic.contains("- \(w3)  12:00 自记 \(noteID)"), firstDynamic)

        let all = try events()
        let cancels = all.filter { $0.type == .wake && WakePayload(json: $0.payload).op == "cancel" }
        XCTAssertEqual(cancels.count, 2)
        for cancel in cancels {
            let payload = WakePayload(json: cancel.payload)
            XCTAssertEqual(payload.reason, "self_pruned")
            XCTAssertEqual(payload.source, "wake_manage")
            XCTAssertEqual(payload.ownerKind, "self_note")
            XCTAssertEqual(payload.selfNoteID, noteID)
        }
        let rows = try wakes()
        XCTAssertEqual(rows.map(\.status), ["done", "cancelled", "cancelled"])
        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        XCTAssertEqual(AssistantMessagePayload(json: assistants[0].payload).kind, "share")
        let note = try XCTUnwrap(try projector.selfNote(id: noteID))
        XCTAssertEqual(note.status, "closed")
        XCTAssertEqual(note.closeReason, "spoken")
        let usedAfter = await meter.used("self_wake")
        XCTAssertEqual(usedAfter, 3, "取消不退已消耗次数")

        // 11:00 / 12:00 不再触发、不写 assistant_message
        for hour in [11, 12] {
            clock.set(date(2026, 12, 21, hour, 0))
            await scheduler.tick()
        }
        XCTAssertEqual(try assistantEvents().count, 1)
        XCTAssertEqual(
            try events().filter { $0.type == .wake && WakePayload(json: $0.payload).op == "fire" }.count, 1
        )
    }

    func testSelfNoteQuietKeepsOpenAndSpeakClosesWithAutoCancel() async throws {
        await wire()
        clock.set(date(2026, 12, 21, 9, 0))
        let user = try await appendUser("你帮我留意下那个方案")
        try await appendSelfNote(id: "sn_q", sourceSeqs: [user.seq])
        let w1 = try await scheduleSelfNoteWake("sn_q", at: "10:00", onReady: "quiet", callSeq: 1)
        let w2 = try await scheduleSelfNoteWake("sn_q", at: "11:00", callSeq: 2)
        let w3 = try await scheduleSelfNoteWake("sn_q", at: "12:00", callSeq: 3)

        model.setHandler { _, _ in
            ModelResponse(text: "查了一下，没啥要说的。", usage: TokenUsage(prompt: 10, completion: 5))
        }
        clock.set(date(2026, 12, 21, 10, 0))
        await scheduler.tick()

        XCTAssertTrue(try assistantEvents().isEmpty, "on_ready quiet 只读检查不开口")
        var note = try XCTUnwrap(try projector.selfNote(id: "sn_q"))
        XCTAssertEqual(note.status, "open", "quiet 后自记保持 open")
        var rows = try wakes()
        XCTAssertEqual(rows.first { $0.id == w1 }?.status, "done")
        XCTAssertEqual(rows.first { $0.id == w2 }?.status, "armed")
        XCTAssertEqual(rows.first { $0.id == w3 }?.status, "armed")
        let quietResult = try XCTUnwrap(try events().last {
            $0.type == .wake && WakePayload(json: $0.payload).op == "result"
                && WakePayload(json: $0.payload).id == w1
        })
        XCTAssertEqual(WakePayload(json: quietResult.payload).result, "查了一下，没啥要说的。")

        model.setHandler { _, _ in
            ModelResponse(text: "昨晚那个方案挺好，你可以再问问。", usage: TokenUsage(prompt: 10, completion: 5))
        }
        clock.set(date(2026, 12, 21, 11, 0))
        await scheduler.tick()

        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        note = try XCTUnwrap(try projector.selfNote(id: "sn_q"))
        XCTAssertEqual(note.status, "closed")
        XCTAssertEqual(note.closeReason, "spoken")
        rows = try wakes()
        XCTAssertEqual(rows.first { $0.id == w2 }?.status, "done")
        XCTAssertEqual(rows.first { $0.id == w3 }?.status, "cancelled")
        let autoCancel = try XCTUnwrap(try events().last {
            $0.type == .wake && WakePayload(json: $0.payload).op == "cancel"
                && WakePayload(json: $0.payload).id == w3
        })
        XCTAssertEqual(WakePayload(json: autoCancel.payload).reason, "self_note_spoken")
    }

    func testSelfNoteWakeCancelsWhenClosedOrExpired() async throws {
        await wire()
        clock.set(date(2026, 12, 21, 9, 0))
        let user = try await appendUser("先记着")
        try await appendSelfNote(id: "sn_closed", sourceSeqs: [user.seq])
        let w1 = try await scheduleSelfNoteWake("sn_closed", at: "10:00", callSeq: 1)
        let closeEvent = try await writer.appendSelfNote(
            op: "close", id: "sn_closed", reason: "dropped", source: .assistant, turn: "t_user"
        )
        try projector.apply(closeEvent)

        try await appendSelfNote(
            id: "sn_exp", sourceSeqs: [user.seq],
            expireAt: "2026-12-21T10:05:00.000+08:00"
        )
        let w2 = try await scheduleSelfNoteWake("sn_exp", at: "10:10", callSeq: 2)

        clock.set(date(2026, 12, 21, 10, 0))
        await scheduler.tick()
        clock.set(date(2026, 12, 21, 10, 10))
        await scheduler.tick()

        let rows = try wakes()
        XCTAssertEqual(rows.first { $0.id == w1 }?.status, "cancelled")
        XCTAssertEqual(rows.first { $0.id == w2 }?.status, "cancelled")
        let cancels = try events().filter { $0.type == .wake && WakePayload(json: $0.payload).op == "cancel" }
        XCTAssertEqual(WakePayload(json: cancels[0].payload).reason, "self_note_closed")
        XCTAssertEqual(WakePayload(json: cancels[1].payload).reason, "self_note_expired")
        XCTAssertEqual(
            try events().filter { $0.type == .wake && WakePayload(json: $0.payload).op == "fire" }.count, 0,
            "自记不合法 / 过期时不触发醒来回合"
        )
        XCTAssertTrue(try assistantEvents().isEmpty)
        let closedNote = try XCTUnwrap(try projector.selfNote(id: "sn_closed"))
        XCTAssertEqual(closedNote.status, "closed")
        let expiredNote = try XCTUnwrap(try projector.selfNote(id: "sn_exp"))
        XCTAssertEqual(expiredNote.status, "open", "过期不改表状态（读模型判失效）")
        let tickReasons = scheduler.ticks.read().filter { $0.kind == .selfScheduled }.compactMap(\.why)
        XCTAssertTrue(tickReasons.contains("self_note_closed"))
        XCTAssertTrue(tickReasons.contains("self_note_expired"))
    }

    // MARK: - P11.3 随口说（share）：kind / 独立额度 / 心跳捞未排期自记

    func testSelfNoteSpeechIsShareKindWithOwnBudgetAndIndependentProactive() async throws {
        await wire()
        clock.set(date(2026, 12, 21, 9, 0))
        let user = try await appendUser("昨晚聊的那个方案挺好")
        let shareLimit = WakeLimits.shareDailyLimit(forProactiveLimit: 3)
        XCTAssertEqual(shareLimit, 4, "缺省适度档 share 4 次/天")
        let ids = ["sn_a", "sn_b", "sn_c", "sn_d", "sn_e"]
        let times = ["10:00", "10:30", "11:00", "11:30", "12:00"]
        for (index, id) in ids.enumerated() {
            try await appendSelfNote(
                id: id, text: "想跟他说第 \(index + 1) 件小事", sourceSeqs: [user.seq],
                expireAt: "2026-12-21T20:00:00.000+08:00"
            )
            _ = try await scheduleSelfNoteWake(id, at: times[index], callSeq: Int64(index + 1))
        }
        model.setHandler { _, _ in
            ModelResponse(text: "随口一句：昨晚那个方案挺好。", usage: TokenUsage(prompt: 10, completion: 5))
        }

        // 前 shareLimit 条 share：kind = share，evidence 含自记由头，计 share 不计事务开口
        for index in 0..<shareLimit {
            let parts = times[index].split(separator: ":").map { Int($0)! }
            clock.set(date(2026, 12, 21, parts[0], parts[1]))
            await scheduler.tick()
            let assistants = try assistantEvents()
            XCTAssertEqual(assistants.count, index + 1)
            let payload = AssistantMessagePayload(json: assistants[index].payload)
            XCTAssertEqual(payload.kind, "share")
            if index == 0 {
                XCTAssertTrue(
                    payload.grounding["evidence_seqs"]?.arrayValue?.contains(.int(user.seq)) ?? false,
                    "share 的 evidence 来自自记 source_seqs"
                )
                XCTAssertEqual(try projector.selfNote(id: "sn_a")?.status, "closed")
            }
            let shareUsed = await meter.used("share")
            XCTAssertEqual(shareUsed, index + 1)
            if index == 1, let dyn = model.requests.last?.messages.last?.content {
                XCTAssertTrue(dyn.contains("【今日额度】自唤醒 5 / 10 · 随口说 1 / 4 · 自记新记 5 / 12"), dyn)
            }
            let proactiveUsed = await meter.used("proactive_speak")
            XCTAssertEqual(proactiveUsed, 0, "share 不占事务开口计数")
        }

        // 第 shareLimit + 1 条：share 额度用完 → 门 2 延后（不写消息、自记保持 open）
        clock.set(date(2026, 12, 21, 12, 0))
        await scheduler.tick()
        XCTAssertEqual(try assistantEvents().count, shareLimit, "share 超限被门 2 延后")
        let deferred = try XCTUnwrap(scheduler.ticks.read().last {
            $0.kind == .selfScheduled && $0.wakeID != nil && $0.decision == .deferred
        })
        XCTAssertEqual(deferred.why, "gate.budget")
        XCTAssertEqual(try projector.selfNote(id: "sn_e")?.status, "open")

        // share 用完不挡事务开口：13:00 到期承诺照常 proactive
        try await appendProspect(
            id: "p_due", title: "交房租",
            dueAt: "2026-12-21T13:00:00.000+08:00",
            expireAt: "2026-12-21T23:00:00.000+08:00",
            originSeq: user.seq
        )
        clock.set(date(2026, 12, 21, 13, 0))
        await scheduler.tick()
        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, shareLimit + 1, "share 满不挡事务开口")
        XCTAssertEqual(
            assistants.filter { AssistantMessagePayload(json: $0.payload).kind == "proactive" }.count, 1
        )
    }

    func testMorningBriefWeeklyWorkDoNotConsumeProactiveBudget() async throws {
        await wire()
        await scheduler.attachJudge(ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) }))
        await scheduler.attachNightly(FakeNightly(status: .notDue))
        let onboarding = try await writer.appendOnboarding(
            OnboardingAnswers(
                proactive: .quiet,
                skipped: ["name", "focus", "avoid", "ritual", "quiet_start", "quiet_end"]
            )
        )
        try projector.apply(onboarding)
        clock.set(date(2026, 12, 21, 6, 0))
        let user = try await appendUser("今天提醒我交房租")
        try await appendProspect(
            id: "p_today", title: "交房租",
            dueAt: "2026-12-21T10:00:00.000+08:00",
            expireAt: "2026-12-21T23:00:00.000+08:00",
            originSeq: user.seq
        )
        model.setHandler { _, _ in ModelResponse(text: "到点了。") }

        clock.set(date(2026, 12, 21, 8, 0))
        await scheduler.tick()
        var assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        XCTAssertEqual(AssistantMessagePayload(json: assistants[0].payload).kind, "brief")

        // 当日另有 weekly / work 消息（节律通道）也不占事务开口额度
        for kind in ["weekly", "work"] {
            let event = try await writer.appendAssistantMessage(
                text: "节律 \(kind)", ctxHash: "", usage: nil, turn: "t_seed", kind: kind
            )
            try projector.apply(event)
        }

        // 安静档 1 次/天：brief + weekly + work 都不算，10:00 的承诺仍可 proactive 开口
        clock.set(date(2026, 12, 21, 10, 0))
        await scheduler.tick()
        assistants = try assistantEvents()
        let kinds = assistants.map { AssistantMessagePayload(json: $0.payload).kind }
        XCTAssertEqual(kinds.filter { $0 == "brief" }.count, 1)
        XCTAssertEqual(kinds.filter { $0 == "proactive" }.count, 1, "节律消息不再挤占事务开口额度")
        XCTAssertFalse(scheduler.ticks.read().contains { $0.why == "gate.budget" })
    }

    func testHeartbeatCandidatesIncludeUnscheduledSayFollowupOnly() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(FakeNightly(status: .notDue))
        clock.set(date(2026, 12, 21, 9, 0))
        let user = try await appendUser("先记着")
        let followup = try await appendSelfNote(
            id: "sn_follow", kind: "followup", text: "晚点问问他那个方案",
            sourceSeqs: [user.seq], expireAt: "2026-12-23T20:00:00.000+08:00"
        )
        try await appendSelfNote(
            id: "sn_look", kind: "look", text: "查一下他周三要讲的 topic",
            sourceSeqs: [user.seq], expireAt: "2026-12-23T20:00:00.000+08:00"
        )
        try await appendSelfNote(
            id: "sn_armed", kind: "say", text: "已经约了时间的话",
            sourceSeqs: [user.seq], expireAt: "2026-12-21T22:00:00.000+08:00"
        )
        _ = try await scheduleSelfNoteWake("sn_armed", at: "15:00", callSeq: 1)
        clock.set(date(2026, 12, 21, 10, 25))
        try await appendSelfNote(
            id: "sn_fresh", kind: "say", text: "刚记下来的念头",
            sourceSeqs: [user.seq], expireAt: "2026-12-21T22:00:00.000+08:00"
        )

        clock.set(date(2026, 12, 21, 10, 30))
        await scheduler.tick()
        XCTAssertEqual(judge.heartbeatCalls.count, 1)
        let candidates = try XCTUnwrap(judge.heartbeatCalls.first)
        let noteCandidates = candidates.filter { $0.kind == "self_note" }
        XCTAssertEqual(
            noteCandidates.map(\.refSeq), [followup.seq],
            "只捞未排期 say/followup：look 不捞、已 armed 不捞、刚记的（<10min）不捞"
        )
        XCTAssertTrue(noteCandidates[0].summary.hasPrefix("自记：晚点问问他那个方案"))
    }

    func testHeartbeatSelfNoteSpeaksAsShareAndClosesNote() async throws {
        await wire()
        let judge = ScriptedJudge(heartbeat: { _ in HeartbeatVerdict(matter: false) })
        await scheduler.attachJudge(judge)
        await scheduler.attachNightly(FakeNightly(status: .notDue))
        clock.set(date(2026, 12, 21, 9, 0))
        let user = try await appendUser("昨晚那个方案你觉得咋样")
        try await appendSelfNote(
            id: "sn_hb", kind: "say", text: "忽然想问问他昨晚那个方案",
            sourceSeqs: [user.seq], expireAt: "2026-12-21T22:00:00.000+08:00"
        )
        judge.setHeartbeat { candidates in
            guard let candidate = candidates.first(where: { $0.kind == "self_note" }) else {
                return HeartbeatVerdict(matter: false)
            }
            return HeartbeatVerdict(
                matter: true,
                items: [HeartbeatItem(refSeq: candidate.refSeq, why: "有念头想随口说")]
            )
        }
        model.setHandler { _, _ in
            ModelResponse(text: "突然想到：昨晚那个方案其实挺靠谱。", usage: TokenUsage(prompt: 12, completion: 6))
        }

        // 10:05：距 09:00 用户消息已过 1h 冷却；自记触发心跳按 share 开口
        clock.set(date(2026, 12, 21, 10, 5))
        await scheduler.tick()

        let assistants = try assistantEvents()
        XCTAssertEqual(assistants.count, 1)
        let payload = AssistantMessagePayload(json: try XCTUnwrap(assistants.first).payload)
        XCTAssertEqual(payload.kind, "share")
        XCTAssertEqual(payload.text, "突然想到：昨晚那个方案其实挺靠谱。")
        XCTAssertTrue(payload.grounding["evidence_seqs"]?.arrayValue?.contains(.int(user.seq)) ?? false)
        let shareUsed = await meter.used("share")
        let proactiveUsed = await meter.used("proactive_speak")
        XCTAssertEqual(shareUsed, 1)
        XCTAssertEqual(proactiveUsed, 0, "心跳捞自记说出口计 share 不计事务开口")
        let closed = try XCTUnwrap(try projector.selfNote(id: "sn_hb"))
        XCTAssertEqual(closed.status, "closed")
        XCTAssertEqual(closed.closeReason, "spoken")
        let beatTick = try XCTUnwrap(scheduler.ticks.read().last { $0.kind == .heartbeat })
        XCTAssertEqual(beatTick.decision, .acted)
        XCTAssertEqual(beatTick.why, "gate.all_pass")
        let dynamic = try XCTUnwrap(model.requests.first?.messages.last?.content)
        XCTAssertTrue(dynamic.contains("【你为什么醒】heartbeat · 自记 sn_hb [say]"), dynamic)
        XCTAssertTrue(dynamic.contains("【来自你的自记】忽然想问问他昨晚那个方案"), dynamic)
    }
}
