import XCTest
@testable import MangoZCore

/// P6.1：提问台账读模型（`QuestionLedger`：问题 / 状态 / 回答 / 去重 / 日预算计数）。
final class QuestionLedgerTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    private func date(_ iso: String) -> Date {
        guard let parsed = Timestamp.parse(iso) else { fatalError("bad iso \(iso)") }
        return parsed
    }

    private func toolCall(
        _ seq: Int64, _ ts: String, tool: String, question: String, options: [String] = []
    ) -> LedgerEvent {
        let args: JSONValue = .object([
            "question": .string(question),
            "options": options.isEmpty ? .null : .array(options.map { .string($0) }),
        ])
        return LedgerEvent(
            seq: seq, ts: ts, type: .toolCall, source: .assistant,
            payload: ToolCallPayload(
                callID: "call_\(seq)", tool: tool, args: args, effect: .write, gate: .auto
            ).json
        )
    }

    private func approval(
        _ seq: Int64, _ ts: String, id: String, callSeq: Int64,
        question: String, options: [String], status: ApprovalStatus,
        decidedSeq: Int64? = nil
    ) -> LedgerEvent {
        let payload = ApprovalPayload(
            id: id, callID: "call_\(callSeq)", callSeq: callSeq, tool: "ask",
            preview: ApprovalPreview(title: question, lines: options, effect: "ask", note: ""),
            status: status, expiresAt: "2026-12-21T10:30:00.000+08:00",
            decidedSeq: decidedSeq
        )
        return LedgerEvent(seq: seq, ts: ts, type: .approval, source: .tool, payload: payload.json)
    }

    private func userMessage(_ seq: Int64, _ ts: String, _ text: String, askId: String? = nil) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts, type: .userMessage, source: .user,
            payload: UserMessagePayload(text: text, channel: "m", askId: askId).json
        )
    }

    private var fixture: [LedgerEvent] {
        [
            // question_ask → 已回答
            toolCall(10, "2026-12-21T09:00:00.000+08:00", tool: "question_ask", question: "周末想去哪？", options: ["爬山", "在家"]),
            approval(11, "2026-12-21T09:00:01.000+08:00", id: "appr_1", callSeq: 10,
                     question: "周末想去哪？", options: ["爬山", "在家"], status: .requested),
            userMessage(12, "2026-12-21T09:05:00.000+08:00", "在家", askId: "appr_1"),
            approval(13, "2026-12-21T09:05:01.000+08:00", id: "appr_1", callSeq: 10,
                     question: "周末想去哪？", options: ["爬山", "在家"], status: .answered, decidedSeq: 13),
            // 普通 ask → 待答
            toolCall(20, "2026-12-21T10:00:00.000+08:00", tool: "ask", question: "猫还是狗？", options: ["猫", "狗"]),
            approval(21, "2026-12-21T10:00:01.000+08:00", id: "appr_2", callSeq: 20,
                     question: "猫还是狗？", options: ["猫", "狗"], status: .requested),
            // question_ask → 已过期
            toolCall(30, "2026-12-20T10:00:00.000+08:00", tool: "question_ask", question: "吃了吗？"),
            approval(31, "2026-12-20T10:00:01.000+08:00", id: "appr_3", callSeq: 30,
                     question: "吃了吗？", options: [], status: .expired, decidedSeq: 31),
        ]
    }

    // MARK: - 1. 行重建

    func testRowsRebuildQuestionStateAndAnswer() {
        let rows = QuestionLedger.rows(events: fixture)
        XCTAssertEqual(rows.map(\.id), ["appr_1", "appr_2", "appr_3"])
        XCTAssertEqual(rows.map(\.askedSeq), [11, 21, 31])
        XCTAssertEqual(rows.map(\.state), [.answered, .pending, .expired])
        XCTAssertEqual(rows.map(\.stateLabel), ["已回答", "待答", "已过期"])

        let answered = rows[0]
        XCTAssertEqual(answered.tool, "question_ask")
        XCTAssertEqual(answered.question, "周末想去哪？")
        XCTAssertEqual(answered.options, ["爬山", "在家"])
        XCTAssertEqual(answered.answer, "在家")
        XCTAssertEqual(answered.answerSummary, "在家")
        XCTAssertEqual(answered.answeredSeq, 12)
        XCTAssertEqual(answered.callSeq, 10)
        XCTAssertEqual(answered.askedAt, "2026-12-21T09:00:01.000+08:00")

        let pending = rows[1]
        XCTAssertEqual(pending.tool, "ask")
        XCTAssertEqual(pending.question, "猫还是狗？")
        XCTAssertEqual(pending.options, ["猫", "狗"])
        XCTAssertNil(pending.answer)
        XCTAssertNil(pending.answerSummary)
        XCTAssertNil(pending.answeredSeq)

        let expired = rows[2]
        XCTAssertEqual(expired.tool, "question_ask")
        XCTAssertEqual(expired.state, .expired)
        XCTAssertNil(expired.answer)
    }

    func testRowsToleratesMissingToolCallAndOrdersByAskedSeq() {
        let events = [
            approval(50, "2026-12-21T11:00:00.000+08:00", id: "appr_b", callSeq: 999,
                     question: "没有对应 tool_call？", options: [], status: .requested),
            approval(40, "2026-12-21T10:00:00.000+08:00", id: "appr_a", callSeq: 998,
                     question: "更早", options: [], status: .requested),
        ]
        let rows = QuestionLedger.rows(events: events)
        XCTAssertEqual(rows.map(\.id), ["appr_a", "appr_b"])
        XCTAssertTrue(rows.allSatisfy { $0.tool == "ask" })
        XCTAssertEqual(QuestionLedger.rows(events: []), [])
    }

    // MARK: - 2. 答案截断

    func testAnswerSummaryTruncatesToFortyCharacters() {
        let long = String(repeating: "答", count: 50)
        let events = [
            toolCall(1, "2026-12-21T09:00:00.000+08:00", tool: "question_ask", question: "说点什么？"),
            approval(2, "2026-12-21T09:00:01.000+08:00", id: "appr_long", callSeq: 1,
                     question: "说点什么？", options: [], status: .requested),
            userMessage(3, "2026-12-21T09:01:00.000+08:00", long, askId: "appr_long"),
            approval(4, "2026-12-21T09:01:01.000+08:00", id: "appr_long", callSeq: 1,
                     question: "说点什么？", options: [], status: .answered, decidedSeq: 4),
        ]
        let row = QuestionLedger.rows(events: events).first
        XCTAssertEqual(row?.answer, long)
        XCTAssertEqual(row?.answerSummary, String(repeating: "答", count: 40) + "…")
        XCTAssertEqual(row?.answerSummary?.count, 41)
    }

    // MARK: - 3. 归一化去重

    func testNormalizeCollapsesWhitespaceAndLowercases() {
        XCTAssertEqual(QuestionLedger.normalize("  周末   想去\n哪？ "), "周末 想去 哪？")
        XCTAssertEqual(QuestionLedger.normalize("Hello   World"), "hello world")
        XCTAssertEqual(QuestionLedger.normalize("\t  "), "")
    }

    func testAskedQuestionsIncludesAllHistoryStatesAndNormalizedMatch() {
        let events = fixture
        XCTAssertEqual(
            QuestionLedger.askedQuestions(events: events),
            ["周末想去哪？", "猫还是狗？", "吃了吗？"]
        )
        XCTAssertTrue(QuestionLedger.hasAsked("  周末想去哪？ ", events: events))
        XCTAssertTrue(QuestionLedger.hasAsked("吃了吗？", events: events)) // 过期也算问过
        XCTAssertFalse(QuestionLedger.hasAsked("你吃了吗？", events: events))
        XCTAssertFalse(QuestionLedger.hasAsked("猫还是狗？", events: []))
    }

    // MARK: - 4. 当日提问预算计数

    func testAskedTodayCountsRequestedAskApprovalsOnly() {
        let events = [
            approval(1, "2026-12-21T09:00:00.000+08:00", id: "a1", callSeq: 100,
                     question: "Q1", options: [], status: .requested),
            approval(2, "2026-12-21T10:00:00.000+08:00", id: "a2", callSeq: 101,
                     question: "Q2", options: [], status: .requested),
            // 昨天的不算
            approval(3, "2026-12-20T23:59:59.000+08:00", id: "a3", callSeq: 102,
                     question: "Q3", options: [], status: .requested),
            // 已决事件不算（同卡决定态不是 requested）
            approval(4, "2026-12-21T10:05:00.000+08:00", id: "a1", callSeq: 100,
                     question: "Q1", options: [], status: .answered, decidedSeq: 4),
            approval(5, "2026-12-21T10:06:00.000+08:00", id: "a2", callSeq: 101,
                     question: "Q2", options: [], status: .expired, decidedSeq: 5),
            // 别的 tool 不算
            LedgerEvent(
                seq: 6, ts: "2026-12-21T10:07:00.000+08:00", type: .approval, source: .tool,
                payload: ApprovalPayload(
                    id: "other", callID: "c", callSeq: 999, tool: "email.send",
                    preview: ApprovalPreview(title: "发邮件", lines: [], effect: "external", note: ""),
                    status: .requested, expiresAt: "2026-12-21T10:37:00.000+08:00"
                ).json
            ),
        ]
        let now = date("2026-12-21T15:00:00.000+08:00")
        XCTAssertEqual(QuestionLedger.askedTodayCount(events: events, now: now, timeZone: tz), 2)
        XCTAssertEqual(
            QuestionLedger.askedTodayCount(events: events, now: date("2026-12-22T09:00:00.000+08:00"), timeZone: tz),
            0
        )
        XCTAssertEqual(QuestionLedger.dailyLimit, 2)
    }
}
