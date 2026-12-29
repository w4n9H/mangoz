import XCTest
@testable import MangoZCore

/// P5.1：折叠事流读模型（`LookbackFeed.build`）——纯函数、折叠不改账、展开回 seq。
final class LookbackFeedTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    // MARK: - 构造助手

    private func date(_ iso: String) -> Date {
        guard let parsed = Timestamp.parse(iso) else {
            fatalError("bad iso \(iso)")
        }
        return parsed
    }

    private func event(
        _ seq: Int64,
        _ ts: String,
        _ type: EventType,
        source: EventSource = .assistant,
        turn: String? = nil,
        payload: JSONValue = .object([:])
    ) -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts, turn: turn, type: type, source: source, payload: payload)
    }

    private func user(_ seq: Int64, _ ts: String, turn: String, _ text: String, blob: BlobRef? = nil) -> LedgerEvent {
        event(seq, ts, .userMessage, source: .user, turn: turn,
              payload: UserMessagePayload(text: text, channel: "m", blob: blob).json)
    }

    private func assistant(
        _ seq: Int64, _ ts: String, turn: String, _ text: String, kind: String = "chat"
    ) -> LedgerEvent {
        event(seq, ts, .assistantMessage, source: .assistant, turn: turn,
              payload: AssistantMessagePayload(text: text, kind: kind, ctxHash: "").json)
    }

    private func toolCall(_ seq: Int64, _ ts: String, turn: String, tool: String = "calendar.lookup") -> LedgerEvent {
        event(seq, ts, .toolCall, source: .tool, turn: turn,
              payload: ToolCallPayload(callID: "c_\(seq)", tool: tool, args: .object([:]),
                                       effect: .read, gate: .auto).json)
    }

    private func toolResult(
        _ seq: Int64, _ ts: String, turn: String, tool: String = "calendar.lookup",
        status: ToolResultStatus = .ok
    ) -> LedgerEvent {
        event(seq, ts, .toolResult, source: .tool, turn: turn,
              payload: ToolResultPayload(callID: "c_\(seq)", tool: tool, status: status, content: "ok").json)
    }

    private func snapshot(_ seq: Int64, _ ts: String, turn: String) -> LedgerEvent {
        event(seq, ts, .contextSnapshot, source: .system, turn: turn,
              payload: ContextSnapshotPayload(hash: "h_\(seq)", systemVersion: "persona@v0.3+seed@v0.3",
                                              blocks: [.init(name: "persona", tokens: 12)]).json)
    }

    private func tick(
        _ ts: String, decision: TickDecision = .silent, why: String = "gate.no_thing",
        kind: WakePath = .heartbeat, slot: String = "07:30"
    ) -> TickRecord {
        TickRecord(ts: ts, kind: kind, slot: slot, decision: decision, why: why)
    }

    // MARK: - 1. 确定性 / 不改输入 / 空账

    func testBuildIsDeterministicAndDoesNotMutateInputs() {
        let events = [
            user(1, "2026-12-21T12:10:00+08:00", turn: "t_0001", "周三评审改到几点了？"),
            assistant(2, "2026-12-21T12:10:05+08:00", turn: "t_0001", "14:00–15:00"),
        ]
        let ticks = [tick("2026-12-21T07:30:00+08:00")]
        let now = date("2026-12-21T13:00:00+08:00")
        let first = LookbackFeed.build(events: events, ticks: ticks, now: now, timeZone: tz)
        let second = LookbackFeed.build(events: events, ticks: ticks, now: now, timeZone: tz)
        XCTAssertEqual(first, second)
        XCTAssertEqual(events.map(\.seq), [1, 2])
        XCTAssertEqual(events[0].payload, UserMessagePayload(text: "周三评审改到几点了？", channel: "m").json)
    }

    func testEmptyLedgerReturnsEmptyArray() {
        XCTAssertEqual(
            LookbackFeed.build(events: [], ticks: [], now: date("2026-12-21T13:00:00+08:00"), timeZone: tz),
            []
        )
    }

    // MARK: - 2. 日切分与日标签

    func testDaySplitAndLabels() {
        let events = [
            user(1, "2026-12-17T09:00:00+08:00", turn: "t_0001", "上周四"),
            user(2, "2026-12-21T23:59:00+08:00", turn: "t_0002", "昨天深夜"),
            user(3, "2026-12-22T00:01:00+08:00", turn: "t_0003", "今天凌晨"),
        ]
        let now = date("2026-12-22T10:00:00+08:00")
        let days = LookbackFeed.build(events: events, ticks: [], now: now, timeZone: tz)
        XCTAssertEqual(days.map(\.day), ["2026-12-17", "2026-12-21", "2026-12-22"])
        XCTAssertEqual(days.map(\.label), ["12月17日 周四", "昨天", "今天"])
    }

    // MARK: - 3. 心跳静默折叠 / 分组 / 行

    func testSilentHeartbeatsFoldIntoOneRunGroup() {
        let ticks = [
            tick("2026-12-21T07:30:00+08:00"),
            tick("2026-12-21T08:00:00+08:00"),
            tick("2026-12-21T08:30:00+08:00"),
            tick("2026-12-21T09:00:00+08:00"),
        ]
        let days = LookbackFeed.build(events: [], ticks: ticks, now: date("2026-12-21T10:00:00+08:00"), timeZone: tz)
        XCTAssertEqual(days.count, 1)
        XCTAssertEqual(days[0].groups.count, 1)
        let group = days[0].groups[0]
        XCTAssertEqual(group.kind, .heartbeatRun)
        XCTAssertEqual(group.headline, "心跳 ×4 · 全部静默")
        XCTAssertEqual(group.timeLabel, "07:30–09:00")
        XCTAssertNil(group.seqRange)
        XCTAssertEqual(group.rows.count, 4)
        XCTAssertTrue(group.canExpand)
        XCTAssertEqual(group.rows.map(\.timeLabel), ["07:30", "08:00", "08:30", "09:00"])
        XCTAssertEqual(group.rows.map(\.seq), [nil, nil, nil, nil])
        XCTAssertEqual(group.rows[0].kind, "tick")
        XCTAssertEqual(group.rows[0].text, "heartbeat no-op 静默")
        XCTAssertTrue(group.id.hasPrefix("hb-"))
    }

    func testHeartbeatRunsSplitWhenGapExceedsThirtyMinutes() {
        let ticks = [
            tick("2026-12-21T09:00:00+08:00"),
            tick("2026-12-21T09:30:00+08:00"),
            tick("2026-12-21T10:05:00+08:00"),
        ]
        let days = LookbackFeed.build(events: [], ticks: ticks, now: date("2026-12-21T11:00:00+08:00"), timeZone: tz)
        let groups = days[0].groups
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].headline, "心跳 ×2 · 全部静默")
        XCTAssertEqual(groups[0].timeLabel, "09:00–09:30")
        XCTAssertEqual(groups[1].headline, "心跳 · 静默")
        XCTAssertEqual(groups[1].timeLabel, "10:05")
        XCTAssertEqual(groups[1].rows.count, 1)
        XCTAssertFalse(groups[1].canExpand)
    }

    func testActedTicksAreNotFoldedIntoHeartbeatRuns() {
        let ticks = [
            tick("2026-12-21T09:00:00+08:00", decision: .acted, why: "gate.all_pass", kind: .heartbeat),
            tick("2026-12-21T09:30:00+08:00", decision: .silent, why: "gate.no_thing"),
        ]
        let days = LookbackFeed.build(events: [], ticks: ticks, now: date("2026-12-21T10:00:00+08:00"), timeZone: tz)
        XCTAssertEqual(days[0].groups.count, 1)
        XCTAssertEqual(days[0].groups[0].headline, "心跳 · 静默")
        XCTAssertEqual(days[0].groups[0].timeLabel, "09:30")
    }

    // MARK: - 4. 对话按轮折叠

    func testTurnWithUserAssistantToolAndSnapshotFoldsToOneGroup() {
        let events = [
            user(1, "2026-12-21T12:10:00+08:00", turn: "t_0001", "周三评审改到几点了？"),
            toolCall(2, "2026-12-21T12:10:02+08:00", turn: "t_0001"),
            toolResult(3, "2026-12-21T12:10:03+08:00", turn: "t_0001"),
            snapshot(4, "2026-12-21T12:10:04+08:00", turn: "t_0001"),
            assistant(5, "2026-12-21T12:10:05+08:00", turn: "t_0001", "14:00–15:00"),
        ]
        let days = LookbackFeed.build(events: events, ticks: [], now: date("2026-12-21T13:00:00+08:00"), timeZone: tz)
        XCTAssertEqual(days.count, 1)
        XCTAssertEqual(days[0].groups.count, 1)
        let group = days[0].groups[0]
        XCTAssertEqual(group.kind, .turn)
        XCTAssertEqual(group.headline, "你问 \"周三评审改到几点了？\" → 她回 \"14:00–15:00\"")
        XCTAssertEqual(group.timeLabel, "12:10")
        XCTAssertEqual(group.seqRange, 1...5)
        XCTAssertEqual(group.rows.map(\.seq), [1, 2, 3, 4, 5])
        XCTAssertEqual(group.rows.map(\.kind), [
            "user_message", "tool_call", "tool_result", "context_snapshot", "assistant_message",
        ])
        XCTAssertEqual(group.rows[0].text, "你：周三评审改到几点了？")
        XCTAssertEqual(group.rows[4].text, "她：14:00–15:00")
        XCTAssertTrue(group.canExpand)
    }

    func testTurnSummariesTruncateAndDegrade() {
        let long = String(repeating: "问", count: 40)
        let events = [
            user(1, "2026-12-21T12:10:00+08:00", turn: "t_0001", long),
            toolResult(2, "2026-12-21T12:10:02+08:00", turn: "t_0001"),
            toolResult(3, "2026-12-21T12:10:03+08:00", turn: "t_0001"),
            user(4, "2026-12-21T12:20:00+08:00", turn: "t_0002", "",
                 blob: BlobRef(sha256: String(repeating: "a", count: 64), bytes: 12, mime: "image/png")),
        ]
        let days = LookbackFeed.build(events: events, ticks: [], now: date("2026-12-21T13:00:00+08:00"), timeZone: tz)
        XCTAssertEqual(days[0].groups.count, 2)
        let first = days[0].groups[0]
        XCTAssertEqual(first.kind, .turn)
        let truncated = String(long.prefix(32)) + "…"
        XCTAssertEqual(first.headline, "你问 \"\(truncated)\" → 她查了 2 步")
        XCTAssertEqual(first.rows[0].text, "你：\(truncated)")

        let second = days[0].groups[1]
        XCTAssertEqual(second.kind, .turn)
        XCTAssertEqual(second.headline, "你问 \"（发了一张图）\" → 她还没回")
    }

    // MARK: - 5. 单独后果行不折叠

    func testConsequenceRowsStayStandalone() {
        let events = [
            user(1, "2026-12-21T09:00:00+08:00", turn: "t_0001", "交房租"),
            event(2, "2026-12-21T09:05:00+08:00", .prospect, source: .assistant,
                  payload: ProspectPayload(op: "remind", id: "p_1", title: "交房租").json),
            event(3, "2026-12-21T09:10:00+08:00", .wake, source: .assistant,
                  payload: WakePayload(op: "fire", id: "w_1").json),
            event(4, "2026-12-21T09:15:00+08:00", .correction, source: .user,
                  payload: CorrectionPayload(statement: "我爱喝茶", sourceSeq: 1).json),
            event(5, "2026-12-21T09:20:00+08:00", .forget, source: .user,
                  payload: ForgetPayload(op: "delete", ids: ["f_1", "f_2"]).json),
            event(6, "2026-12-21T23:30:00+08:00", .nightly, source: .nightly,
                  payload: NightlyPayload(day: "2026-12-21", status: "ok", proposals: 1, episodes: 1).json),
        ]
        let days = LookbackFeed.build(events: events, ticks: [], now: date("2026-12-21T23:40:00+08:00"), timeZone: tz)
        let groups = days[0].groups
        XCTAssertEqual(groups.map(\.kind), [.turn, .event, .event, .event, .event, .event])
        XCTAssertEqual(groups.map(\.seqRange), [1...1, 2...2, 3...3, 4...4, 5...5, 6...6])
        XCTAssertEqual(groups[1].headline, "到期承诺 · 交房租 → 提醒你一次")
        XCTAssertEqual(groups[2].headline, "自定唤醒触发")
        XCTAssertEqual(groups[3].headline, "纠正记忆 · 我爱喝茶")
        XCTAssertEqual(groups[4].headline, "遗忘 · delete（2 条）")
        XCTAssertEqual(groups[5].headline, "夜间整理 · ok（提案 1 · 情景 1）")
        XCTAssertFalse(groups[1].canExpand)
    }

    // MARK: - 6. 壳行 / 隐藏内部事件

    func testRedactedShellShowsErasedWithoutOriginalText() {
        let events = [
            user(1, "2026-12-21T09:00:00+08:00", turn: "t_0001", "在吗"),
            assistant(2, "2026-12-21T09:00:05+08:00", turn: "t_0001", "在的"),
            event(3, "2026-12-21T09:30:00+08:00", .system, source: .system,
                  payload: SystemPayload(op: "scrub", detail: "redacted").json),
        ]
        let days = LookbackFeed.build(events: events, ticks: [], now: date("2026-12-21T10:00:00+08:00"), timeZone: tz)
        let groups = days[0].groups
        let redacted = groups.first { $0.kind == .redacted }
        XCTAssertNotNil(redacted)
        XCTAssertEqual(redacted?.headline, "已抹除 · 原 seq 3")
        XCTAssertEqual(redacted?.rows.count, 1)
        XCTAssertEqual(redacted?.rows[0].seq, 3)
        XCTAssertEqual(redacted?.rows[0].text, "已抹除")
        XCTAssertEqual(redacted?.rows[0].kind, "redacted")
        XCTAssertFalse(redacted?.canExpand ?? true)
        let allText = groups.flatMap { [$0.headline] + $0.rows.map(\.text) }
        XCTAssertFalse(allText.contains { $0.contains("不该出现的原文") })
        XCTAssertTrue(groups.contains { $0.kind == .turn })
    }

    func testWakeTurnInternalEventsHiddenButConsequencesShown() {
        let events = [
            event(1, "2026-12-21T08:00:00+08:00", .wake, source: .assistant, turn: "t_wake",
                  payload: WakePayload(op: "fire", id: "w_1").json),
            snapshot(2, "2026-12-21T08:00:01+08:00", turn: "t_wake"),
            event(3, "2026-12-21T08:00:02+08:00", .decision, source: .assistant, turn: "t_wake",
                  payload: DecisionPayload(gate: "matter", passed: true, reason: "ok").json),
            toolResult(4, "2026-12-21T08:00:03+08:00", turn: "t_wake"),
            assistant(5, "2026-12-21T08:00:04+08:00", turn: "t_wake", "有件事要提醒你", kind: "brief"),
            event(6, "2026-12-21T08:00:00+08:00", .system, source: .system,
                  payload: SystemPayload(op: "start").json),
        ]
        let days = LookbackFeed.build(events: events, ticks: [], now: date("2026-12-21T09:00:00+08:00"), timeZone: tz)
        let groups = days[0].groups
        XCTAssertFalse(groups.contains { $0.kind == .turn })
        XCTAssertEqual(groups.map(\.seqRange), [1...1, 4...4, 5...5])
        XCTAssertEqual(groups.map(\.headline), [
            "自定唤醒触发",
            "工具结果 · calendar.lookup · ok",
            "清晨简报 · 有件事要提醒你",
        ])
    }

    // MARK: - 7. 周记组置顶 / ticks 缺省

    func testWeeklyGroupIsPlacedAtTopOfDay() {
        let events = [
            user(1, "2026-12-21T09:00:00+08:00", turn: "t_0001", "早"),
            assistant(2, "2026-12-21T09:00:05+08:00", turn: "t_0001", "早"),
            assistant(3, "2026-12-21T11:00:00+08:00", turn: "t_0002", "上周：聊了 2 轮。", kind: "weekly"),
        ]
        let days = LookbackFeed.build(events: events, ticks: [], now: date("2026-12-21T12:00:00+08:00"), timeZone: tz)
        let groups = days[0].groups
        XCTAssertEqual(groups.first?.kind, .weekly)
        XCTAssertEqual(groups.first?.headline, "周记 · 上周：聊了 2 轮。")
        XCTAssertEqual(groups.first?.rows.count, 1)
        XCTAssertEqual(groups.first?.rows[0].kind, "weekly")
        XCTAssertEqual(groups.first?.rows[0].seq, 3)
        XCTAssertEqual(groups.first?.seqRange, 3...3)
        XCTAssertEqual(groups.dropFirst().map(\.kind), [.turn])
    }

    func testMissingTicksStillBuildsFromLedgerOnly() {
        let events = [
            user(1, "2026-12-21T12:10:00+08:00", turn: "t_0001", "在吗"),
            assistant(2, "2026-12-21T12:10:05+08:00", turn: "t_0001", "在的"),
        ]
        let days = LookbackFeed.build(events: events, ticks: [], now: date("2026-12-21T13:00:00+08:00"), timeZone: tz)
        XCTAssertEqual(days.count, 1)
        XCTAssertEqual(days[0].groups.count, 1)
        XCTAssertFalse(days[0].groups.contains { $0.kind == .heartbeatRun })
    }

    // MARK: - 8. P6.6 growth / onboarding / drift 行文案

    private func driftEvent(_ seq: Int64, _ ts: String, redProbes: Set<String>) -> LedgerEvent {
        let results: [DriftProbeResult] = (1...5).compactMap { index in
            let probe = String(format: "%02d", index)
            let status = redProbes.contains(probe) ? "red" : "green"
            return DriftProbeResult(probe: probe, name: "探针\(probe)", status: status, detail: "detail")
        }
        let report = DriftProbeReport(
            week: "2026-W51",
            windowStart: "2026-12-14T00:00:00+08:00",
            windowEnd: "2026-12-21T00:00:00+08:00",
            ranAt: "2026-12-21T08:00:00+08:00",
            results: results
        )
        return event(
            seq, ts, .system, source: .system,
            payload: SystemPayload(op: "drift", detail: "", key: "probe", value: report.json).json
        )
    }

    func testGrowthAndOnboardingHeadlines() {
        let events = [
            event(1, "2026-12-21T09:00:00+08:00", .system, source: .onboarding,
                  payload: SystemPayload(op: "onboarding").json),
            event(2, "2026-12-21T09:10:00+08:00", .growth, source: .assistant,
                  payload: GrowthPayload(
                      op: "propose", tool: "prospective_add", proposalID: "gp_1",
                      args: .object(["title": .string("周五交房租")]), evidence: [1]
                  ).json),
            event(3, "2026-12-21T09:11:00+08:00", .growth, source: .user,
                  payload: GrowthPayload(
                      op: "apply", tool: "prospective_add", proposalID: "gp_1",
                      args: .object(["title": .string("周五交房租")]), evidence: [1]
                  ).json),
            event(4, "2026-12-21T09:12:00+08:00", .growth, source: .assistant,
                  payload: GrowthPayload(
                      op: "reject", tool: "style_note", proposalID: "gp_2",
                      args: .object(["trait": .string("说话直接")]), reason: "budget"
                  ).json),
            event(5, "2026-12-21T09:13:00+08:00", .growth, source: .user,
                  payload: GrowthPayload(
                      op: "reject", tool: "style_note", proposalID: "gp_3",
                      args: .object(["trait": .string("说话直接")]), reason: "user_rejected"
                  ).json),
            event(6, "2026-12-21T09:14:00+08:00", .growth, source: .system,
                  payload: GrowthPayload(
                      op: "reject", tool: "procedural_learn", proposalID: "gp_4",
                      args: .object(["name": .string("周报先列结论")]), reason: "expired"
                  ).json),
            event(7, "2026-12-21T09:15:00+08:00", .growth, source: .system,
                  payload: GrowthPayload(
                      op: "freeze", tool: "growth_freeze",
                      args: .object(["frozen": .bool(true)]), reason: "drift_probe:01,05"
                  ).json),
            event(8, "2026-12-21T09:16:00+08:00", .growth, source: .user,
                  payload: GrowthPayload(
                      op: "unfreeze", tool: "growth_freeze",
                      args: .object(["frozen": .bool(false)])
                  ).json),
            event(9, "2026-12-21T09:17:00+08:00", .system, source: .onboarding,
                  payload: SystemPayload(op: "onboarding").json),
        ]
        let days = LookbackFeed.build(
            events: events, ticks: [], now: date("2026-12-21T10:00:00+08:00"), timeZone: tz
        )
        XCTAssertEqual(days.count, 1)
        XCTAssertEqual(days[0].groups.map(\.headline), [
            "关系初始 · 已填写",
            "提案 · 记住承诺：周五交房租",
            "修订生效 · 记住承诺：周五交房租",
            "拒绝修订 · 记下一条默契：说话直接（超预算）",
            "拒绝修订 · 记下一条默契：说话直接",
            "拒绝修订 · 学到一个做法：周报先列结论（过期未处理）",
            "成长冻结 · 探针挂 2 条",
            "成长解冻",
            "关系初始 · 改了答案",
        ])
    }

    func testDriftProbeHeadlines() {
        let events = [
            driftEvent(1, "2026-12-21T08:00:00+08:00", redProbes: ["01", "05"]),
            driftEvent(2, "2026-12-28T08:00:00+08:00", redProbes: []),
        ]
        let days = LookbackFeed.build(
            events: events, ticks: [], now: date("2026-12-28T09:00:00+08:00"), timeZone: tz
        )
        XCTAssertEqual(days.count, 2)
        XCTAssertEqual(days[0].groups.first?.headline, "漂移探针 · 5 项中 2 项挂起")
        XCTAssertEqual(days[1].groups.first?.headline, "漂移探针 · 5/5 通过")
    }

    func testOnboardingLetterStaysOrdinaryMessageRow() {
        let letter = assistant(
            1, "2026-12-21T09:20:00+08:00", turn: "t_letter", "你好，我是 MangoZ。", kind: "letter"
        )
        let days = LookbackFeed.build(
            events: [letter], ticks: [], now: date("2026-12-21T10:00:00+08:00"), timeZone: tz
        )
        XCTAssertEqual(days[0].groups.first?.headline, "她 · 你好，我是 MangoZ。")
    }

    // MARK: - P7.5 连接器 / 评估文案 + 影子候选折叠行

    private func systemEvent(_ seq: Int64, _ ts: String, op: String, key: String?, value: JSONValue?) -> LedgerEvent {
        event(
            seq, ts, .system, source: .system,
            payload: SystemPayload(op: op, detail: "", key: key, value: value).json
        )
    }

    private func allRowTexts(_ days: [FeedDay]) -> [String] {
        days.flatMap { day in day.groups.flatMap { group in group.rows.map(\.text) } }
    }

    func testConnectorAndEvalHeadlines() {
        let events = [
            systemEvent(
                1, "2026-12-21T10:00:00+08:00", op: "connector", key: "connect",
                value: .object(["connector": .string("calendar"), "status": .string("connected")])
            ),
            systemEvent(
                2, "2026-12-21T10:01:00+08:00", op: "connector", key: "grant",
                value: .object(["connector": .string("mail"), "scope": .string("mail.write")])
            ),
            systemEvent(
                3, "2026-12-21T10:02:00+08:00", op: "connector", key: "subscribe",
                value: .object(["connector": .string("calendar"), "event": .string("calendar.event_near")])
            ),
            systemEvent(
                4, "2026-12-21T10:03:00+08:00", op: "connector", key: "revoke_scope",
                value: .object(["connector": .string("calendar")])
            ),
            systemEvent(
                5, "2026-12-21T10:04:00+08:00", op: "connector", key: "revoke",
                value: .object(["connector": .string("mail")])
            ),
            systemEvent(
                6, "2026-12-21T10:05:00+08:00", op: "connector", key: "expire",
                value: .object(["connector": .string("calendar")])
            ),
            systemEvent(
                7, "2026-12-21T10:06:00+08:00", op: "connector", key: "seen",
                value: .object(["connector": .string("calendar"), "ids": .array([.string("a")])])
            ),
            systemEvent(
                8, "2026-12-21T10:10:00+08:00", op: "eval", key: "scorecard",
                value: .object(["week": .string("2026-W51")])
            ),
            systemEvent(
                9, "2026-12-21T10:11:00+08:00", op: "eval", key: "feedback",
                value: .object(["week": .string("2026-W51"), "kind": .string("chatty")])
            ),
            systemEvent(
                10, "2026-12-21T10:12:00+08:00", op: "eval", key: "redline",
                value: .object(["id": .string("red04")])
            ),
            systemEvent(
                11, "2026-12-21T10:13:00+08:00", op: "eval", key: "profile",
                value: .object(["stage": .string("w3")])
            ),
            systemEvent(
                12, "2026-12-21T10:14:00+08:00", op: "eval", key: "profile",
                value: .object(["stage": .string("w2"), "reason": .string("gate_failed_twice")])
            ),
        ]
        let days = LookbackFeed.build(
            events: events, ticks: [], now: date("2026-12-21T13:00:00+08:00"), timeZone: tz
        )
        let texts = allRowTexts(days)
        XCTAssertTrue(texts.contains("连接器 · 连接了日历"))
        XCTAssertTrue(texts.contains("连接器 · 允许邮件写入（mail.write）"))
        XCTAssertTrue(texts.contains("连接器 · 订阅了日历事件"))
        XCTAssertTrue(texts.contains("连接器 · 撤了日历写权限"))
        XCTAssertTrue(texts.contains("连接器 · 断开了邮件"))
        XCTAssertTrue(texts.contains("连接器 · 日历授权过期了"))
        XCTAssertTrue(texts.contains("连接器 · 日历去重记录了 1 条"))
        XCTAssertTrue(texts.contains("记分卡 · 2026-W51 周报出了"))
        XCTAssertTrue(texts.contains("记分卡 · 标了多嘴"))
        XCTAssertTrue(texts.contains("红线降级 · 被静音红线"))
        XCTAssertTrue(texts.contains("狗粮档位 · W3 开口周"))
        XCTAssertTrue(texts.contains("狗粮档位 · 回退到 W2 影子周"))
    }

    func testShadowCandidatesFoldIntoOneGroupRow() {
        let events = [
            systemEvent(
                1, "2026-12-21T09:00:00+08:00", op: "eval", key: "shadow",
                value: .object([
                    "wake_id": .string("wk_1"), "path": .string("heartbeat"),
                    "summary": .string("要不要提醒交房租"), "why": .string("到期"),
                ])
            ),
            systemEvent(
                2, "2026-12-21T09:30:00+08:00", op: "eval", key: "shadow",
                value: .object([
                    "wake_id": .string("wk_2"), "path": .string("connector_event"),
                    "summary": .string("今天三点开会"), "why": .string("日程临近"),
                ])
            ),
            systemEvent(
                3, "2026-12-21T10:00:00+08:00", op: "eval", key: "scorecard",
                value: .object(["week": .string("2026-W51")])
            ),
        ]
        let days = LookbackFeed.build(
            events: events, ticks: [], now: date("2026-12-21T13:00:00+08:00"), timeZone: tz
        )
        let groups = days.flatMap(\.groups)
        let shadowGroup = groups.first { $0.headline == "影子候选 ×2" }
        XCTAssertNotNil(shadowGroup, "影子候选应折叠成一组")
        XCTAssertEqual(shadowGroup?.seqRange, 1...2)
        XCTAssertEqual(shadowGroup?.rows.map(\.text), [
            "心跳影子 · 要不要提醒交房租",
            "影子候选 · 今天三点开会",
        ])
        // 不抢事流：不存在单独的影子事件组
        XCTAssertFalse(groups.contains { $0.id == "ev-1" || $0.id == "ev-2" })
        XCTAssertTrue(groups.contains { $0.rows.contains { $0.text == "记分卡 · 2026-W51 周报出了" } })
    }

    // MARK: - 20. 最近窗口切片（「今天」默认只看最近 1 小时）

    private func recentEvents() -> [LedgerEvent] {
        var events: [LedgerEvent] = []
        events.append(user(1, "2026-12-22T12:30:00+08:00", turn: "t_old1", "老事一"))
        events.append(user(2, "2026-12-22T12:45:00+08:00", turn: "t_old2", "老事二"))
        events.append(user(3, "2026-12-22T13:00:00+08:00", turn: "t_old3", "老事三"))
        for i in 0..<9 {
            let minute = 5 + i * 5
            let seq = Int64(10 + i)
            events.append(user(
                seq, String(format: "2026-12-22T14:%02d:00+08:00", minute),
                turn: "t_new\(i)", "新事\(i)"
            ))
        }
        return events
    }

    func testRecentSliceKeepsLastHourAndExpandsWithHours() {
        let now = date("2026-12-22T15:00:00+08:00")
        let days = LookbackFeed.build(events: recentEvents(), ticks: [], now: now, timeZone: tz)
        XCTAssertEqual(days.count, 1)
        XCTAssertEqual(days[0].groups.count, 12)
        XCTAssertTrue(days[0].groups.allSatisfy { $0.date != nil }, "每组带时间供切片")

        let oneHour = LookbackFeed.recentSlice(days: days, now: now, hours: 1)
        XCTAssertEqual(oneHour.totalGroups, 12)
        XCTAssertEqual(oneHour.shownGroups, 9)
        XCTAssertFalse(oneHour.usedMinimum)
        XCTAssertEqual(oneHour.days.map(\.day), ["2026-12-22"])
        let shown = oneHour.days.flatMap(\.groups)
        XCTAssertEqual(shown.count, 9)
        XCTAssertTrue(shown.allSatisfy { $0.headline.contains("新事") }, "只留 14:00 之后")
        XCTAssertEqual(shown.first?.headline.contains("新事0"), true)

        // 再看更早 1 小时（窗口 = 2h → cutoff 13:00，恰好 13:00 算在内）
        let twoHours = LookbackFeed.recentSlice(days: days, now: now, hours: 2)
        XCTAssertEqual(twoHours.shownGroups, 10)
        XCTAssertFalse(twoHours.usedMinimum)
        XCTAssertTrue(twoHours.days.flatMap(\.groups).contains { $0.headline.contains("老事三") })
        XCTAssertFalse(twoHours.days.flatMap(\.groups).contains { $0.headline.contains("老事二") })
    }

    func testRecentSliceFallsBackToLatestGroupsWhenWindowIsSparse() {
        var events: [LedgerEvent] = []
        for i in 0..<12 {
            events.append(user(
                Int64(i + 1),
                String(format: "2026-12-22T09:%02d:00+08:00", i * 4),
                turn: "t_old\(i)", "早间\(i)"
            ))
        }
        let now = date("2026-12-22T15:00:00+08:00")
        let days = LookbackFeed.build(events: events, ticks: [], now: now, timeZone: tz)
        let slice = LookbackFeed.recentSlice(days: days, now: now, hours: 1)
        XCTAssertTrue(slice.usedMinimum, "1 小时内没有新组 → 退回最近 N 组")
        XCTAssertEqual(slice.totalGroups, 12)
        XCTAssertEqual(slice.shownGroups, LookbackFeed.recentMinimumGroups)
        let shown = slice.days.flatMap(\.groups)
        XCTAssertEqual(shown.map(\.headline).first?.contains("早间4"), true, "保留最近 8 组")
        XCTAssertEqual(shown.last?.headline.contains("早间11"), true)
    }

    func testRecentSliceEmptyLedger() {
        let slice = LookbackFeed.recentSlice(days: [], now: date("2026-12-22T15:00:00+08:00"))
        XCTAssertTrue(slice.days.isEmpty)
        XCTAssertEqual(slice.shownGroups, 0)
        XCTAssertEqual(slice.totalGroups, 0)
        XCTAssertFalse(slice.usedMinimum)
    }

    // MARK: - P11.4 share / 自记归属唤醒文案

    func testShareKindAndSelfOwnedWakeHeadlines() {
        let events = [
            assistant(1, "2026-12-21T10:00:00+08:00", turn: "t_share", "忽然想问问他昨晚那个方案", kind: "share"),
            event(2, "2026-12-21T11:00:00+08:00", .wake, source: .assistant,
                  payload: WakePayload(
                    op: "schedule", id: "w_a", prospectiveID: "",
                    because: "想问他中午吃啥", dueAt: "2026-12-21T12:00:00+08:00",
                    ownerKind: "self_note", selfNoteID: "sn_1"
                  ).json),
            event(3, "2026-12-21T12:00:00+08:00", .wake, source: .assistant,
                  payload: WakePayload(
                    op: "fire", id: "w_a", prospectiveID: "",
                    ownerKind: "self_note", selfNoteID: "sn_1"
                  ).json),
            event(4, "2026-12-21T12:30:00+08:00", .wake, source: .user,
                  payload: WakePayload(
                    op: "cancel", id: "w_b", prospectiveID: "", reason: "user_cancelled",
                    ownerKind: "self_note", selfNoteID: "sn_1"
                  ).json),
        ]
        let days = LookbackFeed.build(
            events: events, ticks: [], now: date("2026-12-21T13:00:00+08:00"), timeZone: tz
        )
        XCTAssertEqual(days.flatMap(\.groups).map(\.headline), [
            "随口说 · 忽然想问问他昨晚那个方案",
            "约了自唤醒 · 想问他中午吃啥",
            "自唤醒触发",
            "自唤醒取消 · user_cancelled",
        ])
    }

    func testProspectOwnedWakeKeepsCustomWakeHeadline() {
        let events = [
            event(1, "2026-12-21T10:00:00+08:00", .wake, source: .assistant,
                  payload: WakePayload(
                    op: "schedule", id: "w_p", prospectiveID: "p_1",
                    because: "盯着 CI", dueAt: "2026-12-21T13:00:00+08:00"
                  ).json),
        ]
        let days = LookbackFeed.build(
            events: events, ticks: [], now: date("2026-12-21T13:00:00+08:00"), timeZone: tz
        )
        XCTAssertEqual(days.flatMap(\.groups).map(\.headline), ["约了自定唤醒 · 盯着 CI"])
    }
}
