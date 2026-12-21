import XCTest
@testable import MangoZCore

/// P7.2 §7 闸门判定与回退。
final class DogfoodGateTests: XCTestCase {
    private let now = Timestamp.parse("2026-12-22T10:00:00.000+08:00")!

    private func card(
        userTurns: Int = 60,
        unsourced: Int = 0,
        useful: Int = 8,
        useless: Int = 2,
        chatty: Int = 1,
        acceptance: Double? = 0.9,
        mute: Int = 0,
        shadowChattyPerDay: Double? = 0.5,
        night: Int = 0,
        approvals: Int = 12,
        approvalRate: Double? = 0.9,
        receiptRate: Double? = 1.0,
        wrong: Int = 0
    ) -> Scorecard {
        Scorecard(
            week: "2026-W51", windowStart: "s", windowEnd: "e", generatedAt: "g",
            truth: TrustScore(unsourcedClaims: unsourced, unsourcedDays: unsourced > 0 ? 1 : 0, sampleSize: 10),
            voice: VoiceScore(
                proactiveOpens: useful + chatty, usefulMarks: useful, uselessMarks: useless,
                chattyMarks: chatty, muteCount: mute, acceptanceRate: acceptance,
                shadowChattyPerDay: shadowChattyPerDay
            ),
            hands: HandsScore(
                approvals: approvals, approved: Int(Double(approvals) * (approvalRate ?? 0)),
                executed: approvals, withReceipt: Int(Double(approvals) * (receiptRate ?? 0)),
                wrongExternalActions: wrong, approvalRate: approvalRate, receiptRate: receiptRate
            ),
            userTurns: userTurns, nightDisturbances: night
        )
    }

    func testFallbackMapping() {
        XCTAssertEqual(DogfoodGate.fallback(from: .w1), .w1)
        XCTAssertEqual(DogfoodGate.fallback(from: .w2), .w1)
        XCTAssertEqual(DogfoodGate.fallback(from: .w3), .w2)
        XCTAssertEqual(DogfoodGate.fallback(from: .w4), .w3)
        XCTAssertEqual(DogfoodGate.fallback(from: .steady), .steady)
    }

    func testShouldFallback() {
        XCTAssertFalse(DogfoodGate.shouldFallback(consecutiveFailures: 2, stage: .w1), "W1 没有更低档")
        XCTAssertFalse(DogfoodGate.shouldFallback(consecutiveFailures: 2, stage: .steady))
        XCTAssertFalse(DogfoodGate.shouldFallback(consecutiveFailures: 1, stage: .w2))
        XCTAssertTrue(DogfoodGate.shouldFallback(consecutiveFailures: 2, stage: .w2))
        XCTAssertTrue(DogfoodGate.shouldFallback(consecutiveFailures: 3, stage: .w4))
    }

    func testW1Pass() {
        let report = DogfoodGate.evaluate(week: "2026-W51", stage: .w1, scorecard: card(), now: now)
        XCTAssertTrue(report.passed)
        XCTAssertEqual(report.stage, .w1)
        XCTAssertEqual(report.week, "2026-W51")
        XCTAssertEqual(report.checks.map(\.key), ["user_turns", "unsourced", "useful_rate"])
        XCTAssertNil(report.reason)
        XCTAssertNil(report.fallbackTo)
        XCTAssertEqual(report.summary, "W 闸门过了")
        XCTAssertEqual(report.generatedAt, "2026-12-22T10:00:00.000+08:00")
    }

    func testW1Failures() {
        let turns = DogfoodGate.evaluate(week: "w", stage: .w1, scorecard: card(userTurns: 20), now: now)
        XCTAssertFalse(turns.passed)
        XCTAssertEqual(turns.checks.first { $0.key == "user_turns" }?.passed, false)
        XCTAssertTrue(turns.reason?.contains("真问答 ≥50") ?? false)

        let uns = DogfoodGate.evaluate(week: "w", stage: .w1, scorecard: card(unsourced: 1), now: now)
        XCTAssertFalse(uns.passed)
        XCTAssertEqual(uns.checks.first { $0.key == "unsourced" }?.passed, false)

        // 标记不足 10 → 未评估，即使 useful 全对也过不了
        let few = DogfoodGate.evaluate(week: "w", stage: .w1, scorecard: card(useful: 4, useless: 0), now: now)
        XCTAssertFalse(few.passed)
        let fewCheck = few.checks.first { $0.key == "useful_rate" }
        XCTAssertEqual(fewCheck?.passed, false)
        XCTAssertTrue(fewCheck?.detail.contains("未评估") ?? false)

        // 10 条标记但有用率 50% < 60%
        let low = DogfoodGate.evaluate(week: "w", stage: .w1, scorecard: card(useful: 5, useless: 5), now: now)
        XCTAssertFalse(low.passed)
        XCTAssertTrue(low.checks.first { $0.key == "useful_rate" }?.detail.contains("低于 60%") ?? false)
        // 刚好 60%
        let ok = DogfoodGate.evaluate(week: "w", stage: .w1, scorecard: card(useful: 6, useless: 4), now: now)
        XCTAssertTrue(ok.passed, "有用率 60% 达标")
    }

