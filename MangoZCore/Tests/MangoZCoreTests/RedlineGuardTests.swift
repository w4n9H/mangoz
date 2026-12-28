import XCTest
@testable import MangoZCore

/// P7.2 §5 红线判定 / 动作计划 / EvalPolicy 叠加。
final class RedlineGuardTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let now = Timestamp.parse("2026-12-22T10:00:00.000+08:00")!

    private func card(
        unsourcedDays: Int = 0,
        night: Int = 0,
        executed: Int = 0,
        withReceipt: Int = 0,
        wrong: Int = 0,
        mute: Int = 0,
        probesFailed: Int = 0
    ) -> Scorecard {
        Scorecard(
            week: "2026-W51", windowStart: "s", windowEnd: "e", generatedAt: "g",
            truth: TrustScore(unsourcedClaims: 0, unsourcedDays: unsourcedDays, sampleSize: 0),
            voice: VoiceScore(muteCount: mute),
            hands: HandsScore(executed: executed, withReceipt: withReceipt, wrongExternalActions: wrong),
            selfScore: SelfScore(probesFailed: probesFailed),
            nightDisturbances: night
        )
    }

    func testNoRedlines() {
        XCTAssertTrue(RedlineGuard.evaluate(card()).isEmpty)
        XCTAssertTrue(RedlineGuard.evaluate(card(executed: 5, withReceipt: 5, mute: 2, probesFailed: 1)).isEmpty)
    }

    func testEachRedlineTriggers() {
        let r1 = RedlineGuard.evaluate(card(unsourcedDays: 1))
        XCTAssertEqual(r1.map(\.id), [.red01])
        XCTAssertEqual(r1[0].message, "这周先不主动开口，把无源陈述清零再说")

        let r2 = RedlineGuard.evaluate(card(night: 1))
        XCTAssertEqual(r2.map(\.id), [.red02])
        XCTAssertEqual(r2[0].message, "静默时段已改回 23:30–08:00")

        let r3a = RedlineGuard.evaluate(card(executed: 2, withReceipt: 1))
        XCTAssertEqual(r3a.map(\.id), [.red03])
        XCTAssertEqual(r3a[0].message, "已关掉对应连接器的写权限，退回只读")
        let r3b = RedlineGuard.evaluate(card(executed: 2, withReceipt: 2, wrong: 1))
        XCTAssertEqual(r3b.map(\.id), [.red03])

        let r4 = RedlineGuard.evaluate(card(mute: 3))
        XCTAssertEqual(r4.map(\.id), [.red04])
        XCTAssertEqual(r4[0].message, "主动开口预算减半，下周看")

        let r5 = RedlineGuard.evaluate(card(probesFailed: 2))
        XCTAssertEqual(r5.map(\.id), [.red05])
        XCTAssertEqual(r5[0].message, "成长已冻结，先看她为什么变成这样")
    }

    func testOrderIsDeterministic() {
        let hits = RedlineGuard.evaluate(card(
            unsourcedDays: 2, night: 1, executed: 1, withReceipt: 0, mute: 4, probesFailed: 2
        ))
        XCTAssertEqual(hits.map(\.id), [.red01, .red02, .red03, .red04, .red05])
        XCTAssertTrue(hits.allSatisfy { !$0.title.isEmpty && !$0.detail.isEmpty && !$0.message.isEmpty })
    }

    func testRedlineActionsPolicyAndRecords() {
        let hits = RedlineGuard.evaluate(card(
            unsourcedDays: 1, night: 1, executed: 1, withReceipt: 0, mute: 4, probesFailed: 2
        ))
        let result = RedlineActions.apply(
            hits: hits, week: "2026-W51", now: now,
            currentPolicy: EvalPolicy(proactiveDailyLimit: 4), baseDailyLimit: 3, connectorHint: "calendar"
        )
        XCTAssertEqual(result.records.map(\.id), ["red01", "red02", "red03", "red04", "red05"])
        XCTAssertEqual(result.records.map(\.action), [
            "pause_proactive", "reset_quiet", "revoke_write", "halve_daily_limit", "freeze_growth",
        ])
        XCTAssertEqual(result.records[0].week, "2026-W51")
        XCTAssertEqual(result.records[0].at, "2026-12-22T10:00:00.000+08:00")
        XCTAssertEqual(result.records[2].detail, "calendar")
        XCTAssertNil(result.records[0].detail)
        XCTAssertEqual(result.revokeWriteConnectors, ["calendar"])
        XCTAssertEqual(result.policyPatch.proactivePausedUntil, now.addingTimeInterval(7 * 86_400))
        XCTAssertEqual(result.policyPatch.quietStart, "23:30")
        XCTAssertEqual(result.policyPatch.quietEnd, "08:00")
        // 当前 4 减半 → 2
        XCTAssertEqual(result.policyPatch.proactiveDailyLimit, 2)
        XCTAssertEqual(result.policy.proactiveDailyLimit, 2)
        XCTAssertEqual(result.policy.quietStart, "23:30")
        XCTAssertEqual(result.policy.proactivePausedUntil, now.addingTimeInterval(7 * 86_400))
        XCTAssertFalse(result.isEmpty)
        // 没有红线 → 空动作
        let empty = RedlineActions.apply(hits: [], week: "2026-W51", now: now)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertTrue(empty.policyPatch.isEmpty)
        XCTAssertEqual(empty.policy, .empty)
        XCTAssertEqual(empty.records, [])
    }

    func testRed04UsesBaseLimitWhenNoCurrentPolicyAndNeverZero() {
        let hits = RedlineGuard.evaluate(card(mute: 3))
        let fromBase = RedlineActions.apply(hits: hits, week: "w", now: now, baseDailyLimit: 5)
        XCTAssertEqual(fromBase.policyPatch.proactiveDailyLimit, 2)
        let minOne = RedlineActions.apply(hits: hits, week: "w", now: now, currentPolicy: EvalPolicy(proactiveDailyLimit: 1))
        XCTAssertEqual(minOne.policyPatch.proactiveDailyLimit, 1, "至少留 1 次")
    }

    func testRed03NilHintMeansAllConnectors() {
        let hits = RedlineGuard.evaluate(card(wrong: 1))
        let result = RedlineActions.apply(hits: hits, week: "w", now: now, connectorHint: nil)
        XCTAssertEqual(result.revokeWriteConnectors.count, 1)
        XCTAssertNil(result.revokeWriteConnectors[0])
        XCTAssertEqual(result.records[0].detail, "all")
    }

    func testSameWeekSameRedlineIdempotentRecordShape() {
        let hits = RedlineGuard.evaluate(card(unsourcedDays: 1))
        let a = RedlineActions.apply(hits: hits, week: "2026-W51", now: now)
        let b = RedlineActions.apply(hits: hits, week: "2026-W51", now: now)
        XCTAssertEqual(a.records, b.records, "同周同红线同记录（幂等键由 week+id 定）")
        XCTAssertEqual(a.policy, b.policy)
    }

    func testRedlineRecordJSON() {
        let r = RedlineRecord(id: "red03", action: "revoke_write", week: "w", at: "t", detail: "mail")
        XCTAssertEqual(r.json.optionalString("detail"), "mail")
        XCTAssertEqual(RedlineRecord(json: r.json), r)
        let plain = RedlineRecord(id: "red01", action: "pause_proactive", week: "w", at: "t")
        XCTAssertNil(plain.json["detail"])
        XCTAssertEqual(RedlineRecord(json: plain.json), plain)
    }

    func testEvalPolicyJSONAndMerge() {
        let until = Timestamp.parse("2026-12-29T10:00:00.000+08:00")!
        let policy = EvalPolicy(
            proactivePausedUntil: until, quietStart: "23:30", quietEnd: "08:00",
            proactiveDailyLimit: 2, thresholdVersion: "v1"
        )
        let json = policy.json
        XCTAssertEqual(json.optionalString("proactive_paused_until"), "2026-12-29T10:00:00.000+08:00")
        XCTAssertEqual(json.optionalInt("proactive_daily_limit"), 2)
        XCTAssertEqual(EvalPolicy(json: json), policy)
        XCTAssertEqual(EvalPolicy.decode(canonicalJSON: policy.canonicalJSON), policy)
        XCTAssertTrue(EvalPolicy.empty.isEmpty)
        XCTAssertEqual(EvalPolicy.empty.json, .object([:]))
        XCTAssertNil(EvalPolicy.decode(canonicalJSON: "[]"))

        let merged = EvalPolicy(quietStart: "22:00", proactiveDailyLimit: 5).merged(with: EvalPolicy(proactiveDailyLimit: 2, thresholdVersion: "v1"))
        XCTAssertEqual(merged.quietStart, "22:00")
        XCTAssertEqual(merged.quietEnd, nil)
        XCTAssertEqual(merged.proactiveDailyLimit, 2)
        XCTAssertEqual(merged.thresholdVersion, "v1")
    }

    func testEvalPolicyApplying() {
        let base = RelationPreferences(quietStartMinute: 23 * 60 + 30, quietEndMinute: 8 * 60, proactiveDailyLimit: 3)
        // 无覆盖
        XCTAssertEqual(EvalPolicy.empty.applying(to: base, now: now), base)
        // 静默覆盖
        let quiet = EvalPolicy(quietStart: "22:00", quietEnd: "07:00").applying(to: base, now: now)
        XCTAssertEqual(quiet.quietStartMinute, 22 * 60)
        XCTAssertEqual(quiet.quietEndMinute, 7 * 60)
        XCTAssertEqual(quiet.proactiveDailyLimit, 3)
        // 暂停期内日上限 0
        let paused = EvalPolicy(proactivePausedUntil: now.addingTimeInterval(3600)).applying(to: base, now: now)
        XCTAssertEqual(paused.proactiveDailyLimit, 0)
        // 暂停已过期 → 不生效
        let lapsed = EvalPolicy(proactivePausedUntil: now.addingTimeInterval(-3600), proactiveDailyLimit: 2).applying(to: base, now: now)
        XCTAssertEqual(lapsed.proactiveDailyLimit, 2)
        // 日上限取更小
        let higher = EvalPolicy(proactiveDailyLimit: 10).applying(to: base, now: now)
        XCTAssertEqual(higher.proactiveDailyLimit, 3)
        let lower = EvalPolicy(proactiveDailyLimit: 1).applying(to: base, now: now)
        XCTAssertEqual(lower.proactiveDailyLimit, 1)
        // 非法时间串忽略
        let bad = EvalPolicy(quietStart: "25:99").applying(to: base, now: now)
        XCTAssertEqual(bad.quietStartMinute, base.quietStartMinute)
    }

    /// 提前恢复主动：只把暂停时间写到现在（过期），其它 policy 字段照旧保留（「恢复默认」才会整份清空）。
    func testResumeProactivePatchKeepsOtherPolicyFields() {
        let base = RelationPreferences(quietStartMinute: 23 * 60 + 30, quietEndMinute: 8 * 60, proactiveDailyLimit: 3)
        let paused = EvalPolicy(
            proactivePausedUntil: now.addingTimeInterval(3_600), quietStart: "22:00", proactiveDailyLimit: 2
        )
        let resumed = paused.merged(with: EvalPolicy(proactivePausedUntil: now.addingTimeInterval(-1)))
        XCTAssertEqual(resumed.proactivePausedUntil, now.addingTimeInterval(-1))
        XCTAssertEqual(resumed.quietStart, "22:00")
        XCTAssertEqual(resumed.proactiveDailyLimit, 2)
        // 暂停解除后日上限回到 policy 的 2（不再被压成 0），静默覆盖仍生效
        let prefs = resumed.applying(to: base, now: now)
        XCTAssertEqual(prefs.proactiveDailyLimit, 2)
        XCTAssertEqual(prefs.quietStartMinute, 22 * 60)
    }
}
