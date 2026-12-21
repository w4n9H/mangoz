import XCTest
@testable import MangoZCore

/// P6.1：待审 / 修订历史读模型（`RevisionBoard`）与 7 天过期判定（`RevisionSweep`，纯函数层）。
final class RevisionBoardTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    private func date(_ iso: String) -> Date {
        guard let parsed = Timestamp.parse(iso) else { fatalError("bad iso \(iso)") }
        return parsed
    }

    private func proposal(
        _ id: String, tool: String, args: JSONValue = .object([:]),
        evidence: [Int64] = [12], status: String = "proposed",
        createdSeq: Int64, decidedSeq: Int64? = nil
    ) -> ProjectedGrowthProposal {
        ProjectedGrowthProposal(
            id: id, tool: tool, args: args, evidence: evidence,
            status: status, createdSeq: createdSeq, decidedSeq: decidedSeq
        )
    }

    private func growthEvent(
        _ seq: Int64, _ ts: String, op: String, tool: String,
        reason: String? = nil, proposalID: String = ""
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts, type: .growth, source: .assistant,
            payload: GrowthPayload(op: op, tool: tool, proposalID: proposalID, reason: reason).json
        )
    }

    private func growthPropose(_ seq: Int64, _ ts: String, tool: String, proposalID: String) -> LedgerEvent {
        growthEvent(seq, ts, op: "propose", tool: tool, proposalID: proposalID)
    }

    private func approval(
        _ seq: Int64, tool: String, callSeq: Int64, status: String = "requested",
        id: String? = nil
    ) -> ProjectedApproval {
        ProjectedApproval(
            id: id ?? "appr_\(seq)", tool: tool, callSeq: callSeq, status: status,
            preview: ApprovalPreview(title: "标题", lines: [], effect: "write", note: ""),
            expiresAt: "2026-12-21T10:30:00.000+08:00", requestedSeq: seq
        )
    }

    // MARK: - 1. pending / history 过滤与排序

    func testPendingOnlyProposedSortedByCreatedSeqAsc() {
        let proposals = [
            proposal("p3", tool: "style.note", args: .object(["trait": .string("短")]), createdSeq: 30),
            proposal("p1", tool: "procedural.learn", args: .object(["name": .string("查日志三步")]), createdSeq: 10),
            proposal("p2", tool: "style.note", args: .object(["trait": .string("旧")]), status: "accepted", createdSeq: 20, decidedSeq: 40),
            proposal("p4", tool: "prospective.add", args: .object(["title": .string("交房租")]), status: "rejected", createdSeq: 25, decidedSeq: 35),
        ]
        let board = RevisionBoard.build(
            proposals: proposals, approvals: [], events: [],
            now: date("2026-12-21T12:00:00.000+08:00"), timeZone: tz
        )
        XCTAssertEqual(board.pending.map(\.id), ["p1", "p3"])
        XCTAssertEqual(board.pendingCount, 2)
        XCTAssertEqual(board.history.map(\.id), ["p2", "p4"])
        XCTAssertFalse(board.isFrozen)
        XCTAssertTrue(board.pending.allSatisfy { !$0.hasOpenCard })
    }

    func testSummaryAndLabelPerTool() {
        let cases: [(String, JSONValue, String, String)] = [
            ("style.note", .object(["trait": .string("回复简短"), "note": .string("默认一两句")]), "风格", "记下一条默契：回复简短"),
            ("procedural.learn", .object(["name": .string("查日志三步")]), "程序", "学到一个做法：查日志三步"),
            ("prospective.add", .object(["title": .string("周五交房租")]), "承诺", "记住承诺：周五交房租"),
            ("relationship.propose", .object(["name": .string("阿哲"), "rel": .string("朋友")]), "关系", "记住关系：阿哲"),
            ("user_model.propose", .object(["topic": .string("习惯"), "statement": .string("喜欢短回复")]), "用户模型", "记下关于你：习惯"),
            ("unknown.tool", .object([:]), "unknown.tool", "unknown.tool"),
        ]
        for (tool, args, label, summary) in cases {
            let row = RevisionBoard.build(
                proposals: [proposal("gp_1", tool: tool, args: args, createdSeq: 1)],
                approvals: [], events: [],
                now: date("2026-12-21T12:00:00.000+08:00"), timeZone: tz
            ).pending.first
            XCTAssertEqual(row?.label, label, tool)
            XCTAssertEqual(row?.summary, summary, tool)
            XCTAssertEqual(row?.tool, tool)
        }
    }

    // MARK: - 2. hasOpenCard

    func testHasOpenCardOnlyWhenMatchingRequestedConfirmCard() {
        let pending = proposal("gp_50", tool: "prospective.add", args: .object(["title": .string("交房租")]), createdSeq: 50)
        let now = date("2026-12-21T12:00:00.000+08:00")

        let open = RevisionBoard.build(
            proposals: [pending],
            approvals: [approval(61, tool: "prospective.add", callSeq: 50)],
            events: [], now: now, timeZone: tz
        )
        XCTAssertTrue(open.pending[0].hasOpenCard)

        let wrongTool = RevisionBoard.build(
            proposals: [pending],
            approvals: [approval(61, tool: "user_model.propose", callSeq: 50)],
            events: [], now: now, timeZone: tz
        )
        XCTAssertFalse(wrongTool.pending[0].hasOpenCard)

        let wrongCall = RevisionBoard.build(
            proposals: [pending],
            approvals: [approval(61, tool: "prospective.add", callSeq: 51)],
            events: [], now: now, timeZone: tz
        )
        XCTAssertFalse(wrongCall.pending[0].hasOpenCard)

        let decidedCard = RevisionBoard.build(
            proposals: [pending],
            approvals: [approval(61, tool: "prospective.add", callSeq: 50, status: "approved")],
            events: [], now: now, timeZone: tz
        )
        XCTAssertFalse(decidedCard.pending[0].hasOpenCard)

        // 夜间提案 gp_<entityID> 没有对应确认卡
        let nightly = proposal("gp_ep_0001", tool: "style.note", createdSeq: 50)
        let board = RevisionBoard.build(
            proposals: [nightly],
            approvals: [approval(61, tool: "style.note", callSeq: 50)],
            events: [], now: now, timeZone: tz
        )
        XCTAssertFalse(board.pending[0].hasOpenCard)
    }

    // MARK: - 3. 修订历史排序 / 截断 / 原因

    func testHistorySortedByDecidedSeqDescLimitedToTwenty() {
        var proposals: [ProjectedGrowthProposal] = []
        var events: [LedgerEvent] = []
        let base = "2026-12-21T10:00:00.000+08:00"
        for i in 0..<22 {
            let created = Int64(i + 1)
            let decided = Int64(100 + i)
            let id = "p\(i)"
            let status = i % 2 == 0 ? "accepted" : "rejected"
            proposals.append(proposal(
                id, tool: "style.note", args: .object(["trait": .string("t\(i)")]),
                status: status, createdSeq: created, decidedSeq: decided
            ))
            events.append(growthPropose(created, base, tool: "style.note", proposalID: id))
            let op = status == "accepted" ? "apply" : "reject"
            var payload = GrowthPayload(op: op, tool: "style.note", proposalID: id)
            if status == "rejected" { payload.reason = "user_rejected" }
            events.append(LedgerEvent(
                seq: decided, ts: base, type: .growth, source: .user, payload: payload.json
            ))
        }
        // 再混一条 pending 不应出现在 history
        proposals.append(proposal("pending", tool: "style.note", createdSeq: 1))

        let board = RevisionBoard.build(
            proposals: proposals, approvals: [], events: events,
            now: date("2026-12-21T12:00:00.000+08:00"), timeZone: tz
        )
        XCTAssertEqual(board.history.count, 20)
        XCTAssertEqual(board.history.compactMap(\.decidedSeq), (102...121).reversed().map { Int64($0) })
        XCTAssertEqual(board.history.first?.id, "p21")
        XCTAssertEqual(board.history.first?.decidedReason, "user_rejected")
        XCTAssertNil(board.history.first(where: { $0.id == "p20" })?.decidedReason)
        XCTAssertEqual(board.pending.map(\.id), ["pending"])
        // 接受率按全部已决（含 21 条 rejected / 1 等；不看 20 条截断）
        XCTAssertEqual(board.acceptanceRate ?? -1, 11.0 / 22.0, accuracy: 0.0001)
    }

    func testHistoryExpiredReasonAndUnorderedInput() {
        let base = "2026-12-21T10:00:00.000+08:00"
        let events = [
            growthPropose(5, base, tool: "user_model.propose", proposalID: "gp_1"),
            growthEvent(9, base, op: "reject", tool: "user_model.propose", reason: "expired", proposalID: "gp_1"),
            growthPropose(2, base, tool: "user_model.propose", proposalID: "gp_2"),
            growthEvent(9, "2026-12-21T10:05:00.000+08:00", op: "apply", tool: "user_model.propose", proposalID: "gp_2"),
        ]
        let proposals = [
            proposal("gp_1", tool: "user_model.propose", status: "expired", createdSeq: 5, decidedSeq: 9),
            proposal("gp_2", tool: "user_model.propose", status: "accepted", createdSeq: 2, decidedSeq: 9),
        ]
        let board = RevisionBoard.build(
            proposals: proposals, approvals: [], events: events,
            now: date("2026-12-21T12:00:00.000+08:00"), timeZone: tz
        )
        XCTAssertEqual(board.history.map(\.status), ["expired", "accepted"]) // 同 decidedSeq 按 id？等序保留输入顺序
        XCTAssertEqual(board.history[0].decidedReason, "expired")
        XCTAssertNil(board.history[1].decidedReason)
    }

    // MARK: - 4. 年龄 / 冻结 / 接受率

    func testAgeDaysAndCreatedAtFromEventTimestamp() {
        let now = date("2026-12-21T12:00:00.000+08:00")
        let events = [
            growthPropose(10, "2026-12-18T10:00:00.000+08:00", tool: "style.note", proposalID: "p10"),
            growthPropose(11, "2026-12-21T13:00:00.000+08:00", tool: "style.note", proposalID: "p11"),
        ]
        let board = RevisionBoard.build(
            proposals: [
                proposal("p10", tool: "style.note", createdSeq: 10),
                proposal("p11", tool: "style.note", createdSeq: 11),
                proposal("p12", tool: "style.note", createdSeq: 99), // 无对应事件
            ],
            approvals: [], events: events, now: now, timeZone: tz
        )
        XCTAssertEqual(board.pending[0].ageDays, 3)
        XCTAssertEqual(board.pending[0].createdAt, "2026-12-18T10:00:00.000+08:00")
        XCTAssertEqual(board.pending[1].ageDays, 0) // 未来时间不为负
        XCTAssertEqual(board.pending[2].ageDays, 0)
        XCTAssertNil(board.pending[2].createdAt)
    }

    func testAcceptanceRateAndFrozenState() {
        let now = date("2026-12-21T12:00:00.000+08:00")
        let events = [
            growthEvent(1, "2026-12-21T09:00:00.000+08:00", op: "freeze", tool: "growth.freeze"),
        ]
        let accepted = proposal("a", tool: "style.note", status: "accepted", createdSeq: 1, decidedSeq: 2)
        let rejected = proposal("b", tool: "style.note", status: "rejected", createdSeq: 2, decidedSeq: 3)
        let expired = proposal("c", tool: "style.note", status: "expired", createdSeq: 3, decidedSeq: 4)
        let pending = proposal("d", tool: "style.note", status: "proposed", createdSeq: 4)
        let board = RevisionBoard.build(
            proposals: [accepted, rejected, expired, pending],
            approvals: [], events: events, now: now, timeZone: tz
        )
        XCTAssertTrue(board.isFrozen)
        XCTAssertEqual(board.acceptanceRate ?? -1, 1.0 / 3.0, accuracy: 0.0001)
        let onlyPending = RevisionBoard.build(
            proposals: [pending], approvals: [], events: [], now: now, timeZone: tz
        )
        XCTAssertFalse(onlyPending.isFrozen)
        XCTAssertNil(onlyPending.acceptanceRate)
    }

    // MARK: - 5. 7 天过期扫描

    func testRevisionSweepExpiredBoundaryAndIdempotent() {
        let base = "2026-12-15T10:00:00.000+08:00" // created
        let now = date("2026-12-22T10:00:00.000+08:00") // 正好 7 天后
        let proposals = [
            proposal("p1", tool: "style.note", status: "proposed", createdSeq: 1),
            proposal("p2", tool: "style.note", status: "proposed", createdSeq: 2),
            proposal("p3", tool: "style.note", status: "proposed", createdSeq: 3),
            proposal("p4", tool: "style.note", status: "accepted", createdSeq: 4, decidedSeq: 9),
            proposal("p5", tool: "style.note", status: "rejected", createdSeq: 5, decidedSeq: 9),
            proposal("p6", tool: "style.note", status: "expired", createdSeq: 6, decidedSeq: 9),
        ]
        let createdTs: [Int64: Date] = [
            1: date(base),                                 // 整 7 天 → 过期
            2: date("2026-12-15T10:00:01.000+08:00"),      // 6d23h59m59s → 不动
            3: date(base),
            4: date(base),
            5: date(base),
            6: date(base),
        ]
        XCTAssertEqual(
            RevisionSweep.expiredIDs(proposals: proposals, createdEventTs: createdTs, now: now),
            ["p1", "p3"]
        )
        // p3 缺 ts；再补一条更早的
        var withMissing = createdTs
        withMissing.removeValue(forKey: 3)
        XCTAssertEqual(
            RevisionSweep.expiredIDs(proposals: proposals, createdEventTs: withMissing, now: now),
            ["p1"]
        )
        // 过一秒 p2 也过期；已 accepted / rejected / expired 永不再标
        let later = now.addingTimeInterval(1)
        XCTAssertEqual(
            RevisionSweep.expiredIDs(proposals: proposals, createdEventTs: createdTs, now: later),
            ["p1", "p2", "p3"]
        )
        // 结果按 createdSeq 升序
        let unordered = [proposals[2], proposals[0]]
        XCTAssertEqual(
            RevisionSweep.expiredIDs(proposals: unordered, createdEventTs: createdTs, now: now),
            ["p1", "p3"]
        )
        XCTAssertEqual(RevisionSweep.expiredProposalDays, 7)
    }
}