    func testW2Gate() {
        let pass = DogfoodGate.evaluate(week: "w", stage: .w2, scorecard: card(shadowChattyPerDay: 1.0, night: 0), now: now)
        XCTAssertTrue(pass.passed)
        XCTAssertEqual(pass.checks.map(\.key), ["shadow_chatty", "night_disturb"])
        let failChatty = DogfoodGate.evaluate(week: "w", stage: .w2, scorecard: card(shadowChattyPerDay: 1.5, night: 0), now: now)
        XCTAssertFalse(failChatty.passed)
        XCTAssertEqual(failChatty.checks.first { $0.key == "shadow_chatty" }?.passed, false)
        let failNight = DogfoodGate.evaluate(week: "w", stage: .w2, scorecard: card(shadowChattyPerDay: 0, night: 1), now: now)
        XCTAssertFalse(failNight.passed)
        XCTAssertTrue(failNight.reason?.contains("夜间打扰") ?? false)
    }

    func testW3Gate() {
        let pass = DogfoodGate.evaluate(week: "w", stage: .w3, scorecard: card(useful: 4, chatty: 1, acceptance: 0.8, mute: 1), now: now)
        XCTAssertTrue(pass.passed, "5 条标记 80% 刚好达标")
        let few = DogfoodGate.evaluate(week: "w", stage: .w3, scorecard: card(useful: 3, chatty: 1, acceptance: 0.75, mute: 0), now: now)
        XCTAssertFalse(few.passed)
        XCTAssertTrue(few.checks.first { $0.key == "acceptance" }?.detail.contains("未评估") ?? false)
        let low = DogfoodGate.evaluate(week: "w", stage: .w3, scorecard: card(useful: 2, chatty: 3, acceptance: 0.4, mute: 1), now: now)
        XCTAssertFalse(low.passed)
        XCTAssertTrue(low.checks.first { $0.key == "acceptance" }?.detail.contains("低于 80%") ?? false)
        let mute = DogfoodGate.evaluate(week: "w", stage: .w3, scorecard: card(useful: 4, chatty: 1, acceptance: 0.8, mute: 2), now: now)
        XCTAssertFalse(mute.passed)
        XCTAssertEqual(mute.checks.first { $0.key == "mute" }?.passed, false)
    }

    func testW4Gate() {
        let pass = DogfoodGate.evaluate(week: "w", stage: .w4, scorecard: card(approvals: 10, approvalRate: 0.8, receiptRate: 1, wrong: 0), now: now)
        XCTAssertTrue(pass.passed)
        XCTAssertEqual(pass.checks.map(\.key), ["approvals", "approval_rate", "receipt_rate", "wrong_actions"])
        let few = DogfoodGate.evaluate(week: "w", stage: .w4, scorecard: card(approvals: 9, approvalRate: 1, receiptRate: 1, wrong: 0), now: now)
        XCTAssertFalse(few.passed)
        XCTAssertTrue(few.checks.first { $0.key == "approvals" }?.detail.contains("不足 10") ?? false)
        let rate = DogfoodGate.evaluate(week: "w", stage: .w4, scorecard: card(approvals: 10, approvalRate: 0.7, receiptRate: 1, wrong: 0), now: now)
        XCTAssertFalse(rate.passed)
        let receipt = DogfoodGate.evaluate(week: "w", stage: .w4, scorecard: card(approvals: 10, approvalRate: 0.9, receiptRate: 0.9, wrong: 0), now: now)
        XCTAssertFalse(receipt.passed)
        let wrong = DogfoodGate.evaluate(week: "w", stage: .w4, scorecard: card(approvals: 10, approvalRate: 0.9, receiptRate: 1, wrong: 1), now: now)
        XCTAssertFalse(wrong.passed)
    }

    func testSteadyAlwaysPasses() {
        let report = DogfoodGate.evaluate(week: "w", stage: .steady, scorecard: card(userTurns: 0, unsourced: 5), now: now)
        XCTAssertTrue(report.passed)
        XCTAssertEqual(report.checks.map(\.key), ["steady"])
    }

    func testConsecutiveFailuresFallback() {
        let first = DogfoodGate.evaluate(week: "w1", stage: .w2, scorecard: card(shadowChattyPerDay: 3), now: now, consecutiveFailures: 1)
        XCTAssertFalse(first.passed)
        XCTAssertNil(first.fallbackTo)
        XCTAssertFalse(first.reason?.contains("连续两周") ?? true)

        let second = DogfoodGate.evaluate(week: "w2", stage: .w2, scorecard: card(shadowChattyPerDay: 3), now: now, consecutiveFailures: 2)
        XCTAssertFalse(second.passed)
        XCTAssertEqual(second.fallbackTo, .w1)
        XCTAssertTrue(second.reason?.contains("回退到 W1 只读周") ?? false)

        // W1 连续失败也不回退
        let w1 = DogfoodGate.evaluate(week: "w", stage: .w1, scorecard: card(userTurns: 1), now: now, consecutiveFailures: 5)
        XCTAssertNil(w1.fallbackTo)
        // 通过时即使 marker 再多也不回退
        let pass = DogfoodGate.evaluate(week: "w", stage: .w3, scorecard: card(useful: 4, chatty: 1, acceptance: 0.8, mute: 0), now: now, consecutiveFailures: 2)
        XCTAssertTrue(pass.passed)
        XCTAssertNil(pass.fallbackTo)
    }

    func testGateReportSummary() {
        let report = GateReport(
            stage: .w1, week: "w", passed: false,
            checks: [
                GateCheck(key: "a", label: "真问答 ≥50", value: "1", passed: false),
                GateCheck(key: "b", label: "无源陈述 =0", value: "0", passed: true),
            ],
            generatedAt: "g"
        )
        XCTAssertEqual(report.summary, "未过（真问答 ≥50）")
        let data = try! JSONEncoder().encode(report)
        XCTAssertEqual(try! JSONDecoder().decode(GateReport.self, from: data), report)
    }
}
