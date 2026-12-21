import XCTest
import MangoZKit
@testable import MangoZCore

private final class ScorecardTestClock: Clock, @unchecked Sendable {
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

    func set(_ date: Date) {
        lock.lock()
        current = date
        lock.unlock()
    }
}

private final class ScorecardIDBox: @unchecked Sendable {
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

/// P7.5：五维记分卡周跑（`ScorecardRunner`）——周一 08:00 后、同周幂等、force 重算、
/// 红线动作幂等、连续两周闸门不过回退档位、W3+ 周一送报与静默顺延。
final class ScorecardRunnerTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private var root: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var reader: LedgerReader!
    private var projector: Projector!
    private var ticks: TickLedger!
    private var clock: ScorecardTestClock!
    private var runner: ScorecardRunner!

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
            .appending(path: "mangoz-scorecard-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        clock = ScorecardTestClock(date(2026, 12, 21, 8, 10))
        let ids = ScorecardIDBox()
        let idGen = IDGen(turn: { ids.nextTurn() }, entity: { ids.nextEntity($0) })
        log = EventLog(directory: root.appending(path: "ledger", directoryHint: .isDirectory))
        writer = LedgerWriter(log: log, clock: clock, idGen: idGen)
        reader = LedgerReader(log: log)
        projector = try Projector(databaseURL: root.appending(path: "db/mangoz.sqlite"))
        ticks = TickLedger(root: root, clock: clock, timeZone: tz)
        runner = ScorecardRunner(
            writer: writer, reader: reader, projector: projector,
            ticks: ticks, clock: clock, timeZone: tz
        )
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - 辅助

    private var mondayNow: Date { date(2026, 12, 21, 8, 10) }

    private func weekKey(_ now: Date) -> String {
        let window = ISOWeek.previousWeekWindow(containing: now, timeZone: tz)
        return ISOWeek.key(for: window.start, timeZone: tz)
    }

    private func appendProfile(_ stage: String, at ts: Date) async throws {
        clock.set(ts)
        let event = try await writer.appendEval(
            key: "profile",
            value: .object([
                "stage": .string(stage),
                "changed_at": .string(Timestamp.string(from: ts)),
            ]),
            source: .system
        )
        try projector.apply(event)
    }

    private func appendFeedback(_ kind: EvalFeedbackKind, week: String, at ts: Date) async throws {
        clock.set(ts)
        let feedback = EvalFeedback(
            week: week, targetSeq: 1, kind: kind, at: Timestamp.string(from: ts)
        )
        let event = try await writer.appendEval(
            key: "feedback", value: feedback.json, source: .user
        )
        try projector.apply(event)
    }

    private func appendScorecard(_ card: Scorecard, at ts: Date) async throws {
        clock.set(ts)
        let data = try JSONEncoder().encode(card)
        let value = try JSONDecoder().decode(JSONValue.self, from: data)
        let event = try await writer.appendEval(key: "scorecard", value: value, source: .system)
        try projector.apply(event)
    }

    private func evalEventCount(_ key: String) throws -> Int {
        try reader.readAll().filter { event in
            guard event.type == .system else { return false }
            let payload = SystemPayload(json: event.payload)
            return payload.op == "eval" && payload.key == key
        }.count
    }

    private func scorecardMessages() throws -> [LedgerEvent] {
        try reader.readAll().filter { event in
            event.type == .assistantMessage
                && AssistantMessagePayload(json: event.payload).kind == "scorecard"
        }
    }

    // MARK: - 1. 周跑窗口 / 幂等 / force

    func testRunIfDueWindowAndIdempotentAndForce() async throws {
        let key = weekKey(mondayNow)
        clock.set(date(2026, 12, 21, 7, 59))
        let early = await runner.runIfDue()
        XCTAssertEqual(early.status, .notDue)
        XCTAssertNil(try projector.scorecard())

        clock.set(mondayNow)
        let first = await runner.runIfDue()
        XCTAssertEqual(first.week, key)
        XCTAssertEqual(first.status, .computed(sent: true))
        XCTAssertEqual(first.scorecard?.week, key)
        XCTAssertEqual(try projector.scorecard()?.week, key)
        XCTAssertEqual(try evalEventCount("scorecard"), 1)
        XCTAssertEqual(try scorecardMessages().count, 1)
        let firstMessage = try XCTUnwrap(scorecardMessages().first)
        let firstText = AssistantMessagePayload(json: firstMessage.payload).text
        XCTAssertEqual(firstText, ScorecardRender.render(try XCTUnwrap(first.scorecard)))

        // 同周再调：不重算、不重发
        clock.set(date(2026, 12, 21, 8, 20))
        let second = await runner.runIfDue()
        XCTAssertEqual(second.status, .alreadyDone(sent: false))
        XCTAssertEqual(try evalEventCount("scorecard"), 1)
        XCTAssertEqual(try scorecardMessages().count, 1)

        // force：重写记分卡但不重复发消息
        clock.set(date(2026, 12, 21, 8, 30))
        let forced = await runner.runIfDue(force: true)
        XCTAssertEqual(forced.status, .computed(sent: false))
        XCTAssertEqual(try evalEventCount("scorecard"), 2)
        XCTAssertEqual(try scorecardMessages().count, 1)
    }

    // MARK: - 2. 红线动作幂等

    func testRedlineActionsWritePolicyAndRedlineOnce() async throws {
        let key = weekKey(mondayNow)
        let ts = date(2026, 12, 17, 10, 0)
        for _ in 0..<3 {
            try await appendFeedback(.mute, week: key, at: ts)
        }
        clock.set(mondayNow)
        let first = await runner.runIfDue(force: true)
        guard case .computed = first.status else { return XCTFail("应算出记分卡：\(first.status)") }
        XCTAssertTrue(first.scorecard?.redlines.contains { $0.contains("预算减半") } ?? false)
        XCTAssertEqual(try projector.evalPolicy().proactiveDailyLimit, 1)
        XCTAssertTrue(try projector.evalRedlines().contains { $0.id == "red04" && $0.week == key })
        XCTAssertEqual(try evalEventCount("policy"), 1)
        XCTAssertEqual(try evalEventCount("redline"), 1)

        // 再 force 一次：同周红线不重复写
        clock.set(date(2026, 12, 21, 9, 0))
        _ = await runner.runIfDue(force: true)
        XCTAssertEqual(try evalEventCount("policy"), 1)
        XCTAssertEqual(try evalEventCount("redline"), 1)
    }

    // MARK: - 3. 连续两周闸门不过回退档位

    func testConsecutiveGateFailureFallsBackToLowerProfile() async throws {
        let key = weekKey(mondayNow)
        let currentWindow = ISOWeek.previousWeekWindow(containing: mondayNow, timeZone: tz)
        let prevWindow = ISOWeek.previousWeekWindow(
            containing: currentWindow.start.addingTimeInterval(-1), timeZone: tz
        )
        let prevKey = ISOWeek.key(for: prevWindow.start, timeZone: tz)
        try await appendProfile("w3", at: date(2026, 12, 14, 9, 0))
        let gate = GateReport(
            stage: .w3, week: prevKey, passed: false,
            checks: [GateCheck(key: "acceptance", label: "接受率 ≥80%", value: "0%", passed: false)],
            reason: "未过", generatedAt: Timestamp.string(from: prevWindow.end)
        )
        let prevCard = Scorecard(
            week: prevKey,
            windowStart: Timestamp.string(from: prevWindow.start, timeZone: tz),
            windowEnd: Timestamp.string(from: prevWindow.end, timeZone: tz),
            generatedAt: Timestamp.string(from: prevWindow.end, timeZone: tz),
            gate: gate
        )
        try await appendScorecard(prevCard, at: date(2026, 12, 14, 8, 5))
        for _ in 0..<5 {
            try await appendFeedback(.chatty, week: key, at: date(2026, 12, 17, 11, 0))
        }
        clock.set(mondayNow)
        let outcome = await runner.runIfDue(force: true)
        guard case .computed(let sent) = outcome.status else {
            return XCTFail("应为 computed：\(outcome.status)")
        }
        XCTAssertFalse(sent, "回退到 W2（不送报）→ 不写记分卡消息")
        let card = try XCTUnwrap(outcome.scorecard)
        XCTAssertEqual(card.gate?.passed, false)
        XCTAssertEqual(card.gate?.fallbackTo, .w2)
        XCTAssertEqual(try projector.evalProfile(), .w2)
        let profiles = try reader.readAll().filter { event in
            event.type == .system && SystemPayload(json: event.payload).op == "eval"
                && SystemPayload(json: event.payload).key == "profile"
        }
        let last = try XCTUnwrap(profiles.last)
        let value = try XCTUnwrap(SystemPayload(json: last.payload).value)
        XCTAssertEqual(value.string("reason"), "gate_failed_twice")
        XCTAssertEqual(value.string("stage"), "w2")
        XCTAssertEqual(try scorecardMessages().count, 0)
    }

    // MARK: - 4. W3+ 送报 / 静默顺延 / W2 不送报

    func testScorecardDeliveryOnlyAtW3PlusAndDefersInQuietHours() async throws {
        try await appendProfile("w3", at: date(2026, 12, 14, 9, 0))
        // 周一深夜静默时段（23:35）：算出记分卡但不发消息
        clock.set(date(2026, 12, 21, 23, 35))
        let quiet = await runner.runIfDue()
        guard case .computed(let quietSent) = quiet.status else {
            return XCTFail("应为 computed：\(quiet.status)")
        }
        XCTAssertFalse(quietSent)
        XCTAssertNil(try scorecardMessages().first)
        XCTAssertNotNil(try projector.scorecard())

        // 周二清晨 08:05（静默结束后的第一个清晨窗口）：补发
        clock.set(date(2026, 12, 22, 8, 5))
        let deferred = await runner.runIfDue()
        XCTAssertEqual(deferred.status, .alreadyDone(sent: true))
        XCTAssertEqual(try scorecardMessages().count, 1)
    }

    func testScorecardNotDeliveredAtW2() async throws {
        try await appendProfile("w2", at: date(2026, 12, 14, 9, 0))
        clock.set(mondayNow)
        let outcome = await runner.runIfDue()
        guard case .computed(let sent) = outcome.status else {
            return XCTFail("应为 computed：\(outcome.status)")
        }
        XCTAssertFalse(sent)
        XCTAssertEqual(try scorecardMessages().count, 0)
        XCTAssertNotNil(try projector.scorecard())
    }
}
