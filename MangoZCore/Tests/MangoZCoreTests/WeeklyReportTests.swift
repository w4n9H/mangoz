import XCTest
@testable import MangoZCore

/// P5.1：周记纯函数（上周统计两行数字 + 一句学到的事 + evidence seqs；空周不发、不调模型）。
final class WeeklyReportTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    /// 本周一 2026-12-21 10:00 (+08)；上周 = [2026-12-14 00:00, 2026-12-21 00:00) (+08)。
    private var now: Date { Timestamp.parse("2026-12-21T10:00:00+08:00")! }

    private func event(
        _ seq: Int64, _ ts: String, _ type: EventType,
        source: EventSource = .assistant, payload: JSONValue = .object([:])
    ) -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts, turn: nil, type: type, source: source, payload: payload)
    }

    private func user(_ seq: Int64, _ ts: String, _ text: String) -> LedgerEvent {
        event(seq, ts, .userMessage, source: .user, payload: UserMessagePayload(text: text, channel: "m").json)
    }

    private func assistant(_ seq: Int64, _ ts: String, _ text: String, kind: String = "chat") -> LedgerEvent {
        event(seq, ts, .assistantMessage, payload: AssistantMessagePayload(text: text, kind: kind).json)
    }

    private func toolOK(_ seq: Int64, _ ts: String) -> LedgerEvent {
        event(seq, ts, .toolResult, source: .tool,
              payload: ToolResultPayload(callID: "c\(seq)", tool: "shell_run", status: .ok, content: "ok").json)
    }

    private func toolError(_ seq: Int64, _ ts: String) -> LedgerEvent {
        event(seq, ts, .toolResult, source: .tool,
              payload: ToolResultPayload(callID: "c\(seq)", tool: "shell_run", status: .error, content: "err").json)
    }

    private func correction(_ seq: Int64, _ ts: String, _ statement: String) -> LedgerEvent {
        event(seq, ts, .correction, source: .user,
              payload: CorrectionPayload(statement: statement, sourceSeq: 1).json)
    }

    private func growthApply(_ seq: Int64, _ ts: String, tool: String, args: JSONValue) -> LedgerEvent {
        event(seq, ts, .growth, source: .nightly,
              payload: GrowthPayload(op: "apply", tool: tool, proposalID: "gp_\(seq)", args: args, evidence: [1]).json)
    }

    private func prospectDone(_ seq: Int64, _ ts: String, id: String = "p_1") -> LedgerEvent {
        event(seq, ts, .prospect, payload: ProspectPayload(op: "done", id: id, title: "交房租").json)
    }

    private func nightly(_ seq: Int64, _ ts: String, day: String, status: String = "ok", unsupported: Int) -> LedgerEvent {
        event(seq, ts, .nightly, source: .nightly,
              payload: NightlyPayload(
                day: day, status: status,
                audit: NightlyAudit(checked: 3, unsupported: unsupported, citationsWrong: 0, snapshotMissing: 0)
              ).json)
    }

    private func episode(_ seq: Int64, _ ts: String, title: String) -> LedgerEvent {
        event(seq, ts, .episode, source: .nightly,
              payload: EpisodePayload(id: "ep_\(seq)", day: "2026-12-16", title: title, body: "…",
                                      fromSeq: 1, toSeq: 1).json)
    }

    // MARK: - 1. 完整统计 / 文案 / evidence

    func testComposeCountsLastWeekAndBuildsText() {
        let events: [LedgerEvent] = [
            // 上周之外：前一天 23:59（不计）
            user(1, "2026-12-13T23:59:00+08:00", "上周日"),
            // —— 上周（12-14 00:00 ~ 12-21 00:00）——
            user(2, "2026-12-14T09:00:00+08:00", "周一早"),
            assistant(3, "2026-12-14T09:00:05+08:00", "早"),
            toolOK(4, "2026-12-15T10:00:00+08:00"),
            toolOK(5, "2026-12-15T10:00:02+08:00"),
            assistant(6, "2026-12-16T12:00:00+08:00", "提醒一下", kind: "proactive"),
            correction(7, "2026-12-16T12:30:00+08:00", "我爱喝茶"),
            nightly(8, "2026-12-16T23:30:00+08:00", day: "2026-12-16", unsupported: 1),
            growthApply(9, "2026-12-17T09:00:00+08:00", tool: "style_note",
                        args: .object(["trait": .string("说话"), "note": .string("先给结论")])),
            prospectDone(10, "2026-12-17T10:00:00+08:00"),
            assistant(11, "2026-12-18T08:00:00+08:00", "清晨", kind: "brief"),
            toolError(12, "2026-12-18T15:00:00+08:00"),
            user(13, "2026-12-19T09:00:00+08:00", "周六"),
            assistant(14, "2026-12-20T23:59:00+08:00", "周记", kind: "weekly"),
            // 本周一 00:00（不含）
            user(15, "2026-12-21T00:00:00+08:00", "本周一零点"),
            event(16, "2026-12-15T00:00:00+08:00", .system, source: .system,
                  payload: SystemPayload(op: "start").json),
        ]

        let report = WeeklyReport.compose(events: events, now: now, timeZone: tz)
        XCTAssertNotNil(report)
        guard let report else { return }
        XCTAssertEqual(report.weekStart, "2026-12-14")
        XCTAssertEqual(report.weekEnd, "2026-12-21")
        XCTAssertEqual(report.turns, 2)            // seq 2, 13
        XCTAssertEqual(report.actions, 2)          // seq 4, 5
        XCTAssertEqual(report.proactive, 3)        // seq 6 proactive, 11 brief, 14 weekly
        XCTAssertEqual(report.mistakes, 2)         // seq 7 correction + seq 8 nightly.unsupported
        XCTAssertEqual(report.fixed, 2)            // seq 7 correction + seq 9 growth(apply)
        XCTAssertEqual(report.promisesDone, 1)     // seq 10
        XCTAssertEqual(report.learned, "先给结论")
        XCTAssertEqual(report.text, """
        上周：聊了 2 轮，做了 2 件，主动开口 3 次。
        认错 2 次，修正 2 次，兑现承诺 1 条。
        这周我学到的事：先给结论
        """)
        XCTAssertEqual(report.evidenceSeqs, [2, 13, 4, 5, 7, 9, 10])
        XCTAssertLessThanOrEqual(report.evidenceSeqs.count, 8)
        let seqSet = Set(events.map(\.seq))
        XCTAssertTrue(report.evidenceSeqs.allSatisfy { seqSet.contains($0) })
    }

    // MARK: - 2. 学到的事：fallback / 省略

    func testLearnedFallsBackToLastEpisodeTitle() {
        let events: [LedgerEvent] = [
            user(1, "2026-12-15T09:00:00+08:00", "在吗"),
            episode(2, "2026-12-15T23:30:00+08:00", title: "整理书桌"),
            episode(3, "2026-12-17T23:30:00+08:00", title: "修 bug"),
        ]
        let report = WeeklyReport.compose(events: events, now: now, timeZone: tz)
        XCTAssertEqual(report?.learned, "修 bug")
        XCTAssertTrue(report?.text.hasSuffix("这周我学到的事：修 bug") ?? false)
    }

    func testLearnedOmittedWhenNoGrowthOrEpisode() {
        let events = [
            user(1, "2026-12-15T09:00:00+08:00", "在吗"),
            toolOK(2, "2026-12-16T09:00:00+08:00"),
        ]
        let report = WeeklyReport.compose(events: events, now: now, timeZone: tz)
        XCTAssertNotNil(report)
        XCTAssertNil(report?.learned)
        XCTAssertEqual(report?.text, """
        上周：聊了 1 轮，做了 1 件，主动开口 0 次。
        认错 0 次，修正 0 次，兑现承诺 0 条。
        """)
    }

    func testLastGrowthApplyWinsAndHandlesOtherTools() {
        let events: [LedgerEvent] = [
            user(1, "2026-12-15T09:00:00+08:00", "在吗"),
            growthApply(2, "2026-12-16T09:00:00+08:00", tool: "procedural_learn",
                        args: .object(["name": .string("周报先列结论"), "when_to_use": .string("写周报")])),
            growthApply(3, "2026-12-17T09:00:00+08:00", tool: "relationship_propose",
                        args: .object(["name": .string("阿哲"), "rel": .string("朋友")])),
        ]
        let report = WeeklyReport.compose(events: events, now: now, timeZone: tz)
        XCTAssertEqual(report?.learned, "阿哲")
        XCTAssertEqual(report?.fixed, 2)
    }

    // MARK: - 3. 空周 / 边界 / 确定性

    func testEmptyWeekReturnsNil() {
        let events = [
            event(1, "2026-12-14T09:00:00+08:00", .system, source: .system, payload: SystemPayload(op: "start").json),
            event(2, "2026-12-15T09:00:00+08:00", .contextSnapshot, source: .system,
                  payload: ContextSnapshotPayload(hash: "h", systemVersion: "v", blocks: []).json),
            nightly(3, "2026-12-16T23:30:00+08:00", day: "2026-12-16", status: "failed", unsupported: 0),
        ]
        XCTAssertNil(WeeklyReport.compose(events: events, now: now, timeZone: tz))
        XCTAssertNil(WeeklyReport.compose(events: [], now: now, timeZone: tz))
        // 本周的事件不算上周
        let onlyThisWeek = [user(1, "2026-12-21T08:00:00+08:00", "今天")]
        XCTAssertNil(WeeklyReport.compose(events: onlyThisWeek, now: now, timeZone: tz))
    }

    func testWeekBoundariesAndDeterminism() {
        let events: [LedgerEvent] = [
            user(1, "2026-12-14T00:00:00+08:00", "上周一零点含"),
            user(2, "2026-12-20T23:59:59+08:00", "上周日最后一秒含"),
            user(3, "2026-12-13T23:59:59+08:00", "更早不含"),
            user(4, "2026-12-21T00:00:00+08:00", "本周一零点不含"),
        ]
        let first = WeeklyReport.compose(events: events, now: now, timeZone: tz)
        let second = WeeklyReport.compose(events: events, now: now, timeZone: tz)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first?.turns, 2)
        XCTAssertEqual(first?.evidenceSeqs, [1, 2])
    }

    func testEvidenceCapsAtEight() {
        var events: [LedgerEvent] = []
        var seq: Int64 = 1
        for index in 0..<12 {
            events.append(user(seq, String(format: "2026-12-15T09:%02d:00+08:00", index), "第 \(index) 句"))
            seq += 1
        }
        let report = WeeklyReport.compose(events: events, now: now, timeZone: tz)
        XCTAssertEqual(report?.evidenceSeqs.count, 8)
        XCTAssertEqual(report?.evidenceSeqs, Array(1...8))
    }
}
