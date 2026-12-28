import XCTest
@testable import MangoZCore

/// P5.2：承诺墙读模型（`CommitmentBoard`）+ 投影读 API（`prospects()` / `armedWakes(prospectiveID:)` / `events()`）。
final class CommitmentBoardTests: XCTestCase {
    private var root: URL!
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-commitment-board-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func day(_ hour: Int, _ minute: Int, day: Int = 21) -> String {
        String(format: "2026-12-%02dT%02d:%02d:00.000+08:00", day, hour, minute)
    }

    private var now: Date { Timestamp.parse(day(12, 0))! }

    private func makeProjector(_ events: [LedgerEvent]) throws -> Projector {
        let projector = try Projector(databaseURL: root.appending(path: "db/\(UUID().uuidString).sqlite"))
        try projector.rebuild(from: events, clock: FixedClock(fixedDate))
        return projector
    }

    private func prospectEvent(
        _ seq: Int64, op: String, id: String, kind: String? = nil, title: String? = nil,
        dueAt: String? = nil, expireAt: String? = nil, note: String? = nil,
        at: String? = nil, source: EventSource = .user, originSeq: Int64? = nil
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: at ?? day(10, 0), type: .prospect, source: source, originSeq: originSeq,
            payload: ProspectPayload(
                op: op, id: id, kind: kind, title: title, dueAt: dueAt, expireAt: expireAt, note: note
            ).json
        )
    }

    private func wakeEvent(
        _ seq: Int64, op: String, id: String, prospectiveID: String,
        dueAt: String? = nil, reason: String? = nil
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: day(10, 0), type: .wake, source: .assistant,
            payload: WakePayload(
                op: op, id: id, prospectiveID: prospectiveID, source: "self_scheduled",
                because: "盯着 CI", check: "看 CI 跑完没有", dueAt: dueAt ?? day(13, 0),
                reason: reason
            ).json
        )
    }

    // MARK: - 分组与排序

    func testProjectorEventsBySeqReturnsOnlyRequestedSeqs() throws {
        let projector = try makeProjector([
            prospectEvent(1, op: "add", id: "p_a", kind: "promise", title: "甲", dueAt: day(14, 0)),
            prospectEvent(2, op: "add", id: "p_b", kind: "todo", title: "乙"),
            prospectEvent(3, op: "done", id: "p_a", at: day(11, 0)),
            prospectEvent(4, op: "add", id: "p_c", kind: "promise", title: "丙"),
        ])
        XCTAssertTrue(try projector.events(seqs: []).isEmpty)
        let subset = try projector.events(seqs: [1, 3, 4, 3, 999])
        XCTAssertEqual(subset.keys.sorted(), [1, 3, 4])
        XCTAssertEqual(subset[1]?.type, "prospect")
        XCTAssertEqual(subset[3]?.payload["op"]?.stringValue, "done")
        XCTAssertEqual(subset[4]?.ts, day(10, 0))
        // 与全表读取得到的同 seq 事件一致
        let all = Dictionary(uniqueKeysWithValues: try projector.events().map { ($0.seq, $0) })
        XCTAssertEqual(subset[1], all[1])
        XCTAssertEqual(subset[4], all[4])
    }

    func testOpenSortedByDueWithNilLastThenCreatedSeq() throws {
        let projector = try makeProjector([
            prospectEvent(1, op: "add", id: "p_late", kind: "promise", title: "交房租", dueAt: day(14, 0)),
            prospectEvent(2, op: "add", id: "p_b", kind: "promise", title: "乙", dueAt: day(11, 0)),
            prospectEvent(3, op: "add", id: "p_a", kind: "promise", title: "甲", dueAt: day(11, 0)),
            prospectEvent(4, op: "add", id: "p_nodue", kind: "todo", title: "买个杯子"),
        ])
        let board = try CommitmentBoard.build(projector: projector, now: now, timeZone: tz)
        XCTAssertEqual(board.open.map(\.id), ["p_b", "p_a", "p_late", "p_nodue"],
                       "due 升序、nil 最后、同 due 按 created_seq 升序")
        XCTAssertTrue(board.done.isEmpty)
        XCTAssertTrue(board.dropped.isEmpty)
        XCTAssertFalse(board.isEmpty)
        XCTAssertEqual(board.open.map(\.status), ["open", "open", "open", "open"])
    }

    func testOverdueFlagAndDueLabelInInjectedTimeZone() throws {
        let projector = try makeProjector([
            prospectEvent(1, op: "add", id: "p_late", kind: "promise", title: "交房租", dueAt: day(11, 0)),
            prospectEvent(2, op: "add", id: "p_future", kind: "promise", title: "取快递", dueAt: day(14, 0)),
            prospectEvent(3, op: "add", id: "p_nodue", kind: "todo", title: "买杯子"),
        ])
        let board = try CommitmentBoard.build(projector: projector, now: now, timeZone: tz)
        let cards = Dictionary(uniqueKeysWithValues: board.open.map { ($0.id, $0) })
        XCTAssertEqual(cards["p_late"]?.dueLabel, "12-21 11:00")
        XCTAssertEqual(cards["p_late"]?.isOverdue, true)
        XCTAssertEqual(cards["p_future"]?.dueLabel, "12-21 14:00")
        XCTAssertEqual(cards["p_future"]?.isOverdue, false)
        XCTAssertNil(cards["p_nodue"]?.dueLabel)
        XCTAssertNil(cards["p_nodue"]?.dueAt)
        XCTAssertEqual(cards["p_nodue"]?.isOverdue, false)
    }

    // MARK: - 自定唤醒 / 提醒 / 标签

    func testArmedWakeShowsNextWakeOnlyForThatProspect() throws {
        let projector = try makeProjector([
            prospectEvent(1, op: "add", id: "p_1", kind: "promise", title: "交房租", dueAt: day(14, 0)),
            wakeEvent(2, op: "schedule", id: "wk_1", prospectiveID: "p_1", dueAt: day(13, 0)),
            wakeEvent(3, op: "schedule", id: "wk_2", prospectiveID: "p_1", dueAt: day(12, 30)),
            wakeEvent(4, op: "cancel", id: "wk_2", prospectiveID: "p_1", reason: "rescheduled"),
            wakeEvent(5, op: "schedule", id: "wk_3", prospectiveID: "p_other", dueAt: day(12, 45)),
            wakeEvent(6, op: "schedule", id: "wk_4", prospectiveID: "p_1", dueAt: day(13, 30)),
        ])
        let board = try CommitmentBoard.build(projector: projector, now: now, timeZone: tz)
        let card = try XCTUnwrap(board.open.first)
        XCTAssertEqual(card.nextWakeAt, day(13, 0), "取该前瞻最早仍 armed 的那条")
        XCTAssertEqual(card.nextWakeLabel, "下次自醒 13:00")

        XCTAssertEqual(try projector.armedWakes(prospectiveID: "p_1").map(\.id), ["wk_1", "wk_4"])
        XCTAssertEqual(try projector.armedWakes(prospectiveID: "p_other").map(\.id), ["wk_3"])
        XCTAssertEqual(try projector.armedWakes(prospectiveID: "p_none"), [])
    }

    func testNoArmedWakeMeansNoNextWakeLabel() throws {
        let projector = try makeProjector([
            prospectEvent(1, op: "add", id: "p_1", kind: "promise", title: "交房租"),
            wakeEvent(2, op: "schedule", id: "wk_1", prospectiveID: "p_1", dueAt: day(13, 0)),
            wakeEvent(3, op: "cancel", id: "wk_1", prospectiveID: "p_1", reason: "prospect_closed"),
        ])
        let board = try CommitmentBoard.build(projector: projector, now: now, timeZone: tz)
        let card = try XCTUnwrap(board.open.first)
        XCTAssertNil(card.nextWakeAt)
        XCTAssertNil(card.nextWakeLabel)
    }

    func testRemindCountAndKindLabels() throws {
        let projector = try makeProjector([
            prospectEvent(1, op: "add", id: "p_promise", kind: "promise", title: "交房租", dueAt: day(14, 0)),
            prospectEvent(2, op: "add", id: "p_todo", kind: "todo", title: "买杯子"),
            prospectEvent(3, op: "add", id: "p_other", kind: "habit", title: "早睡"),
            prospectEvent(4, op: "remind", id: "p_promise"),
            prospectEvent(5, op: "remind", id: "p_promise"),
        ])
        let board = try CommitmentBoard.build(projector: projector, now: now, timeZone: tz)
        let cards = Dictionary(uniqueKeysWithValues: board.open.map { ($0.id, $0) })
        XCTAssertEqual(cards["p_promise"]?.kindLabel, "她许给你")
        XCTAssertEqual(cards["p_todo"]?.kindLabel, "你许给自己")
        XCTAssertEqual(cards["p_other"]?.kindLabel, "habit", "其它 kind 原样")
        XCTAssertEqual(cards["p_promise"]?.remindCount, 2)
        XCTAssertEqual(cards["p_promise"]?.remindLabel, "已提醒 2 次")
        XCTAssertEqual(cards["p_todo"]?.remindCount, 0)
        XCTAssertEqual(cards["p_todo"]?.remindLabel, "已提醒 0 次")
    }

    func testSourceSeqLabelAndCreatedDay() throws {
        let projector = try makeProjector([
            prospectEvent(1, op: "add", id: "p_1", kind: "promise", title: "交房租",
                          at: day(10, 0, day: 21)),
            prospectEvent(2, op: "add", id: "p_2", kind: "promise", title: "取快递",
                          at: day(9, 0, day: 20), originSeq: 10),
        ])
        let board = try CommitmentBoard.build(projector: projector, now: now, timeZone: tz)
        let cards = Dictionary(uniqueKeysWithValues: board.open.map { ($0.id, $0) })
        XCTAssertEqual(cards["p_1"]?.sourceSeq, 1, "无 origin_seq 回落 add 事件的 seq")
        XCTAssertEqual(cards["p_1"]?.sourceLabel, "来源 seq 1")
        XCTAssertEqual(cards["p_1"]?.createdSeq, 1)
        XCTAssertEqual(cards["p_1"]?.createdDay, "12-21")
        XCTAssertEqual(cards["p_2"]?.sourceSeq, 10, "wake_schedule 新建的前瞻用 origin_seq 溯源")
        XCTAssertEqual(cards["p_2"]?.sourceLabel, "来源 seq 10")
        XCTAssertEqual(cards["p_2"]?.createdSeq, 2)
        XCTAssertEqual(cards["p_2"]?.createdDay, "12-20")
    }

    // MARK: - 已兑现 / 已放弃

    func testDoneCardHasReceiptSeqAndDuration() throws {
        let projector = try makeProjector([
            prospectEvent(1, op: "add", id: "p_done", kind: "promise", title: "发周报", at: day(10, 0)),
            prospectEvent(2, op: "done", id: "p_done", at: day(10, 45)),
        ])
        let board = try CommitmentBoard.build(projector: projector, now: now, timeZone: tz)
        XCTAssertTrue(board.open.isEmpty)
        XCTAssertTrue(board.dropped.isEmpty)
        let card = try XCTUnwrap(board.done.first)
        XCTAssertEqual(card.id, "p_done")
        XCTAssertEqual(card.status, "done")
        XCTAssertEqual(card.closedSeq, 2)
        XCTAssertEqual(card.durationMinutes, 45)
        XCTAssertEqual(card.closedLabel, "回执 seq 2 · 用时 45 分钟")
        XCTAssertNil(card.nextWakeLabel)
        XCTAssertNil(card.note)
        XCTAssertFalse(card.isOverdue)
    }

    func testDoneCardsSortedByClosedSeqDescending() throws {
        let projector = try makeProjector([
            prospectEvent(1, op: "add", id: "p_first", kind: "promise", title: "甲"),
            prospectEvent(2, op: "add", id: "p_second", kind: "promise", title: "乙"),
            prospectEvent(3, op: "done", id: "p_first", at: day(10, 10)),
            prospectEvent(4, op: "done", id: "p_second", at: day(10, 20)),
        ])
        let board = try CommitmentBoard.build(projector: projector, now: now, timeZone: tz)
        XCTAssertEqual(board.done.map(\.id), ["p_second", "p_first"])
    }

    func testDroppedAndExpiredCardsCarryReceiptNoteAndOrder() throws {
        let projector = try makeProjector([
            prospectEvent(1, op: "add", id: "p_a", kind: "promise", title: "甲", at: day(10, 0)),
            prospectEvent(2, op: "add", id: "p_b", kind: "promise", title: "乙", at: day(10, 5)),
            prospectEvent(3, op: "dropped", id: "p_a", note: "用不到了", at: day(10, 20)),
            prospectEvent(4, op: "expire", id: "p_b", at: day(10, 30)),
            prospectEvent(5, op: "add", id: "p_c", kind: "promise", title: "丙", at: day(10, 40)),
            prospectEvent(6, op: "dropped", id: "p_c", at: day(10, 50)),
        ])
        let board = try CommitmentBoard.build(projector: projector, now: now, timeZone: tz)
        XCTAssertTrue(board.open.isEmpty)
        XCTAssertEqual(board.dropped.map(\.id), ["p_c", "p_b", "p_a"], "closed_seq 降序")

        let cards = Dictionary(uniqueKeysWithValues: board.dropped.map { ($0.id, $0) })
        XCTAssertEqual(cards["p_a"]?.status, "dropped")
        XCTAssertEqual(cards["p_a"]?.closedSeq, 3)
        XCTAssertEqual(cards["p_a"]?.closedLabel, "回执 seq 3")
        XCTAssertEqual(cards["p_a"]?.note, "用不到了")
        XCTAssertNil(cards["p_a"]?.durationMinutes)
        XCTAssertEqual(cards["p_b"]?.status, "expired")
        XCTAssertEqual(cards["p_b"]?.closedLabel, "回执 seq 4")
        XCTAssertNil(cards["p_b"]?.note)
        XCTAssertEqual(cards["p_c"]?.closedLabel, "回执 seq 6")
        XCTAssertNil(cards["p_c"]?.note, "没有 note 不留空串")
    }

    // MARK: - 空表 / 确定性 / 读 API

    func testEmptyBoard() throws {
        let projector = try makeProjector([])
        let board = try CommitmentBoard.build(projector: projector, now: now, timeZone: tz)
        XCTAssertTrue(board.open.isEmpty)
        XCTAssertTrue(board.done.isEmpty)
        XCTAssertTrue(board.dropped.isEmpty)
        XCTAssertTrue(board.isEmpty)
    }

    func testBuildIsDeterministic() throws {
        let projector = try makeProjector([
            prospectEvent(1, op: "add", id: "p_1", kind: "promise", title: "交房租", dueAt: day(14, 0)),
            prospectEvent(2, op: "add", id: "p_2", kind: "todo", title: "买杯子", dueAt: day(11, 0)),
            prospectEvent(3, op: "done", id: "p_2", at: day(10, 30)),
            wakeEvent(4, op: "schedule", id: "wk_1", prospectiveID: "p_1", dueAt: day(13, 0)),
        ])
        let first = try CommitmentBoard.build(projector: projector, now: now, timeZone: tz)
        let second = try CommitmentBoard.build(projector: projector, now: now, timeZone: tz)
        XCTAssertEqual(first, second)
    }

    func testRescheduleChangesDueAndSortOrder() throws {
        let projector = try makeProjector([
            prospectEvent(1, op: "add", id: "p_a", kind: "promise", title: "甲", dueAt: day(11, 0)),
            prospectEvent(2, op: "add", id: "p_b", kind: "promise", title: "乙", dueAt: day(12, 0)),
            prospectEvent(3, op: "reschedule", id: "p_a", dueAt: day(15, 0)),
        ])
        let board = try CommitmentBoard.build(projector: projector, now: now, timeZone: tz)
        XCTAssertEqual(board.open.map(\.id), ["p_b", "p_a"], "改期后按新 due 重排")
        let cards = Dictionary(uniqueKeysWithValues: board.open.map { ($0.id, $0) })
        XCTAssertEqual(cards["p_a"]?.dueLabel, "12-21 15:00")
        XCTAssertEqual(cards["p_a"]?.isOverdue, false)
        XCTAssertEqual(cards["p_a"]?.dueAt, day(15, 0))
        XCTAssertEqual(cards["p_a"]?.closedSeq, nil)
    }

    func testProjectorReadAPIsForProspectsAndEvents() throws {
        let projector = try makeProjector([
            prospectEvent(1, op: "add", id: "p_1", kind: "promise", title: "交房租",
                          dueAt: day(14, 0), expireAt: day(20, 0), at: day(10, 0)),
            prospectEvent(2, op: "remind", id: "p_1", at: day(10, 10)),
            prospectEvent(3, op: "done", id: "p_1", at: day(10, 20)),
        ])
        let prospects = try projector.prospects()
        XCTAssertEqual(prospects.map(\.id), ["p_1"])
        let p = try XCTUnwrap(prospects.first)
        XCTAssertEqual(p.kind, "promise")
        XCTAssertEqual(p.title, "交房租")
        XCTAssertEqual(p.dueAt, day(14, 0))
        XCTAssertEqual(p.expireAt, day(20, 0))
        XCTAssertEqual(p.status, "done")
        XCTAssertEqual(p.remindCount, 1)
        XCTAssertEqual(p.sourceSeq, 1)
        XCTAssertEqual(p.createdSeq, 1)
        XCTAssertEqual(p.closedSeq, 3)
        XCTAssertEqual(p.updatedSeq, 3)

        let events = try projector.events()
        XCTAssertEqual(events.map(\.seq), [1, 2, 3], "事件表按 seq 升序")
        XCTAssertEqual(events[0].type, "prospect")
        XCTAssertEqual(events[0].ts, day(10, 0))
        XCTAssertEqual(events[0].payload["op"]?.stringValue, "add")
        XCTAssertEqual(events[0].payload["title"]?.stringValue, "交房租")
    }
}
