import XCTest
@testable import MangoZCore

/// P7.2 §5 周报渲染：五维颜色 / 3 个异常 / 学到的事 / 唯一改动 / 固定 5 段。
final class ScorecardRenderTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    private func card(
        truth: TrustScore = TrustScore(),
        voice: VoiceScore = VoiceScore(),
        hands: HandsScore = HandsScore(),
        selfScore: SelfScore = SelfScore(),
        cost: CostScore = CostScore(),
        night: Int = 0,
        anomalies: [String] = [],
        learned: String = "这周没有新的修订，我还是原来的我。",
        oneChange: String = "这一周不用改什么，保持现在的节奏。",
        redlines: [String] = [],
        gate: GateReport? = nil
    ) -> Scorecard {
        Scorecard(
            week: "2026-W51",
            windowStart: "2026-12-14T00:00:00.000+08:00",
            windowEnd: "2026-12-21T00:00:00.000+08:00",
            generatedAt: "2026-12-22T10:00:00.000+08:00",
            truth: truth, voice: voice, hands: hands, selfScore: selfScore, cost: cost,
            nightDisturbances: night, anomalies: anomalies, learned: learned,
            oneChange: oneChange, redlines: redlines, gate: gate
        )
    }

    func testColors() {
        XCTAssertEqual(ScorecardRender.color(.truth, card: card()), .none)
        XCTAssertEqual(ScorecardRender.color(.truth, card: card(truth: TrustScore(unsourcedClaims: 0, unsourcedDays: 0, sampleSize: 5))), .green)
        XCTAssertEqual(ScorecardRender.color(.truth, card: card(truth: TrustScore(unsourcedClaims: 1, unsourcedDays: 1, sampleSize: 5))), .red)
        XCTAssertEqual(ScorecardRender.color(.truth, card: card(truth: TrustScore(unsourcedClaims: 1, unsourcedDays: 0, sampleSize: 5))), .yellow)

        XCTAssertEqual(ScorecardRender.color(.voice, card: card()), .none)
        XCTAssertEqual(ScorecardRender.color(.voice, card: card(voice: VoiceScore(proactiveOpens: 3, acceptanceRate: 0.9))), .green)
        XCTAssertEqual(ScorecardRender.color(.voice, card: card(voice: VoiceScore(proactiveOpens: 3, acceptanceRate: 0.5))), .yellow)
        XCTAssertEqual(ScorecardRender.color(.voice, card: card(voice: VoiceScore(proactiveOpens: 3, muteCount: 3, acceptanceRate: 0.9))), .red)
        XCTAssertEqual(ScorecardRender.color(.voice, card: card(voice: VoiceScore(proactiveOpens: 3))), .yellow, "没有标记 → 黄")

        XCTAssertEqual(ScorecardRender.color(.hands, card: card()), .none)
        XCTAssertEqual(ScorecardRender.color(.hands, card: card(hands: HandsScore(approvals: 5, approvalRate: 1, receiptRate: 1))), .yellow, "样本不足 10")
        XCTAssertEqual(ScorecardRender.color(.hands, card: card(hands: HandsScore(approvals: 12, approvalRate: 0.9, receiptRate: 1))), .green)
        XCTAssertEqual(ScorecardRender.color(.hands, card: card(hands: HandsScore(approvals: 12, approvalRate: 0.5, receiptRate: 1))), .yellow)
        XCTAssertEqual(ScorecardRender.color(.hands, card: card(hands: HandsScore(approvals: 12, executed: 2, withReceipt: 1, approvalRate: 1, receiptRate: 0.5))), .red)
        XCTAssertEqual(ScorecardRender.color(.hands, card: card(hands: HandsScore(approvals: 12, wrongExternalActions: 1, approvalRate: 1, receiptRate: 1))), .red)

        XCTAssertEqual(ScorecardRender.color(.selfScore, card: card()), .none)
        XCTAssertEqual(ScorecardRender.color(.selfScore, card: card(selfScore: SelfScore(revisionsDecided: 2, revisionsAccepted: 2, acceptanceRate: 1, probesPassed: 5, probesTotal: 5))), .green)
        XCTAssertEqual(ScorecardRender.color(.selfScore, card: card(selfScore: SelfScore(revisionsDecided: 2, revisionsAccepted: 0, acceptanceRate: 0, probesPassed: 5, probesTotal: 5))), .yellow)
        XCTAssertEqual(ScorecardRender.color(.selfScore, card: card(selfScore: SelfScore(probesPassed: 3, probesTotal: 5, probesFailed: 2))), .red)

        XCTAssertEqual(ScorecardRender.color(.cost, card: card()), .none)
        XCTAssertEqual(ScorecardRender.color(.cost, card: card(cost: CostScore(dailyAvgTokens: 100, heartbeatDailyCostRatio: 0.25, firstTokenAvgMs: 1200))), .green)
        XCTAssertEqual(ScorecardRender.color(.cost, card: card(cost: CostScore(dailyAvgTokens: 100, heartbeatDailyCostRatio: 0.5, firstTokenAvgMs: 1200))), .yellow)
        XCTAssertEqual(ScorecardRender.color(.cost, card: card(cost: CostScore(dailyAvgTokens: 100, heartbeatDailyCostRatio: 0.1, firstTokenAvgMs: 3000))), .yellow)
    }

    func testDimensionTitlesAndLines() {
        XCTAssertEqual(ScorecardDimension.allCases.map(\.rawValue), ["truth", "voice", "hands", "self", "cost"])
        XCTAssertEqual(ScorecardDimension.allCases.map(\.title), ["诚实", "开口", "做事", "叙事", "成本"])
        let c = card(
            truth: TrustScore(unsourcedClaims: 0, unsourcedDays: 0, sampleSize: 12),
            voice: VoiceScore(proactiveOpens: 3, usefulMarks: 2, chattyMarks: 1, acceptanceRate: 2.0 / 3.0),
            hands: HandsScore(approvals: 4, approved: 3, executed: 2, withReceipt: 2, approvalRate: 0.75, receiptRate: 1),
            selfScore: SelfScore(revisionsDecided: 2, revisionsAccepted: 1, acceptanceRate: 0.5, probesPassed: 4, probesTotal: 5),
            cost: CostScore(dailyAvgTokens: 5000, heartbeatDailyCostRatio: 0.2, firstTokenAvgMs: 1200, heartbeatSilentPerDay: 0.5)
        )
        XCTAssertEqual(ScorecardRender.line(.truth, card: c), "无源陈述 0 条（抽检 12 条）")
        XCTAssertTrue(ScorecardRender.line(.voice, card: c).contains("主动 3 次"))
        XCTAssertTrue(ScorecardRender.line(.voice, card: c).contains("67%"))
        XCTAssertTrue(ScorecardRender.line(.hands, card: c).contains("4 次审批"))
        XCTAssertTrue(ScorecardRender.line(.hands, card: c).contains("回执 2/2"))
        XCTAssertTrue(ScorecardRender.line(.selfScore, card: c).contains("修订 2 条接受 1 条 50%"))
        XCTAssertTrue(ScorecardRender.line(.cost, card: c).contains("1200 ms"))
        XCTAssertTrue(ScorecardRender.line(.cost, card: c).contains("静默心跳 0.5 次/天"))
    }

    func testAnomaliesCappedAtThree() {
        let c = card(
            truth: TrustScore(unsourcedClaims: 1, unsourcedDays: 1, sampleSize: 3),
            voice: VoiceScore(proactiveOpens: 2, acceptanceRate: 0.2),
            hands: HandsScore(approvals: 2, executed: 2, withReceipt: 1, wrongExternalActions: 1, approvalRate: 0.5, receiptRate: 0.5),
            selfScore: SelfScore(revisionsDecided: 2, revisionsAccepted: 0, acceptanceRate: 0, probesPassed: 3, probesTotal: 5, probesFailed: 2),
            cost: CostScore(dailyAvgTokens: 10, heartbeatDailyCostRatio: 0.9, firstTokenAvgMs: 3000),
            night: 1
        )
        let hits = RedlineGuard.evaluate(c)
        let items = ScorecardRender.anomalies(c, hits: hits)
        XCTAssertEqual(items.count, 3)
        XCTAssertTrue(items[0].contains("无源"))
        XCTAssertTrue(items[1].contains("静默"))
        XCTAssertTrue(items[2].contains("对外动作"))
        // 没有红线时从黄色维度来
        let yellow = card(voice: VoiceScore(proactiveOpens: 2, acceptanceRate: 0.2))
        let yellowItems = ScorecardRender.anomalies(yellow, hits: [])
        XCTAssertEqual(yellowItems.count, 1)
        XCTAssertTrue(yellowItems[0].contains("接受率"))
    }

    func testLearnedPrefersLatestRevisionOrCorrection() {
        let growth = LedgerEvent(
            seq: 1, ts: "2026-12-15T10:00:00.000+08:00", type: .growth, source: .system,
            payload: GrowthPayload(op: "apply", tool: "style_note", proposalID: "p1", args: .object(["text": .string("回答别用感叹号")])).json
        )
        let correction = LedgerEvent(
            seq: 2, ts: "2026-12-16T10:00:00.000+08:00", type: .correction, source: .user,
            payload: CorrectionPayload(about: "咖啡", statement: "她其实喜欢美式").json
        )
        XCTAssertTrue(ScorecardRender.learned(weekEvents: [growth]).contains("style_note"))
        XCTAssertTrue(ScorecardRender.learned(weekEvents: [growth]).contains("回答别用感叹号"))
        XCTAssertTrue(ScorecardRender.learned(weekEvents: [growth, correction]).contains("她其实喜欢美式"), "后发生的覆盖")
        XCTAssertEqual(ScorecardRender.learned(weekEvents: []), "这周没有新的修订，我还是原来的我。")
        let rejectOnly = LedgerEvent(
            seq: 3, ts: "t", type: .growth, source: .system,
            payload: GrowthPayload(op: "reject", tool: "style_note", proposalID: "p2").json
        )
        XCTAssertEqual(ScorecardRender.learned(weekEvents: [rejectOnly]), "这周没有新的修订，我还是原来的我。")
    }

    func testOneChange() {
        let red01 = RedlineHit(id: .red01, title: "t", message: "m", detail: "d")
        let red02 = RedlineHit(id: .red02, title: "t", message: "m", detail: "d")
        let red03 = RedlineHit(id: .red03, title: "t", message: "m", detail: "d")
        let red04 = RedlineHit(id: .red04, title: "t", message: "m", detail: "d")
        let red05 = RedlineHit(id: .red05, title: "t", message: "m", detail: "d")
        XCTAssertEqual(ScorecardRender.oneChange(for: [red01], card: card()), "下周先不主动开口，把无源陈述清零")
        XCTAssertEqual(ScorecardRender.oneChange(for: [red02], card: card()), "静默时段改回 23:30–08:00，晚上不吵你")
        XCTAssertEqual(ScorecardRender.oneChange(for: [red03], card: card()), "关掉对应连接器的写权限，先退回只读")
        XCTAssertEqual(ScorecardRender.oneChange(for: [red04], card: card()), "主动开口预算减半，下周看")
        XCTAssertEqual(ScorecardRender.oneChange(for: [red05], card: card()), "成长先冻结，查清漂移原因再解冻")
        let yellow = card(voice: VoiceScore(proactiveOpens: 2, acceptanceRate: 0.2))
        XCTAssertTrue(ScorecardRender.oneChange(for: [], card: yellow).hasPrefix("先把「开口」修好"))
        XCTAssertEqual(ScorecardRender.oneChange(for: [], card: card()), "这一周不用改什么，保持现在的节奏。")
    }

    func testRenderFixedFiveSections() {
        let gate = GateReport(stage: .w1, week: "2026-W51", passed: true, checks: [
            GateCheck(key: "a", label: "真问答 ≥50", value: "60", passed: true, detail: "够了"),
        ], generatedAt: "2026-12-22T10:00:00.000+08:00")
        let c = card(
            truth: TrustScore(unsourcedClaims: 0, unsourcedDays: 0, sampleSize: 10),
            voice: VoiceScore(proactiveOpens: 2, acceptanceRate: 0.9),
            hands: HandsScore(approvals: 11, approved: 10, executed: 10, withReceipt: 10, approvalRate: 10.0 / 11.0, receiptRate: 1),
            selfScore: SelfScore(revisionsDecided: 2, revisionsAccepted: 2, acceptanceRate: 1, probesPassed: 5, probesTotal: 5),
            cost: CostScore(dailyAvgTokens: 1000, heartbeatDailyCostRatio: 0.1, firstTokenAvgMs: 1000, heartbeatSilentPerDay: 1),
            anomalies: ["异常一", "异常二"],
            learned: "这周我学会：少说教",
            oneChange: "这一周唯一要改的一件事：多听",
            redlines: ["红线A"],
            gate: gate
        )
        let text = ScorecardRender.render(c)
        let lines = text.components(separatedBy: "\n")
        XCTAssertEqual(lines[0], "第 2026-W51 周记分卡（2026-12-14 ~ 2026-12-21）")
        for dim in ["诚实：", "开口：", "做事：", "叙事：", "成本："] {
            XCTAssertTrue(lines.contains { $0.hasPrefix(dim) }, "五维行 \(dim)")
            XCTAssertTrue(lines.contains { $0.hasPrefix(dim) && $0.hasSuffix("］") && $0.contains("［") }, "颜色标记 \(dim)")
        }
        XCTAssertTrue(text.contains("3 个异常："))
        XCTAssertTrue(text.contains("1. 异常一"))
        XCTAssertTrue(text.contains("2. 异常二"))
        XCTAssertTrue(text.contains("这周我学到的事：这周我学会：少说教"))
        XCTAssertTrue(text.contains("这一周唯一要改的一件事：这一周唯一要改的一件事：多听"))
        XCTAssertTrue(text.contains("红线：红线A"))
        XCTAssertTrue(text.contains("闸门（W1 只读周）：过了"))
        XCTAssertTrue(text.contains("- 真问答 ≥50：60 ✓ · 够了"))
        XCTAssertTrue(text.contains("阈值版本：v1"))
        XCTAssertTrue(ScorecardRender.render(card()).contains("闸门：待评估"))
        XCTAssertTrue(ScorecardRender.render(card()).contains("这周没有异常。"))
    }

    func testQuestionTitles() {
        XCTAssertEqual(ScorecardRender.questionTitle(0), "这周哪句话最有用？")
        XCTAssertEqual(ScorecardRender.questionTitle(1), "哪次多嘴了？")
        XCTAssertEqual(ScorecardRender.questionTitle(2), "哪次答错或没帮上？")
        XCTAssertEqual(ScorecardRender.questionTitle(9), "哪次答错或没帮上？")
        XCTAssertFalse(ScorecardRender.emptyQuestionsNote().isEmpty)
    }
}
