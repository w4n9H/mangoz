import XCTest
@testable import MangoZCore

/// P11：叙事层「自记」读模型（`SelfNotesBoard`）——open / 最近收起分组、排序、时间与状态标签。
final class SelfNotesBoardTests: XCTestCase {
    private var root: URL!
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-self-notes-board-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func date(_ iso: String) -> Date {
        guard let parsed = Timestamp.parse(iso) else {
            fatalError("bad iso \(iso)")
        }
        return parsed
    }

    private func makeProjector(_ events: [LedgerEvent]) throws -> Projector {
        let projector = try Projector(databaseURL: root.appending(path: "db/\(UUID().uuidString).sqlite"))
        try projector.rebuild(from: events, clock: FixedClock(fixedDate))
        return projector
    }

    private func noteAdd(
        _ seq: Int64, id: String, kind: String = "say", text: String,
        at: String, expireAt: String, sourceSeqs: [Int64] = []
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: at, type: .selfNote, source: .assistant,
            payload: SelfNotePayload(
                op: "add", id: id, kind: kind, text: text,
                sourceSeqs: sourceSeqs, expireAt: expireAt
            ).json
        )
    }

    private func noteClose(
        _ seq: Int64, id: String, reason: String, at: String
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: at, type: .selfNote, source: .assistant,
            payload: SelfNotePayload(op: "close", id: id, reason: reason).json
        )
    }

    func testBuildSplitsOpenAndClosedWithLabels() throws {
        let events = [
            noteAdd(
                1, id: "sn_say", kind: "say", text: "想问他中午吃啥",
                at: "2026-12-29T10:30:00.000+08:00",
                expireAt: "2026-12-30T10:30:00.000+08:00", sourceSeqs: [1]
            ),
            noteAdd(
                2, id: "sn_follow", kind: "followup", text: "想说昨天那个方案",
                at: "2026-12-29T09:00:00.000+08:00",
                expireAt: "2026-12-30T09:00:00.000+08:00"
            ),
            noteAdd(
                3, id: "sn_look", kind: "look", text: "查一下 CI 为啥红了",
                at: "2026-12-29T08:00:00.000+08:00",
                expireAt: "2026-12-29T09:00:00.000+08:00"
            ),
            noteAdd(
                4, id: "sn_drop", kind: "say", text: "念头没了",
                at: "2026-12-29T09:10:00.000+08:00",
                expireAt: "2026-12-30T09:10:00.000+08:00"
            ),
            noteClose(5, id: "sn_follow", reason: "spoken", at: "2026-12-29T09:40:00.000+08:00"),
            noteClose(6, id: "sn_drop", reason: "dropped", at: "2026-12-29T09:20:00.000+08:00"),
        ]
        let projector = try makeProjector(events)
        let board = try SelfNotesBoard.build(
            projector: projector, now: date("2026-12-29T11:00:00+08:00"), timeZone: tz
        )
        XCTAssertEqual(board.open.map(\.id), ["sn_say"])
        let say = try XCTUnwrap(board.open.first)
        XCTAssertEqual(say.kindLabel, "想说的话")
        XCTAssertEqual(say.text, "想问他中午吃啥")
        XCTAssertNil(say.statusLabel)
        XCTAssertEqual(say.createdLabel, "10:30")
        XCTAssertEqual(say.expireLabel, "12月30日 10:30 过期")
        XCTAssertEqual(say.sourceLabel, "来源 seq 1")
        XCTAssertTrue(say.isOpen)

        XCTAssertEqual(board.closed.map(\.id), ["sn_drop", "sn_follow", "sn_look"],
                       "终态按 updated_seq 倒序（新收起的在前）")
        let drop = board.closed[0]
        XCTAssertEqual(drop.kindLabel, "想说的话")
        XCTAssertEqual(drop.statusLabel, "自己收起")
        XCTAssertNil(drop.expireLabel)
        XCTAssertFalse(drop.isOpen)
        let follow = board.closed[1]
        XCTAssertEqual(follow.kindLabel, "回头聊")
        XCTAssertEqual(follow.statusLabel, "已说出")
        let look = board.closed[2]
        XCTAssertEqual(look.kindLabel, "想先查")
        XCTAssertEqual(look.statusLabel, "已过期", "open 但 expire_at 已过 → 终态按已过期展示")
    }

    func testOpenSortedByExpiryAscendingAndSameDayExpireLabel() throws {
        let events = [
            noteAdd(
                1, id: "sn_late", kind: "say", text: "晚点过期",
                at: "2026-12-29T10:00:00.000+08:00",
                expireAt: "2026-12-29T13:00:00.000+08:00"
            ),
            noteAdd(
                2, id: "sn_early", kind: "say", text: "先过期",
                at: "2026-12-29T10:05:00.000+08:00",
                expireAt: "2026-12-29T11:30:00.000+08:00"
            ),
        ]
        let projector = try makeProjector(events)
        let board = try SelfNotesBoard.build(
            projector: projector, now: date("2026-12-29T11:00:00+08:00"), timeZone: tz
        )
        XCTAssertEqual(board.closed.map(\.id), [])
        XCTAssertEqual(board.open.map(\.id), ["sn_early", "sn_late"])
        XCTAssertEqual(board.open[0].expireLabel, "11:30 过期")
        XCTAssertEqual(board.open[0].createdLabel, "10:05")
        XCTAssertEqual(board.open[1].expireLabel, "13:00 过期")
    }

    func testClosedCappedAtLimitNewestFirst() throws {
        var events: [LedgerEvent] = []
        for i in 0..<12 {
            events.append(noteAdd(
                Int64(i + 1), id: String(format: "sn_%02d", i), text: "念头 \(i)",
                at: String(format: "2026-12-29T08:%02d:00.000+08:00", i),
                expireAt: "2026-12-29T08:59:00.000+08:00"
            ))
        }
        let projector = try makeProjector(events)
        let board = try SelfNotesBoard.build(
            projector: projector, now: date("2026-12-29T11:00:00+08:00"), timeZone: tz
        )
        XCTAssertTrue(board.open.isEmpty)
        XCTAssertEqual(board.closed.count, SelfNotesBoard.closedLimit)
        XCTAssertEqual(board.closed.first?.id, "sn_11")
        XCTAssertEqual(board.closed.last?.id, "sn_02")
    }

    func testEmptyBoard() throws {
        let projector = try makeProjector([])
        let board = try SelfNotesBoard.build(
            projector: projector, now: date("2026-12-29T11:00:00+08:00"), timeZone: tz
        )
        XCTAssertTrue(board.isEmpty)
        XCTAssertTrue(board.open.isEmpty)
        XCTAssertTrue(board.closed.isEmpty)
    }
}
