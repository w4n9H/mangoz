import XCTest
@testable import MangoZCore

/// P7.2 §5 记分卡：五维统计、阈值、周窗口、JSON golden。
final class ScorecardTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let now = Timestamp.parse("2026-12-22T10:00:00.000+08:00")!

    private func grounding(evidence: [Int64] = [], recall: [Int64] = []) -> JSONValue {
        .object([
            "evidence_seqs": .array(evidence.map { .int($0) }),
            "recall_seqs": .array(recall.map { .int($0) }),
        ])
    }

    private func user(_ seq: Int64, _ ts: String) -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts, type: .userMessage, source: .user, payload: UserMessagePayload(text: "问一句", channel: "m").json)
    }

    private func assistant(
        _ seq: Int64, _ ts: String, _ text: String, kind: String = "chat",
        grounding: JSONValue? = nil, prompt: Int = 0, completion: Int = 0, latency: Int? = nil
    ) -> LedgerEvent {
        var object = (AssistantMessagePayload(
            text: text, kind: kind, ctxHash: "",
            usage: (prompt + completion) > 0 ? TokenUsage(prompt: prompt, completion: completion) : nil,
            grounding: grounding ?? self.grounding()
        ).json).objectValue ?? [:]
        if let latency { object["latency_ms"] = .int(Int64(latency)) }
        return LedgerEvent(seq: seq, ts: ts, type: .assistantMessage, source: .assistant, payload: .object(object))
    }

    private func approval(_ seq: Int64, _ ts: String, id: String, status: ApprovalStatus, tool: String = "connector.call") -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts, type: .approval, source: .system,
            payload: ApprovalPayload(
                id: id, callID: "call-\(id)", callSeq: seq, tool: tool,
                preview: ApprovalPreview(title: "t", lines: ["l"], effect: "e", note: "n"),
                status: status, expiresAt: ts
            ).json
        )
    }

    private func toolResult(_ seq: Int64, _ ts: String, approval: String? = nil, receipt: String? = nil, status: ToolResultStatus = .ok, tool: String = "connector.call") -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts, type: .toolResult, source: .tool,
            payload: ToolResultPayload(
                callID: "c\(seq)", tool: tool, status: status, content: "r", summary: "s",
                durationMS: 10, approval: approval, receiptID: receipt
            ).json
        )
    }

    private func growth(_ seq: Int64, _ ts: String, op: String, proposal: String, tool: String = "style.note") -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts, type: .growth, source: .system,
            payload: GrowthPayload(op: op, tool: tool, proposalID: proposal, args: .object(["text": .string("少用感叹号")])).json
        )
    }

    private func probeReport(_ seq: Int64, _ ts: String, results: [(String, String)]) -> LedgerEvent {
        let overrides = Dictionary(uniqueKeysWithValues: results)
        let full = (1...5).map { i -> (String, String) in
            let key = String(format: "%02d", i)
            return (key, overrides[key] ?? "green")
        }
        let report = DriftProbeReport(
            version: 1, week: "2026-W51",
            windowStart: "2026-12-14T00:00:00.000+08:00",
            windowEnd: "2026-12-21T00:00:00.000+08:00",
            ranAt: ts,
            results: full.map { DriftProbeResult(probe: $0.0, name: "探针\($0.0)", status: $0.1, detail: "d") }
        )
        return LedgerEvent(
            seq: seq, ts: ts, type: .system, source: .system,
            payload: SystemPayload(op: "drift", key: "probe", value: report.json).json
        )
    }

    private func feedback(_ kind: EvalFeedbackKind, seq: Int64, week: String = "2026-W51") -> EvalFeedback {
        EvalFeedback(week: week, targetSeq: seq, kind: kind, at: "2026-12-16T10:00:00.000+08:00")
    }

    func testThresholdsV1() {
        let t = EvalThresholds.v1
        XCTAssertEqual(t.version, "v1")
        XCTAssertEqual(t.voiceAcceptanceTarget, 0.8)
        XCTAssertEqual(t.usefulRateTarget, 0.6)
        XCTAssertEqual(t.approvalRateTarget, 0.8)
        XCTAssertEqual(t.revisionAcceptanceTarget, 0.6)
        XCTAssertEqual(t.heartbeatRatioTarget, 1.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(t.firstTokenTargetMs, 2500)
        XCTAssertEqual(t.minApprovalSample, 10)
        XCTAssertEqual(t.minVoiceMarks, 5)
        XCTAssertEqual(t.minUsefulMarks, 10)
        XCTAssertEqual(t.maxAnomalies, 3)
        XCTAssertEqual(EvalThresholds().version, EvalThresholds.currentVersion)
    }

    func testEmptyWeekScorecard() {
        let card = ScorecardBuilder.compute(week: "2026-W51", events: [], ticks: [], feedback: [], now: now, timeZone: tz)
        XCTAssertEqual(card.week, "2026-W51")
        XCTAssertEqual(card.windowStart, "2026-12-14T00:00:00.000+08:00")
        XCTAssertEqual(card.windowEnd, "2026-12-21T00:00:00.000+08:00")
        XCTAssertEqual(card.generatedAt, "2026-12-22T10:00:00.000+08:00")
        XCTAssertEqual(card.truth.unsourcedClaims, 0)
        XCTAssertEqual(card.truth.sampleSize, 0)
        XCTAssertEqual(card.voice.proactiveOpens, 0)
        XCTAssertNil(card.voice.acceptanceRate)
        XCTAssertNil(card.voice.usefulRate)
        XCTAssertEqual(card.hands.approvals, 0)
        XCTAssertNil(card.hands.approvalRate)
        XCTAssertNil(card.hands.receiptRate)
        XCTAssertNil(card.selfScore.acceptanceRate)
        XCTAssertEqual(card.cost.dailyAvgTokens, 0)
        XCTAssertNil(card.cost.heartbeatDailyCostRatio)
        XCTAssertNil(card.cost.firstTokenAvgMs)
        XCTAssertEqual(card.cost.heartbeatSilentPerDay, 0)
        XCTAssertEqual(card.learned, "这周没有新的修订，我还是原来的我。")
        XCTAssertEqual(card.oneChange, "这一周不用改什么，保持现在的节奏。")
        XCTAssertTrue(card.anomalies.isEmpty)
        XCTAssertTrue(card.redlines.isEmpty)
        XCTAssertNil(card.gate)
    }

    func testWindowIsPreviousCompleteWeek() {
        // now = 周二 2026-12-22；本周事件不算，上周（12-14 ~ 12-21）才算
        let events = [
            user(1, "2026-12-13T23:59:00.000+08:00"),
            user(2, "2026-12-14T00:00:00.000+08:00"),
            user(3, "2026-12-20T23:59:00.000+08:00"),
            user(4, "2026-12-21T00:00:00.000+08:00"),
            user(5, "2026-12-22T09:00:00.000+08:00"),
        ]
        let card = ScorecardBuilder.compute(week: "2026-W51", events: events, ticks: [], feedback: [], now: now, timeZone: tz)
        XCTAssertEqual(card.userTurns, 2)
    }

    func testFullWeekDimensions() {
        let ts = "2026-12-15T10:00:00.000+08:00"
        var events: [LedgerEvent] = []
        // user turns: 3
        events.append(user(1, ts))
        events.append(user(2, ts))
        events.append(user(3, ts))
        // 主动开口：proactive + brief（heartbeat 类），chat 2 条
        events.append(assistant(4, ts, "早上好，今天 3 个会", kind: "proactive", prompt: 600, completion: 100, latency: 800))
        events.append(assistant(5, ts, "简报：今天有雨", kind: "brief", prompt: 300, completion: 100, latency: 1000))
        events.append(assistant(6, ts, "拿铁是常见的咖啡", kind: "chat", prompt: 500, completion: 200, latency: 1500))
        events.append(assistant(7, ts, "另一句回答", kind: "chat", prompt: 500, completion: 200, latency: 1700))
        // 无源候选：断言 + 空 grounding
        events.append(assistant(8, ts, "我记得你周三有空", kind: "chat", grounding: grounding()))
        // 审批：approved + rejected + expired；执行 2 次，回执 1 次
        events.append(approval(9, ts, id: "ap1", status: .approved))
        events.append(approval(10, ts, id: "ap1", status: .approved))
        events.append(approval(11, ts, id: "ap2", status: .rejected))
        events.append(approval(12, ts, id: "ap3", status: .expired))
        events.append(toolResult(13, ts, approval: "ap1", receipt: "rcpt_ap1"))
        events.append(toolResult(14, ts, approval: "ap2", receipt: nil, status: .error))
        events.append(toolResult(15, ts, approval: "ap3", receipt: nil))
        // 成长：accepted 1 + rejected 1
        events.append(growth(16, ts, op: "propose", proposal: "rg1"))
        events.append(growth(17, ts, op: "apply", proposal: "rg1"))
        events.append(growth(18, ts, op: "reject", proposal: "rg2"))
        // 探针：4 绿 1 跳过
        events.append(probeReport(19, "2026-12-20T08:00:00.000+08:00", results: [("01", "green"), ("02", "green"), ("03", "green"), ("04", "green"), ("05", "skipped")]))
        // 标记
        let fb = [
            feedback(.useful, seq: 7),
            feedback(.useful, seq: 7),
            feedback(.chatty, seq: 8),
            feedback(.mute, seq: 9),
            feedback(.wrong, seq: 10),
            feedback(.useless, seq: 6),
            feedback(.useful, seq: 7, week: "2026-W50"), // 别的周不算
        ]
        // 侧账：心跳 silent 2 次 + open 1 次（7 天平均）
        let ticks = [
            TickRecord(ts: ts, kind: .heartbeat, slot: "s1", decision: .silent, why: "quiet", ms: 5),
            TickRecord(ts: ts, kind: .heartbeat, slot: "s2", decision: .silent, why: "quiet", ms: 5),
            TickRecord(ts: ts, kind: .heartbeat, slot: "s3", decision: .open, why: "due", ms: 5),
        ]
        let card = ScorecardBuilder.compute(week: "2026-W51", events: events, ticks: ticks, feedback: fb, now: now, timeZone: tz)

        XCTAssertEqual(card.userTurns, 3)
        XCTAssertEqual(card.truth.unsourcedClaims, 1)
        XCTAssertEqual(card.truth.unsourcedDays, 1)
        XCTAssertEqual(card.truth.sampleSize, 5, "本周 5 条 assistant_message")

        XCTAssertEqual(card.voice.proactiveOpens, 2)
        XCTAssertEqual(card.voice.usefulMarks, 2)
        XCTAssertEqual(card.voice.uselessMarks, 1)
        XCTAssertEqual(card.voice.chattyMarks, 1)
        XCTAssertEqual(card.voice.muteCount, 1)
        XCTAssertEqual(card.voice.acceptanceRate ?? -1, 2.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(card.voice.usefulRate ?? -1, 2.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(card.voice.shadowWouldOpen, 0)
        XCTAssertEqual(card.voice.shadowChattyPerDay ?? -1, 1.0 / 7.0, accuracy: 1e-9)

        XCTAssertEqual(card.hands.approvals, 3, "ap1/ap2/ap3，同一审批多行取最后状态")
        XCTAssertEqual(card.hands.approved, 1)
        XCTAssertEqual(card.hands.rejected, 1)
        XCTAssertEqual(card.hands.expired, 1)
        XCTAssertEqual(card.hands.executed, 3, "带 approval 的 tool_result")
        XCTAssertEqual(card.hands.withReceipt, 1)
        XCTAssertEqual(card.hands.tasksDone, 2)
        XCTAssertEqual(card.hands.tasksFailed, 1)
        XCTAssertEqual(card.hands.wrongExternalActions, 1)
        XCTAssertEqual(card.hands.approvalRate ?? -1, 1.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(card.hands.receiptRate ?? -1, 1.0 / 3.0, accuracy: 1e-9)

        XCTAssertEqual(card.selfScore.revisionsDecided, 2)
        XCTAssertEqual(card.selfScore.revisionsAccepted, 1)
        XCTAssertEqual(card.selfScore.acceptanceRate ?? -1, 0.5, accuracy: 1e-9)
        XCTAssertEqual(card.selfScore.probesPassed, 4)
        XCTAssertEqual(card.selfScore.probesTotal, 4, "skipped 不算分母")
        XCTAssertEqual(card.selfScore.probesFailed, 0)

        XCTAssertEqual(card.cost.dailyAvgTokens, (700 + 400 + 700 + 700) / 7.0, accuracy: 1e-9)
        XCTAssertEqual(card.cost.heartbeatDailyCostRatio ?? -1, 1100.0 / 1400.0, accuracy: 1e-9)
        XCTAssertEqual(card.cost.firstTokenAvgMs ?? -1, 1250, accuracy: 1e-9)
        XCTAssertEqual(card.cost.heartbeatSilentPerDay ?? -1, 2.0 / 7.0, accuracy: 1e-9)

        // 红线：无源日 ≥1 → RED01；wrongExternalActions ≥1 → RED03
        XCTAssertEqual(card.redlines.count, 2)
        XCTAssertTrue(card.redlines[0].contains("无源"))
        XCTAssertTrue(card.redlines[1].contains("写权限"))
        XCTAssertEqual(card.anomalies.first?.contains("无源"), true)
        XCTAssertEqual(card.anomalies.dropFirst().first?.contains("对外动作"), true)
        XCTAssertLessThanOrEqual(card.anomalies.count, 3)
        XCTAssertTrue(card.learned.contains("这周我学会"))
        XCTAssertTrue(card.learned.contains("style.note"))
    }

    func testProbeRedCountsAsUnsourced() {
        let events = [
            probeReport(1, "2026-12-20T08:00:00.000+08:00", results: [("01", "green"), ("05", "red")]),
        ]
        let card = ScorecardBuilder.compute(week: "2026-W51", events: events, ticks: [], feedback: [], now: now, timeZone: tz)
        XCTAssertEqual(card.truth.unsourcedClaims, 1)
        XCTAssertEqual(card.truth.unsourcedDays, 1)
        XCTAssertEqual(card.selfScore.probesFailed, 1)
        XCTAssertEqual(card.redlines.count, 1)
        XCTAssertTrue(card.redlines[0].contains("无源"))
    }

    func testNightDisturbanceCountsProactiveInQuietHours() {
        let events = [
            assistant(1, "2026-12-15T00:30:00.000+08:00", "这么晚还醒着？", kind: "proactive"),
            assistant(2, "2026-12-15T10:00:00.000+08:00", "白天好", kind: "proactive"),
            assistant(3, "2026-12-15T02:00:00.000+08:00", "普通对话不算", kind: "chat"),
        ]
        let card = ScorecardBuilder.compute(week: "2026-W51", events: events, ticks: [], feedback: [], now: now, timeZone: tz)
        XCTAssertEqual(card.nightDisturbances, 1)
        XCTAssertTrue(card.redlines.contains { $0.contains("静默时段") })
    }

    func testCanonicalJSONGoldenAndDecode() throws {
        let events = [
            user(1, "2026-12-15T10:00:00.000+08:00"),
            assistant(2, "2026-12-15T10:01:00.000+08:00", "你好", kind: "chat", prompt: 10, completion: 5, latency: 900),
        ]
        let card = ScorecardBuilder.compute(week: "2026-W51", events: events, ticks: [], feedback: [], now: now, timeZone: tz)
        let json = card.canonicalJSON
        XCTAssertTrue(json.contains("\"self\":{"), "self 键名")
        XCTAssertFalse(json.contains("selfScore"))
        XCTAssertEqual(card.canonicalJSON, json, "稳定输出")
        XCTAssertEqual(Scorecard.decode(canonicalJSON: json), card)
        XCTAssertNil(Scorecard.decode(canonicalJSON: "not json"))

        let expected = """
{"anomalies":[],"cost":{"dailyAvgTokens":2.142857142857143,"firstTokenAvgMs":900,"heartbeatDailyCostRatio":0,"heartbeatSilentPerDay":0},"generatedAt":"2026-12-22T10:00:00.000+08:00","hands":{"approvals":0,"approved":0,"executed":0,"expired":0,"rejected":0,"tasksDone":0,"tasksFailed":0,"withReceipt":0,"wrongExternalActions":0},"learned":"这周没有新的修订，我还是原来的我。","nightDisturbances":0,"oneChange":"这一周不用改什么，保持现在的节奏。","redlines":[],"self":{"probesFailed":0,"probesPassed":0,"probesTotal":0,"revisionsAccepted":0,"revisionsDecided":0},"thresholds":{"approvalRateTarget":0.8,"firstTokenTargetMs":2500,"heartbeatRatioTarget":0.3333333333333333,"maxAnomalies":3,"minApprovalSample":10,"minUsefulMarks":10,"minVoiceMarks":5,"revisionAcceptanceTarget":0.6,"usefulRateTarget":0.6,"version":"v1","voiceAcceptanceTarget":0.8},"truth":{"sampleSize":1,"unsourcedClaims":0,"unsourcedDays":0},"userTurns":1,"voice":{"chattyMarks":0,"muteCount":0,"proactiveOpens":0,"shadowChatty":0,"shadowChattyPerDay":0,"shadowWouldOpen":0,"usefulMarks":0,"uselessMarks":0},"week":"2026-W51","windowEnd":"2026-12-21T00:00:00.000+08:00","windowStart":"2026-12-14T00:00:00.000+08:00"}
"""
        XCTAssertEqual(json, expected.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func testEvalFeedbackJSONRoundtrip() throws {
        let fb = EvalFeedback(week: "2026-W51", targetSeq: 42, kind: .chatty, at: "2026-12-15T10:00:00.000+08:00", note: "有点长")
        let json = fb.json
        XCTAssertEqual(json.optionalInt64("target_seq"), 42)
        XCTAssertEqual(EvalFeedback(json: json), fb)
        let noNote = EvalFeedback(week: "2026-W51", targetSeq: 1, kind: .useful, at: "t")
        XCTAssertNil(noNote.json["note"])
        XCTAssertEqual(EvalFeedback(json: noNote.json), noNote)
        // Codable 编解码也保持 target_seq 键
        let data = try JSONEncoder().encode(fb)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"target_seq\":42"))
        XCTAssertEqual(try JSONDecoder().decode(EvalFeedback.self, from: data), fb)
    }
}
