import XCTest
import MangoZKit
@testable import MangoZCore

/// P4.4：`wake_schedule` 工具点亮（预算 / 单目标 3 / 退避 / expire / 超限审批卡 / 批准幂等）。
final class WakeToolTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private var root: URL!
    private var home: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var reader: LedgerReader!
    private var projector: Projector!
    private var meter: UsageMeter!
    private var scheduler: WakeScheduler!
    private var approvals: ApprovalCenter!
    private var executor: ToolExecutor!
    private var clock: MutableWakeClock!

    private final class MutableWakeClock: Clock, @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ date: Date) { current = date }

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

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-waketool-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = root.appending(path: "home", directoryHint: .isDirectory)
        let work = root.appending(path: "work", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try AppPaths.prepare(root: root)

        clock = MutableWakeClock(date(2026, 12, 21, 14, 0))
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
            approvals: approvals, usageMeter: meter,
            wakeScheduler: scheduler
        )
    }

    override func tearDownWithError() throws {
        projector.close()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - 辅助

    private var fixedNow: Date { date(2026, 12, 21, 14, 0) }

    private func appendUser(_ text: String, turn: String = "t_0001") async throws -> LedgerEvent {
        let event = try await writer.appendUserMessage(text: text, channel: "s", turn: turn)
        try projector.apply(event)
        return event
    }

    private func appendOpenProspect(
        id: String, title: String = "看 CI",
        expireAt: String = "2026-12-22T18:00:00.000+08:00"
    ) async throws {
        let event = try await writer.appendProspect(
            op: "add", id: id, kind: "promise", title: title,
            dueAt: "2026-12-21T18:00:00.000+08:00",
            expireAt: expireAt,
            source: .assistant
        )
        try projector.apply(event)
    }

    private func appendSelfNote(
        id: String = "sn_1", kind: String = "say", text: String = "想问他昨晚的方案",
        sourceSeq: Int64,
        expireAt: String? = "2026-12-21T18:00:00.000+08:00"
    ) async throws {
        let event = try await writer.appendSelfNote(
            op: "add", id: id, kind: kind, text: text,
            sourceSeqs: [sourceSeq], expireAt: expireAt, source: .assistant, turn: "t_0001"
        )
        try projector.apply(event)
    }

    private func args(
        prospectiveID: String? = nil, title: String? = nil, selfNoteID: String? = nil,
        because: String = "盯着 CI", check: String = "看 CI 跑完没有",
        after: String? = "30m", at: String? = nil, expireAt: String? = nil,
        maxFires: Int? = nil, onReady: String? = nil
    ) -> JSONValue {
        var object: [String: JSONValue] = [
            "because": .string(because),
            "check": .string(check),
        ]
        if let prospectiveID { object["prospective_id"] = .string(prospectiveID) }
        if let title { object["title"] = .string(title) }
        if let selfNoteID { object["self_note_id"] = .string(selfNoteID) }
        if let after { object["after"] = .string(after) }
        if let at { object["at"] = .string(at) }
        if let expireAt { object["expire_at"] = .string(expireAt) }
        if let maxFires { object["max_fires"] = .int(Int64(maxFires)) }
        if let onReady { object["on_ready"] = .string(onReady) }
        return .object(object)
    }

    private func execute(_ args: JSONValue, turn: String = "t_0001", callID: String = "call_wake") async throws -> ToolExecution {
        try await executor.execute(callID: callID, tool: "wake_schedule", arguments: args, turn: turn)
    }

    private func manage(_ args: JSONValue, turn: String = "t_0001", callID: String = "call_manage") async throws -> ToolExecution {
        try await executor.execute(callID: callID, tool: "wake_manage", arguments: args, turn: turn)
    }

    private func events() throws -> [LedgerEvent] {
        try reader.readAll()
    }

    private func wakeEvents(op: String? = nil) throws -> [LedgerEvent] {
        try events().filter { event in
            guard event.type == .wake else { return false }
            if let op { return WakePayload(json: event.payload).op == op }
            return true
        }
    }

    private func payloads(op: String? = nil) throws -> [WakePayload] {
        try wakeEvents(op: op).map { WakePayload(json: $0.payload) }
    }

    private func receipt(_ execution: ToolExecution) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(execution.content.utf8))
    }

    // MARK: - 目录

    func testRegistryExposesWakeSchedule15And13() {
        XCTAssertEqual(ToolRegistry.requestNames(webEnabled: true).count, 17)
        XCTAssertEqual(ToolRegistry.requestNames(webEnabled: false).count, 15)
        XCTAssertTrue(ToolRegistry.requestNames(webEnabled: false).contains("wake_schedule"))
        XCTAssertTrue(ToolRegistry.requestNames(webEnabled: false).contains("job"))
        XCTAssertFalse(ToolRegistry.requestNames(webEnabled: false).contains("skill_load"))
        let spec = ToolRegistry.spec(named: "wake_schedule")
        XCTAssertEqual(spec?.effect, .write)
        XCTAssertEqual(spec?.gate, .auto)
        XCTAssertEqual(spec?.timeoutSeconds, 10)
        let schema = spec?.schema.raw
        let properties = schema?["properties"]?.objectValue
        XCTAssertNotNil(properties?["title"])
        XCTAssertNotNil(properties?["prospective_id"])
        XCTAssertNotNil(properties?["self_note_id"])
        XCTAssertEqual(schema?["required"]?.arrayValue?.compactMap(\.stringValue), ["because", "check"])
        let manageSpec = ToolRegistry.spec(named: "wake_manage")
        XCTAssertEqual(manageSpec?.effect, .write)
        XCTAssertEqual(manageSpec?.gate, .auto)
        XCTAssertEqual(manageSpec?.timeoutSeconds, 10)
        let manageProps = manageSpec?.schema.raw["properties"]?.objectValue
        for key in ["action", "wake_id", "self_note_id", "all", "reason"] {
            XCTAssertNotNil(manageProps?[key], key)
        }
        XCTAssertEqual(manageSpec?.schema.raw["required"]?.arrayValue?.compactMap(\.stringValue), ["action"])
        let conventions = ToolRegistry.conventions(webEnabled: true)
        XCTAssertTrue(conventions.contains("wake_schedule"))
        XCTAssertTrue(conventions.contains("wake_manage"))
        XCTAssertTrue(conventions.contains("10 次/天"))
        XCTAssertTrue(conventions.contains("1×→3×→6×"))
        XCTAssertTrue(conventions.contains("随口说（share）"))
        XCTAssertTrue(conventions.contains("安静 2 / 适度 4 / 积极 8"))
        XCTAssertTrue(conventions.contains("【今日额度】"))
    }

    // MARK: - 用户回合 title 新建前瞻

    func testScheduleWithTitleCreatesProspectBoundToUserMessage() async throws {
        let user = try await appendUser("盯着 CI，半小时后自己看看")
        let result = try await execute(args(title: "CI 结果"))

        XCTAssertEqual(result.status, .ok)
        let all = try events()
        XCTAssertEqual(all.map(\.type), [.userMessage, .toolCall, .prospect, .wake, .toolResult])

        let call = ToolCallPayload(json: all[1].payload)
        XCTAssertEqual(call.tool, "wake_schedule")
        XCTAssertEqual(call.effect, .write)

        let prospect = ProspectPayload(json: all[2].payload)
        XCTAssertEqual(prospect.op, "add")
        XCTAssertEqual(prospect.kind, "promise")
        XCTAssertEqual(prospect.title, "CI 结果")
        XCTAssertEqual(all[2].source, .assistant)
        XCTAssertEqual(all[2].originSeq, user.seq, "source_seq 绑当前 user_message")
        let prospectRow = try XCTUnwrap(projector.box.rows(
            "SELECT source_seq, status, title, due_at FROM prospects WHERE id = ?;",
            [.text(prospect.id)]
        ).first)
        XCTAssertEqual(prospectRow[0].intValue, user.seq)
        XCTAssertEqual(prospectRow[1].stringValue, "open")
        XCTAssertEqual(prospectRow[2].stringValue, "CI 结果")
        XCTAssertEqual(prospectRow[3].stringValue, "2026-12-21T14:30:00.000+08:00")

        let wake = WakePayload(json: all[3].payload)
        XCTAssertEqual(wake.op, "schedule")
        XCTAssertTrue(wake.id.hasPrefix("wk_"))
        XCTAssertEqual(wake.prospectiveID, prospect.id)
        XCTAssertEqual(wake.because, "盯着 CI")
        XCTAssertEqual(wake.check, "看 CI 跑完没有")
        XCTAssertEqual(wake.dueAt, "2026-12-21T14:30:00.000+08:00")
        XCTAssertEqual(wake.expireAt, "2026-12-21T17:00:00.000+08:00")
        XCTAssertEqual(wake.onReady, "speak")
        XCTAssertEqual(wake.maxFires, 3)
        XCTAssertEqual(wake.baseInterval, 1800)
        XCTAssertNil(wake.approvedOverflow)
        XCTAssertEqual(all[3].source, .assistant)
        XCTAssertEqual(all[3].originSeq, all[1].seq, "origin_seq 指向 tool_call")

        let wakes = try projector.wakes()
        XCTAssertEqual(wakes.count, 1)
        XCTAssertEqual(wakes[0].id, wake.id)
        XCTAssertEqual(wakes[0].status, "armed")
        XCTAssertEqual(wakes[0].fires, 0)
        XCTAssertEqual(wakes[0].prospectiveID, prospect.id)
        XCTAssertEqual(wakes[0].dueAt, "2026-12-21T14:30:00.000+08:00")
        XCTAssertEqual(try projector.armedWakes().count, 1)

        let receipt = try self.receipt(result)
        XCTAssertEqual(receipt["id"]?.stringValue, wake.id)
        XCTAssertEqual(receipt["prospective_id"]?.stringValue, prospect.id)
        XCTAssertEqual(receipt["due_at"]?.stringValue, "2026-12-21T14:30:00.000+08:00")
        XCTAssertEqual(receipt["fires_remaining"]?.intValue, 2)
        XCTAssertEqual(receipt["clamped"]?.boolValue, false)
        XCTAssertEqual(receipt["effective_after_sec"]?.intValue, 1800)
        XCTAssertEqual(result.meta?["clamped"]?.boolValue, false)
    }

    /// 同名 open 前瞻（例如刚批准 `prospective_add`）在用户回合用 `title` 排唤醒时直接复用，不再新建第二条。
    func testScheduleWithTitleReusesExistingOpenSameTitleProspect() async throws {
        _ = try await appendUser("下午提醒我京东买一盒巧克力")
        try await appendOpenProspect(id: "p_buy_choc", title: "京东买一盒巧克力")
        let before = try events().filter { $0.type == .prospect }.count

        let result = try await execute(args(title: "京东买一盒巧克力"), callID: "reuse1")
        XCTAssertEqual(result.status, .ok, result.message ?? "")
        XCTAssertEqual(try events().filter { $0.type == .prospect }.count, before, "不新建第二条同名前瞻")
        let wake = try XCTUnwrap(try payloads(op: "schedule").last)
        XCTAssertEqual(wake.prospectiveID, "p_buy_choc")
        XCTAssertEqual(try receipt(result)["prospective_id"]?.stringValue, "p_buy_choc")
        let row = try XCTUnwrap(try projector.prospects().first { $0.id == "p_buy_choc" })
        XCTAssertEqual(row.title, "京东买一盒巧克力")
        XCTAssertEqual(row.status, "open")
    }

    /// 已关闭的同名前瞻不复用：用户回合用 `title` 仍会新建一条。
    func testScheduleWithTitleIgnoresClosedSameTitleProspect() async throws {
        _ = try await appendUser("下午提醒我京东买一盒巧克力")
        try await appendOpenProspect(id: "p_old_choc", title: "京东买一盒巧克力")
        let done = try await writer.appendProspect(op: "done", id: "p_old_choc", source: .assistant)
        try projector.apply(done)
        let before = try events().filter { $0.type == .prospect }.count

        let result = try await execute(args(title: "京东买一盒巧克力"), callID: "new1")
        XCTAssertEqual(result.status, .ok, result.message ?? "")
        XCTAssertEqual(try events().filter { $0.type == .prospect }.count, before + 1)
        let wake = try XCTUnwrap(try payloads(op: "schedule").last)
        XCTAssertNotEqual(wake.prospectiveID, "p_old_choc")
        let created = try XCTUnwrap(try projector.prospects().first { $0.id == wake.prospectiveID })
        XCTAssertEqual(created.status, "open")
        XCTAssertEqual(created.title, "京东买一盒巧克力")
    }

    // MARK: - 已有前瞻 / 退避 / 替换 / 单目标 3

    func testExistingProspectBackoffClampSupersedeAndTargetLimit() async throws {
        _ = try await appendUser("看着 CI")
        try await appendOpenProspect(id: "p_open")

        // 第 1 次：30m
        let prospectsBefore = try events().filter { $0.type == .prospect }.count
        let first = try await execute(args(prospectiveID: "p_open"), callID: "c1")
        XCTAssertEqual(first.status, .ok)
        var receipt = try self.receipt(first)
        XCTAssertEqual(receipt["clamped"]?.boolValue, false)
        XCTAssertEqual(receipt["effective_after_sec"]?.intValue, 1800)
        XCTAssertEqual(receipt["fires_remaining"]?.intValue, 2)
        let firstWakeID = try XCTUnwrap(receipt["id"]?.stringValue)
        XCTAssertEqual(try payloads(op: "schedule").first?.baseInterval, 1800)
        XCTAssertEqual(try payloads(op: "schedule").first?.dueAt, "2026-12-21T14:30:00.000+08:00")
        XCTAssertEqual(try events().filter { $0.type == .prospect }.count, prospectsBefore, "引用已有前瞻不新建 prospect")

        // 第 2 次：请求 30m 被抬到 3× · 1.5h；旧 armed 标 cancelled(superseded)
        let second = try await execute(args(prospectiveID: "p_open"), callID: "c2")
        XCTAssertEqual(second.status, .ok)
        receipt = try self.receipt(second)
        XCTAssertEqual(receipt["clamped"]?.boolValue, true)
        XCTAssertEqual(receipt["effective_after_sec"]?.intValue, 5400)
        XCTAssertEqual(receipt["fires_remaining"]?.intValue, 1)
        XCTAssertEqual(receipt["due_at"]?.stringValue, "2026-12-21T15:30:00.000+08:00")
        let cancels = try payloads(op: "cancel")
        XCTAssertEqual(cancels.count, 1)
        XCTAssertEqual(cancels[0].id, firstWakeID)
        XCTAssertEqual(cancels[0].reason, "superseded")
        XCTAssertEqual(try payloads(op: "schedule").last?.baseInterval, 1800, "基准仍是首次成功 schedule 的请求间隔")
        let secondWakeID = try XCTUnwrap(receipt["id"]?.stringValue)
        let afterSecond = Dictionary(uniqueKeysWithValues: try projector.wakes().map { ($0.id, $0) })
        XCTAssertEqual(afterSecond[firstWakeID]?.status, "cancelled")
        XCTAssertEqual(afterSecond[secondWakeID]?.status, "armed")

        // 第 3 次：抬到 6× · 3h；默认 expire 仍晚于 due
        let third = try await execute(args(prospectiveID: "p_open"), callID: "c3")
        XCTAssertEqual(third.status, .ok)
        receipt = try self.receipt(third)
        XCTAssertEqual(receipt["clamped"]?.boolValue, true)
        XCTAssertEqual(receipt["effective_after_sec"]?.intValue, 10800)
        XCTAssertEqual(receipt["fires_remaining"]?.intValue, 0)
        XCTAssertEqual(receipt["due_at"]?.stringValue, "2026-12-21T17:00:00.000+08:00")
        let thirdWake = try XCTUnwrap(try projector.wakes().first { $0.id == (receipt["id"]?.stringValue ?? "") })
        XCTAssertEqual(thirdWake.expireAt, "2026-12-21T17:30:00.000+08:00")

        // 第 4 次：单目标上限
        let fourth = try await execute(args(prospectiveID: "p_open"), callID: "c4")
        XCTAssertEqual(fourth.status, .error)
        XCTAssertEqual(fourth.errorKind, .toolFailed)
        XCTAssertTrue(fourth.message?.contains("target_fires_exceeded") ?? false)
        XCTAssertEqual(try payloads(op: "schedule").count, 3)
        XCTAssertEqual(try projector.wakes().count, 3, "第 4 次不建新 schedule")
        let used = await meter.used("self_wake")
        XCTAssertEqual(used, 3, "被拒的不扣预算")

        // 请求更长按他的来（新目标，请求 2h → clamped=false）
        try await appendOpenProspect(id: "p_long")
        let long = try await execute(args(prospectiveID: "p_long", after: "2h"), callID: "c5")
        XCTAssertEqual(long.status, .ok)
        let longReceipt = try self.receipt(long)
        XCTAssertEqual(longReceipt["clamped"]?.boolValue, false)
        XCTAssertEqual(longReceipt["effective_after_sec"]?.intValue, 7200)
        XCTAssertEqual(longReceipt["due_at"]?.stringValue, "2026-12-21T16:00:00.000+08:00")
    }

    /// 已过 expire_at 的旧唤醒（一直没真正触发、窗口已作废）不算「连续自醒」：
    /// 再约 1 分钟后的自醒按请求的 1 分钟排，不被 3× 退避抬到 5 分钟，也不占该目标的 3 次上限。
    func testExpiredPreviousWakeResetsBackoffAndCount() async throws {
        _ = try await appendUser("定一个 1 分钟后的自醒")
        try await appendOpenProspect(id: "p_open")

        let first = try await execute(
            args(prospectiveID: "p_open", after: "1m", expireAt: "2026-12-21T14:05:00+08:00"),
            callID: "x1"
        )
        XCTAssertEqual(first.status, .ok, first.message ?? "")
        let firstWakeID = try XCTUnwrap(try receipt(first)["id"]?.stringValue)
        XCTAssertEqual(
            try receipt(first)["due_at"]?.stringValue, "2026-12-21T14:01:00.000+08:00"
        )

        // 14:10：旧唤醒已过 expire_at（14:05）却还挂着 armed（没被 tick 收口）
        clock.advance(600)
        let second = try await execute(args(prospectiveID: "p_open", after: "1m"), callID: "x2")
        XCTAssertEqual(second.status, .ok, second.message ?? "")
        let receipt = try self.receipt(second)
        XCTAssertEqual(receipt["clamped"]?.boolValue, false, "过期的旧唤醒不该触发退避抬升")
        XCTAssertEqual(receipt["effective_after_sec"]?.intValue, 60)
        XCTAssertEqual(receipt["due_at"]?.stringValue, "2026-12-21T14:11:00.000+08:00")
        XCTAssertEqual(receipt["fires_remaining"]?.intValue, 2, "旧条不计入连续上限")
        XCTAssertEqual(try payloads(op: "schedule").last?.baseInterval, 60)

        let cancels = try payloads(op: "cancel")
        XCTAssertEqual(cancels.map(\.id), [firstWakeID])
        XCTAssertEqual(cancels.first?.reason, "superseded")
    }

    /// 已过 expire_at 的 open 前瞻（还没被 tick 收口）不能再挂新自醒；同名复用也跳过它新建一条。
    func testScheduleRejectsProspectPastExpireAndSkipsReuse() async throws {
        _ = try await appendUser("后天的事")
        try await appendOpenProspect(
            id: "p_stale", expireAt: "2026-12-21T13:00:00.000+08:00"
        )

        let stale = try await execute(args(prospectiveID: "p_stale", after: "1m"), callID: "s1")
        XCTAssertEqual(stale.status, .error)
        XCTAssertEqual(stale.errorKind, .toolFailed)
        XCTAssertTrue(stale.message?.contains("prospective_not_open") ?? false)
        XCTAssertTrue(try payloads(op: "schedule").isEmpty)
        let used = await meter.used("self_wake")
        XCTAssertEqual(used, 0, "被拒的不扣预算")

        let byTitle = try await execute(args(title: "看 CI", after: "1m"), callID: "s2")
        XCTAssertEqual(byTitle.status, .ok, byTitle.message ?? "")
        let wake = try XCTUnwrap(try payloads(op: "schedule").last)
        XCTAssertNotEqual(wake.prospectiveID, "p_stale", "过期前瞻不被同名 title 复用")
    }

    // MARK: - 归属校验 / 错参

    func testOwnerErrorsClosedProspectAndWakeTurnRestrictions() async throws {
        _ = try await appendUser("帮我盯着")
        try await appendOpenProspect(id: "p_open")
        try await appendOpenProspect(id: "p_other")
        try await appendOpenProspect(id: "p_open_closed")
        let done = try await writer.appendProspect(op: "done", id: "p_open_closed", source: .assistant)
        try projector.apply(done)

        // 都没给 / 同时给
        let prospectsBefore = try events().filter { $0.type == .prospect }.count
        let neither = try await execute(.object(["because": .string("x"), "check": .string("y")]), callID: "e1")
        XCTAssertEqual(neither.status, .error)
        XCTAssertTrue(neither.message?.contains("no_owner") ?? false)

        let both = try await execute(args(prospectiveID: "p_open", title: "新"), callID: "e2")
        XCTAssertEqual(both.status, .error)
        XCTAssertTrue(both.message?.contains("只能给一个") ?? false)

        // 不存在 / 已关闭前瞻
        let missing = try await execute(args(prospectiveID: "p_missing"), callID: "e3")
        XCTAssertEqual(missing.status, .error)
        XCTAssertTrue(missing.message?.contains("prospective_not_open") ?? false)

        let closedResult = try await execute(args(prospectiveID: "p_open_closed"), callID: "e4")
        XCTAssertEqual(closedResult.status, .error)
        XCTAssertTrue(closedResult.message?.contains("prospective_not_open") ?? false)

        XCTAssertTrue(try payloads(op: "schedule").isEmpty, "失败不写 wake 行")
        XCTAssertEqual(try events().filter { $0.type == .prospect }.count, prospectsBefore, "失败不新建 prospect")

        // 醒来回合：不能传 title，也不能换绑别的目标
        await scheduler.beginWakeTurn(prospectiveID: "p_open")
        let titleInWake = try await execute(args(title: "新事"), callID: "e5")
        XCTAssertEqual(titleInWake.status, .error)
        XCTAssertTrue(titleInWake.message?.contains("no_owner") ?? false)
        let otherInWake = try await execute(args(prospectiveID: "p_other"), callID: "e6")
        XCTAssertEqual(otherInWake.status, .error)
        XCTAssertTrue(otherInWake.message?.contains("no_owner") ?? false)
        XCTAssertTrue(try payloads(op: "schedule").isEmpty)

        // 醒来回合沿用同一前瞻可以
        let same = try await execute(args(prospectiveID: "p_open"), callID: "e7")
        XCTAssertEqual(same.status, .ok)
        // 2026-12-31（B）：省略归属默认沿用本次承诺 p_open
        let inherited = try await execute(args(), callID: "e8")
        XCTAssertEqual(inherited.status, .ok, inherited.message ?? "")
        await scheduler.endWakeTurn()
        let scheduleEvents = try wakeEvents(op: "schedule")
        XCTAssertEqual(scheduleEvents.count, 2)
        XCTAssertEqual(
            scheduleEvents.map { WakePayload(json: $0.payload).prospectiveID }, ["p_open", "p_open"]
        )
    }

    // MARK: - 时间解析 / 时间窗

    func testTimeParsingAndWindowValidation() async throws {
        _ = try await appendUser("盯着")
        try await appendOpenProspect(id: "p_t")
        let before = try payloads(op: "schedule").count

        let both = try await execute(args(prospectiveID: "p_t", after: "30m", at: "15:00"), callID: "t1")
        XCTAssertEqual(both.status, .error)
        XCTAssertTrue(both.message?.contains("只能给一个") ?? false)

        for bad in ["4s", "25h", "abc", "0m"] {
            let result = try await execute(args(prospectiveID: "p_t", after: bad), callID: "t_bad")
            XCTAssertEqual(result.status, .error, "after=\(bad) 应被拒")
            XCTAssertTrue(result.message?.contains("after") ?? false)
        }

        let beforeExpire = try await execute(
            args(prospectiveID: "p_t", after: "30m", expireAt: "2026-12-21T14:20:00.000+08:00"),
            callID: "t2"
        )
        XCTAssertEqual(beforeExpire.status, .error)
        XCTAssertTrue(beforeExpire.message?.contains("invalid_expire") ?? false)

        let farDue = try await execute(
            args(prospectiveID: "p_t", after: nil, at: "2026-12-22T15:00:00.000+08:00"),
            callID: "t3"
        )
        XCTAssertEqual(farDue.status, .error)
        XCTAssertTrue(farDue.message?.contains("too_far") ?? false)

        let farExpire = try await execute(
            args(prospectiveID: "p_t", after: "30m", expireAt: "2026-12-22T15:00:00.000+08:00"),
            callID: "t4"
        )
        XCTAssertEqual(farExpire.status, .error)
        XCTAssertTrue(farExpire.message?.contains("invalid_expire") ?? false)

        XCTAssertEqual(try payloads(op: "schedule").count, before)
        let used = await meter.used("self_wake")
        XCTAssertEqual(used, 0, "校验失败不扣预算")

        // 90s：最小 1 min 生效不触发；生效间隔 90s
        try await appendOpenProspect(id: "p_90s")
        let ninety = try await execute(args(prospectiveID: "p_90s", after: "90s"), callID: "t5")
        XCTAssertEqual(ninety.status, .ok)
        XCTAssertEqual(try receipt(ninety)["effective_after_sec"]?.intValue, 90)
        XCTAssertEqual(try receipt(ninety)["due_at"]?.stringValue, "2026-12-21T14:01:30.000+08:00")

        // 5s：抬到 60s
        try await appendOpenProspect(id: "p_5s")
        let five = try await execute(args(prospectiveID: "p_5s", after: "5s"), callID: "t6")
        XCTAssertEqual(five.status, .ok)
        XCTAssertEqual(try receipt(five)["effective_after_sec"]?.intValue, 60)
        XCTAssertEqual(try receipt(five)["due_at"]?.stringValue, "2026-12-21T14:01:00.000+08:00")

        // at HH:MM：下一次到来的该时刻
        try await appendOpenProspect(id: "p_at")
        let at = try await execute(args(prospectiveID: "p_at", after: nil, at: "14:30"), callID: "t7")
        XCTAssertEqual(at.status, .ok)
        XCTAssertEqual(try receipt(at)["due_at"]?.stringValue, "2026-12-21T14:30:00.000+08:00")

        // at 已过时刻 → 次日
        clock.advance(3600)
        try await appendOpenProspect(id: "p_next")
        let next = try await execute(args(prospectiveID: "p_next", after: nil, at: "14:30"), callID: "t8")
        XCTAssertEqual(next.status, .ok, "\(next.message ?? "")")
        XCTAssertEqual(try receipt(next)["due_at"]?.stringValue, "2026-12-22T14:30:00.000+08:00")
    }

    // MARK: - 每日上限 + 超限审批卡 + 批准 / 拒绝 / 过期

    func testSixthScheduleUsesApprovalCardAndApprovedCreatesOnce() async throws {
        _ = try await appendUser("把这几件都盯着")
        let limit = WakeLimits.selfWakeDailyLimit
        for index in 1...limit {
            try await appendOpenProspect(id: "p_\(index)")
            let result = try await execute(args(prospectiveID: "p_\(index)"), callID: "f\(index)")
            XCTAssertEqual(result.status, .ok, "第 \(index) 次应受理：\(result.message ?? "")")
        }
        let usedAfterLimit = await meter.used("self_wake")
        XCTAssertEqual(usedAfterLimit, limit)
        XCTAssertEqual(try payloads(op: "schedule").count, limit)

        // 第 \(limit + 1) 次：不直接受理，出审批卡
        let args6 = args(title: "第六件事", because: "第六次", check: "看第六件")
        let sixth = try await execute(args6, callID: "f6")
        XCTAssertEqual(sixth.status, .pendingApproval)
        let approvalID = try XCTUnwrap(sixth.approvalID)
        XCTAssertTrue(approvalID.hasPrefix("appr_"))
        XCTAssertEqual(try payloads(op: "schedule").count, limit, "出卡时不建 schedule")
        let usedAfterPending = await meter.used("self_wake")
        XCTAssertEqual(usedAfterPending, limit, "出卡不扣预算")

        // 卡上的 preview：超限确认卡
        let approvalPayloads = try events().filter { $0.type == .approval }.map { ApprovalPayload(json: $0.payload) }
        let card = try XCTUnwrap(approvalPayloads.first { $0.id == approvalID })
        XCTAssertEqual(card.tool, "wake_schedule")
        XCTAssertEqual(card.status, .requested)
        XCTAssertEqual(card.preview.title, "第 \(limit + 1) 次自定唤醒")
        XCTAssertEqual(card.preview.lines.count, 3)
        XCTAssertTrue(card.preview.lines.contains { $0.contains("第六件事") || $0.contains("看第六件") || $0.contains("14:30") })
        let toolResult = try XCTUnwrap(try events().last { $0.type == .toolResult })
        let resultPayload = ToolResultPayload(json: toolResult.payload)
        XCTAssertEqual(resultPayload.status, .pendingApproval)
        XCTAssertEqual(resultPayload.approval, approvalID)
        let prospectsBeforeApproval = try projector.box.scalar("SELECT COUNT(*) FROM prospects;").intValue ?? 0
        XCTAssertEqual(prospectsBeforeApproval, Int64(limit), "出卡不新建前瞻")

        // 批准 → 建一次（成对写 prospect(add) + wake(schedule, approved_overflow)）
        let approved = try await approvals.approve(approvalID)
        XCTAssertEqual(approved.status, ApprovalStatus.approved.rawValue)
        let approvalSeq = try XCTUnwrap(try events().last {
            $0.type == .approval && ApprovalPayload(json: $0.payload).id == approvalID
        }).seq
        let approvedExecution = try await executor.executeApproved(
            approvalID: approvalID, callID: "f6_approved", tool: "wake_schedule",
            arguments: args6, turn: "t_0002", approvalSeq: approvalSeq
        )
        XCTAssertEqual(approvedExecution.status, .ok, "\(approvedExecution.message ?? "")")
        let schedulesAfter = try payloads(op: "schedule")
        XCTAssertEqual(schedulesAfter.count, limit + 1)
        let approvedWake = try XCTUnwrap(schedulesAfter.last)
        XCTAssertEqual(approvedWake.approvedOverflow, true)
        XCTAssertEqual(approvedWake.because, "第六次")
        let usedAfterApproval = await meter.used("self_wake")
        XCTAssertEqual(usedAfterApproval, limit + 1, "批准后计入溢出")
        let prospectRow = try XCTUnwrap(projector.box.rows(
            "SELECT id, source_seq FROM prospects WHERE title = ?;", [.text("第六件事")]
        ).first)
        let sixthProspectID = try XCTUnwrap(prospectRow[0].stringValue)
        XCTAssertEqual(approvedWake.prospectiveID, sixthProspectID)
        // 批准后的回执带 receipt_id
        let approvedResult = try XCTUnwrap(try events().last { $0.type == .toolResult })
        XCTAssertEqual(
            ToolResultPayload(json: approvedResult.payload).receiptID,
            "rcpt_\(approvalID)"
        )

        // 同一 approval 幂等：再执行不重复建
        let repeatExecution = try await executor.executeApproved(
            approvalID: approvalID, callID: "f6_approved_again", tool: "wake_schedule",
            arguments: args6, turn: "t_0003", approvalSeq: approvalSeq
        )
        XCTAssertEqual(repeatExecution.status, .ok)
        XCTAssertEqual(try payloads(op: "schedule").count, limit + 1, "同一 approval 不重复建")
        let prospectCount = try projector.box.scalar(
            "SELECT COUNT(*) FROM prospects WHERE title = '第六件事';"
        ).intValue
        XCTAssertEqual(prospectCount, 1)
        let usedAfterRepeat = await meter.used("self_wake")
        XCTAssertEqual(usedAfterRepeat, limit + 1)

        // 下一次仍出卡（仅这一次放宽，不永久放行）；拒绝 → 不建
        let args7 = args(title: "第七件事", because: "第七次", check: "看第七件")
        let seventh = try await execute(args7, callID: "f7")
        XCTAssertEqual(seventh.status, .pendingApproval)
        let seventhID = try XCTUnwrap(seventh.approvalID)
        _ = try await approvals.reject(seventhID)
        XCTAssertEqual(try payloads(op: "schedule").count, limit + 1, "拒绝不建 schedule")
        let prospectCountAfterReject = try projector.box.scalar(
            "SELECT COUNT(*) FROM prospects WHERE title = '第七件事';"
        ).intValue
        XCTAssertEqual(prospectCountAfterReject, 0)

        // 过期：也不建
        let args8 = args(title: "第八件事", because: "第八次", check: "看第八件")
        let eighth = try await execute(args8, callID: "f8")
        XCTAssertEqual(eighth.status, .pendingApproval)
        let eighthID = try XCTUnwrap(eighth.approvalID)
        let expired = try await approvals.expire(eighthID)
        XCTAssertEqual(expired?.status, ApprovalStatus.expired.rawValue)
        XCTAssertEqual(try payloads(op: "schedule").count, limit + 1, "过期不建 schedule")
    }

    // MARK: - P11.2 自记归属：wake_schedule(self_note_id)

    func testSelfNoteScheduleValidationGapAndClosedOrExpired() async throws {
        let user = try await appendUser("聊聊那个方案")
        try await appendSelfNote(id: "sn_1", sourceSeq: user.seq)
        try await appendOpenProspect(id: "p_open")

        // 互斥：prospective_id 与 self_note_id 只能给一个
        let mixed = try await execute(args(prospectiveID: "p_open", selfNoteID: "sn_1"), callID: "s1")
        XCTAssertEqual(mixed.status, .error)
        XCTAssertTrue(mixed.message?.contains("只能给一个") ?? false)

        // 不存在 / 已关闭 / 已过期
        let missing = try await execute(args(selfNoteID: "sn_missing"), callID: "s2")
        XCTAssertEqual(missing.status, .error)
        XCTAssertTrue(missing.message?.contains("self_note_not_open") ?? false)
        try await appendSelfNote(id: "sn_closed", sourceSeq: user.seq)
        let close = try await writer.appendSelfNote(op: "close", id: "sn_closed", reason: "dropped")
        try projector.apply(close)
        let closed = try await execute(args(selfNoteID: "sn_closed"), callID: "s3")
        XCTAssertEqual(closed.status, .error)
        XCTAssertTrue(closed.message?.contains("self_note_not_open") ?? false)
        try await appendSelfNote(id: "sn_exp", sourceSeq: user.seq, expireAt: "2026-12-21T14:05:00.000+08:00")
        clock.advance(600)
        let expired = try await execute(args(selfNoteID: "sn_exp"), callID: "s4")
        XCTAssertEqual(expired.status, .error)
        XCTAssertTrue(expired.message?.contains("self_note_not_open") ?? false)
        clock.advance(-600)
        XCTAssertTrue(try payloads(op: "schedule").isEmpty, "校验失败不写 schedule")
        let usedZero = await meter.used("self_wake")
        XCTAssertEqual(usedZero, 0)

        // 合法：挂自记，receipt 带 self_note_id、不带 prospective_id
        let first = try await execute(args(selfNoteID: "sn_1", after: nil, at: "15:00"), callID: "s5")
        XCTAssertEqual(first.status, .ok, first.message ?? "")
        let firstReceipt = try receipt(first)
        XCTAssertEqual(firstReceipt["self_note_id"]?.stringValue, "sn_1")
        XCTAssertNil(firstReceipt["prospective_id"]?.stringValue)
        XCTAssertEqual(firstReceipt["due_at"]?.stringValue, "2026-12-21T15:00:00.000+08:00")

        // 最小间隔 5 分钟
        let tooClose = try await execute(args(selfNoteID: "sn_1", after: nil, at: "15:04"), callID: "s6")
        XCTAssertEqual(tooClose.status, .error)
        XCTAssertTrue(tooClose.message?.contains("self_note_gap_too_small") ?? false)
        let okGap = try await execute(args(selfNoteID: "sn_1", after: nil, at: "15:05"), callID: "s7")
        XCTAssertEqual(okGap.status, .ok, okGap.message ?? "")

        let payload = try XCTUnwrap(try payloads(op: "schedule").last)
        XCTAssertEqual(payload.ownerKind, "self_note")
        XCTAssertEqual(payload.selfNoteID, "sn_1")
        XCTAssertEqual(payload.prospectiveID, "")
        let wakes = try projector.wakes()
        XCTAssertEqual(wakes.count, 2)
        XCTAssertTrue(wakes.allSatisfy { $0.ownerKind == "self_note" && $0.selfNoteID == "sn_1" })
        let usedTwo = await meter.used("self_wake")
        XCTAssertEqual(usedTwo, 2)
    }

    func testSelfNoteThreeArmedSameDueReplacesAndBackoffOnlyAfterFire() async throws {
        let user = try await appendUser("方案的事")
        try await appendSelfNote(id: "sn_1", sourceSeq: user.seq)
        let r1 = try receipt(try await execute(args(selfNoteID: "sn_1", after: nil, at: "15:00"), callID: "a1"))
        let r2 = try receipt(try await execute(args(selfNoteID: "sn_1", after: nil, at: "16:00"), callID: "a2"))
        let r3 = try receipt(try await execute(args(selfNoteID: "sn_1", after: nil, at: "17:00"), callID: "a3"))
        let w1 = try XCTUnwrap(r1["id"]?.stringValue)
        let w2 = try XCTUnwrap(r2["id"]?.stringValue)
        let w3 = try XCTUnwrap(r3["id"]?.stringValue)
        XCTAssertEqual(try projector.armedWakes().count, 3)
        var used = await meter.used("self_wake")
        XCTAssertEqual(used, 3)

        // 同 due 再登记：替换旧那条（superseded），不算新增、不扣预算
        let again = try await execute(args(selfNoteID: "sn_1", after: nil, at: "16:00"), callID: "a4")
        XCTAssertEqual(again.status, .ok, again.message ?? "")
        let superseded = try XCTUnwrap(try payloads(op: "cancel").first { $0.id == w2 })
        XCTAssertEqual(superseded.reason, "superseded")
        XCTAssertEqual(try projector.armedWakes().count, 3)
        XCTAssertFalse(try projector.armedWakes().contains { $0.id == w2 })
        used = await meter.used("self_wake")
        XCTAssertEqual(used, 3, "同 due 替换不扣预算")

        // 第 4 条：自醒链上限 3 已满 → 拒
        let fourth = try await execute(args(selfNoteID: "sn_1", after: nil, at: "18:00"), callID: "a5")
        XCTAssertEqual(fourth.status, .error)
        XCTAssertTrue(fourth.message?.contains("target_fires_exceeded") ?? false)

        // 模拟 15:00 那条 fire 过；取消 17:00 那条腾位置 → 再约才按 previousFires 退避
        let fire = try await writer.appendWake(
            WakePayload(
                op: "fire", id: w1, prospectiveID: "", source: "self_scheduled", fires: 1,
                ownerKind: "self_note", selfNoteID: "sn_1"
            ),
            source: .selfScheduled, turn: nil, originSeq: nil
        )
        try projector.apply(fire)
        let cancelled = try await manage(
            .object(["action": .string("cancel"), "wake_id": .string(w3)]), callID: "a6"
        )
        XCTAssertEqual(cancelled.status, .ok, cancelled.message ?? "")

        // 链首 baseInterval = 1h；previousFires = 2 → 6× = 6h；请求 4h（18:00）被抬到 20:00
        let boosted = try await execute(args(selfNoteID: "sn_1", after: nil, at: "18:00"), callID: "a7")
        XCTAssertEqual(boosted.status, .ok, boosted.message ?? "")
        let boostedReceipt = try receipt(boosted)
        XCTAssertEqual(boostedReceipt["due_at"]?.stringValue, "2026-12-21T20:00:00.000+08:00")
        XCTAssertEqual(boostedReceipt["clamped"]?.boolValue, true)
        XCTAssertEqual(boostedReceipt["effective_after_sec"]?.intValue, 21_600)
    }

    func testWakeManageListAndCancelScopes() async throws {
        let user = try await appendUser("聊聊")
        try await appendSelfNote(id: "sn_1", sourceSeq: user.seq)
        try await appendOpenProspect(id: "p_open", title: "看 CI")
        let r1 = try receipt(try await execute(args(selfNoteID: "sn_1", after: nil, at: "15:00"), callID: "m1"))
        let r2 = try receipt(try await execute(args(selfNoteID: "sn_1", after: nil, at: "16:00"), callID: "m2"))
        let r3 = try receipt(try await execute(args(prospectiveID: "p_open", after: nil, at: "17:00"), callID: "m3"))
        let wSelf1 = try XCTUnwrap(r1["id"]?.stringValue)
        let wSelf2 = try XCTUnwrap(r2["id"]?.stringValue)
        let wProspect = try XCTUnwrap(r3["id"]?.stringValue)

        let listed = try await manage(.object(["action": .string("list")]), callID: "l1")
        XCTAssertEqual(listed.status, .ok)
        XCTAssertEqual(listed.summary, "已约自唤醒：3 条")
        let self1Line = try XCTUnwrap(listed.content.split(separator: "\n").first { $0.contains(wSelf1) }.map(String.init))
        let self2Line = try XCTUnwrap(listed.content.split(separator: "\n").first { $0.contains(wSelf2) }.map(String.init))
        let prospectLine = try XCTUnwrap(listed.content.split(separator: "\n").first { $0.contains(wProspect) }.map(String.init))
        XCTAssertTrue(self1Line.contains("15:00 · 自记 sn_1 [say]「想问他昨晚的方案」 · 因为盯着 CI"), self1Line)
        XCTAssertTrue(prospectLine.contains("17:00 · 承诺 p_open「看 CI」 · 因为盯着 CI"), prospectLine)
        XCTAssertLessThan(listed.content.distance(from: listed.content.startIndex, to: listed.content.range(of: wSelf1)!.lowerBound),
                          listed.content.distance(from: listed.content.startIndex, to: listed.content.range(of: wProspect)!.lowerBound))
        XCTAssertTrue(self2Line.contains("16:00"))

        // 单条取消（默认 reason self_pruned）：不关自记、不退次数
        let c1 = try await manage(.object(["action": .string("cancel"), "wake_id": .string(wSelf1)]), callID: "c1")
        XCTAssertEqual(c1.status, .ok, c1.message ?? "")
        XCTAssertTrue(c1.content.hasPrefix("wake_cancelled · 1 条"))
        let cancelPayload = try XCTUnwrap(try payloads(op: "cancel").first { $0.id == wSelf1 })
        XCTAssertEqual(cancelPayload.reason, "self_pruned")
        XCTAssertEqual(cancelPayload.source, "wake_manage")
        XCTAssertEqual(cancelPayload.ownerKind, "self_note")
        XCTAssertEqual(cancelPayload.selfNoteID, "sn_1")
        XCTAssertEqual(try projector.selfNote(id: "sn_1")?.status, "open", "取消自唤醒不关自记")
        let used = await meter.used("self_wake")
        XCTAssertEqual(used, 3, "取消不退已消耗次数")

        // 按自记取消全部
        let c2 = try await manage(.object(["action": .string("cancel"), "self_note_id": .string("sn_1")]), callID: "c2")
        XCTAssertEqual(c2.status, .ok, c2.message ?? "")
        XCTAssertTrue(c2.content.hasPrefix("wake_cancelled · 1 条"))
        XCTAssertTrue(c2.content.contains(wProspect), "剩余列表保留承诺的唤醒")
        XCTAssertEqual(try projector.armedWakes().map(\.id), [wProspect])

        // all：只取消 self-note-owned（此时已无，0 条），不动承诺
        let c3 = try await manage(.object(["action": .string("cancel"), "all": .bool(true)]), callID: "c3")
        XCTAssertEqual(c3.status, .ok, c3.message ?? "")
        XCTAssertTrue(c3.content.hasPrefix("wake_cancelled · 0 条"))
        XCTAssertEqual(try projector.armedWakes().map(\.id), [wProspect])

        // 用户回合可以取消承诺的唤醒
        let c4 = try await manage(.object(["action": .string("cancel"), "wake_id": .string(wProspect)]), callID: "c4")
        XCTAssertEqual(c4.status, .ok, c4.message ?? "")
        XCTAssertTrue(c4.content.contains("没有已约的自唤醒"))
        XCTAssertTrue(try projector.armedWakes().isEmpty)
        let prospectCancel = try XCTUnwrap(try payloads(op: "cancel").first { $0.id == wProspect })
        XCTAssertNil(prospectCancel.ownerKind)
        XCTAssertNil(prospectCancel.selfNoteID)

        // 错参
        let none = try await manage(.object(["action": .string("cancel")]), callID: "e1")
        XCTAssertEqual(none.status, .error)
        XCTAssertTrue(none.message?.contains("必须且只能给一个") ?? false)
        let unknownWake = try await manage(
            .object(["action": .string("cancel"), "wake_id": .string("wk_missing")]), callID: "e2"
        )
        XCTAssertEqual(unknownWake.status, .error)
        XCTAssertTrue(unknownWake.message?.contains("wake_not_found") ?? false)
        let unknownNote = try await manage(
            .object(["action": .string("cancel"), "self_note_id": .string("sn_missing")]), callID: "e3"
        )
        XCTAssertEqual(unknownNote.status, .error)
        XCTAssertTrue(unknownNote.message?.contains("self_note_not_found") ?? false)
        let badAction = try await manage(.object(["action": .string("pause")]), callID: "e4")
        XCTAssertEqual(badAction.status, .error)
        let emptyList = try await manage(.object(["action": .string("list")]), callID: "e5")
        XCTAssertEqual(emptyList.status, .ok)
        XCTAssertEqual(emptyList.content, "没有已约的自唤醒")
    }

    func testWakeManageWakeTurnOnlySelfNoteAndCannotTouchProspect() async throws {
        let user = try await appendUser("聊聊")
        try await appendOpenProspect(id: "p_open", title: "看 CI")
        try await appendSelfNote(id: "sn_1", sourceSeq: user.seq)
        let r1 = try receipt(try await execute(args(prospectiveID: "p_open", after: nil, at: "17:00"), callID: "m1"))
        let r2 = try receipt(try await execute(args(selfNoteID: "sn_1", after: nil, at: "15:00"), callID: "m2"))
        let wProspect = try XCTUnwrap(r1["id"]?.stringValue)
        let wSelf = try XCTUnwrap(r2["id"]?.stringValue)

        await scheduler.beginWakeTurn(prospectiveID: "p_open")
        let forbidden = try await manage(
            .object(["action": .string("cancel"), "wake_id": .string(wProspect)]), callID: "w1"
        )
        XCTAssertEqual(forbidden.status, .error)
        XCTAssertTrue(forbidden.message?.contains("wake_cancel_forbidden") ?? false)
        let allowed = try await manage(
            .object(["action": .string("cancel"), "wake_id": .string(wSelf)]), callID: "w2"
        )
        XCTAssertEqual(allowed.status, .ok, allowed.message ?? "")
        await scheduler.endWakeTurn()

        // 醒来回合取消 `all` 也只动自记的，承诺的保留
        await scheduler.beginWakeTurn(selfNoteID: "sn_1")
        let all = try await manage(.object(["action": .string("cancel"), "all": .bool(true)]), callID: "w3")
        XCTAssertEqual(all.status, .ok, all.message ?? "")
        XCTAssertEqual(try projector.armedWakes().map(\.id), [wProspect], "承诺的唤醒不被醒来回合动到")
        await scheduler.endWakeTurn()

        XCTAssertEqual(try projector.armedWakes().map(\.id), [wProspect])
    }
}
