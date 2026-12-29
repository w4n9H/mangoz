import XCTest
import MangoZKit
@testable import MangoZCore

/// P4.1：三道门纯函数（门 1 有事 / 门 2 能说 / 门 3 说得出处）+ 预算快照。
final class WakeGateTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = tz
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        return components.date!
    }

    // MARK: - 门 1 · 有事吗

    func testMatterRequiresEvidenceOnLedger() {
        let existing: Set<Int64> = [10, 11, 12]
        XCTAssertEqual(WakeGate.matter(evidenceSeqs: [10], existingSeqs: existing), .pass)
        XCTAssertEqual(WakeGate.matter(evidenceSeqs: [10, 11], existingSeqs: existing), .pass)
        XCTAssertEqual(WakeGate.matter(evidenceSeqs: [], existingSeqs: existing), .silent(.noThing))
        XCTAssertEqual(WakeGate.matter(evidenceSeqs: [99], existingSeqs: existing), .silent(.noThing))
        XCTAssertEqual(WakeGate.matter(evidenceSeqs: [10, 99], existingSeqs: existing), .silent(.noThing),
                       "有一条证据不在账上就不过")
        XCTAssertEqual(
            WakeGate.matter(evidenceSeqs: [10], existingSeqs: existing, merelyWantsToTalk: true),
            .silent(.noThing),
            "只是想说两句不算有事"
        )
        XCTAssertEqual(WakeGate.matter(evidenceSeqs: [10], existingSeqs: []), .silent(.noThing))
    }

    // MARK: - P11.3 门 1 自记归属

    func testMatterSelfNoteOwnerUsesSourceSeqsAsReason() {
        let existing: Set<Int64> = [10, 11]
        XCTAssertEqual(
            WakeGate.matter(evidenceSeqs: [10], existingSeqs: existing, ownerKind: .selfNote),
            .pass
        )
        XCTAssertEqual(
            WakeGate.matter(
                evidenceSeqs: [10, 11], existingSeqs: existing,
                merelyWantsToTalk: true, ownerKind: .selfNote
            ),
            .pass,
            "自记即由头；merelyWantsToTalk 只对非自记路径生效"
        )
        XCTAssertEqual(
            WakeGate.matter(evidenceSeqs: [], existingSeqs: existing, ownerKind: .selfNote),
            .silent(.noThing)
        )
        XCTAssertEqual(
            WakeGate.matter(evidenceSeqs: [10, 99], existingSeqs: existing, ownerKind: .selfNote),
            .silent(.noThing),
            "有一条出处不在账上就不过"
        )
        XCTAssertEqual(
            WakeGate.matter(
                evidenceSeqs: [10], existingSeqs: existing,
                merelyWantsToTalk: true, ownerKind: .prospect
            ),
            .silent(.noThing),
            "prospect 口径不变"
        )
    }

    // MARK: - 门 2 · 能说吗

    func testSpeakAllowedDaytimeAwayFromRecentChat() {
        let now = date(2026, 12, 21, 14, 0)
        let lastChat = date(2026, 12, 21, 12, 0)
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, lastChatAt: lastChat),
            .pass
        )
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, lastChatAt: nil),
            .pass
        )
    }

    func testQuietHoursBoundaryAndDeferral() {
        // 23:29:59 还能说；23:30:00 起静默
        let beforeQuiet = date(2026, 12, 21, 23, 29, 59)
        XCTAssertEqual(WakeGate.canSpeak(now: beforeQuiet, timeZone: tz), .pass)

        let atQuietStart = date(2026, 12, 21, 23, 30)
        let nextMorning = date(2026, 12, 22, 8, 0)
        XCTAssertEqual(
            WakeGate.canSpeak(now: atQuietStart, timeZone: tz),
            .deferred(.quiet, until: nextMorning)
        )

        let midQuiet = date(2026, 12, 22, 7, 59, 59)
        XCTAssertEqual(
            WakeGate.canSpeak(now: midQuiet, timeZone: tz),
            .deferred(.quiet, until: date(2026, 12, 22, 8, 0))
        )

        let atMorning = date(2026, 12, 22, 8, 0)
        XCTAssertEqual(WakeGate.canSpeak(now: atMorning, timeZone: tz), .pass)
    }

    func testRecentChatCooldownExactBoundary() {
        let lastChat = date(2026, 12, 21, 10, 0)
        let justInside = date(2026, 12, 21, 10, 59, 59)
        XCTAssertEqual(
            WakeGate.canSpeak(now: justInside, timeZone: tz, lastChatAt: lastChat),
            .deferred(.recentChat, until: date(2026, 12, 21, 11, 0))
        )
        let exact = date(2026, 12, 21, 11, 0)
        XCTAssertEqual(
            WakeGate.canSpeak(now: exact, timeZone: tz, lastChatAt: lastChat),
            .pass,
            "刚聊过 1 小时整可以开口"
        )
    }

    func testScheduledWakeBypassesRecentChatCooldownButNotQuietOrBudget() {
        let lastChat = date(2026, 12, 21, 10, 0)
        let now = date(2026, 12, 21, 10, 1)
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, lastChatAt: lastChat),
            .deferred(.recentChat, until: date(2026, 12, 21, 11, 0)),
            "普通主动开口仍受刚聊过 1h 冷却"
        )
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: now, timeZone: tz, lastChatAt: lastChat, recentChatExempt: true
            ),
            .pass,
            "用户约好的自醒 / 到期承诺到点就说，不被刚聊过挡住"
        )
        // 静默时段与每日主动预算不豁免
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: date(2026, 12, 21, 23, 30), timeZone: tz,
                lastChatAt: lastChat, recentChatExempt: true
            ),
            .deferred(.quiet, until: date(2026, 12, 22, 8, 0))
        )
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: now, timeZone: tz, lastChatAt: lastChat,
                budget: WakeBudgetSnapshot(proactiveSpeakUsed: 3), recentChatExempt: true
            ),
            .deferred(.budget, until: date(2026, 12, 22, 8, 0))
        )
    }

    func testProactiveSpeakBudgetThreePerDay() {
        let now = date(2026, 12, 21, 14, 0)
        let tomorrowMorning = date(2026, 12, 22, 8, 0)
        let twoUsed = WakeBudgetSnapshot(proactiveSpeakUsed: 2)
        XCTAssertEqual(WakeGate.canSpeak(now: now, timeZone: tz, budget: twoUsed), .pass)
        let threeUsed = WakeBudgetSnapshot(proactiveSpeakUsed: 3)
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, budget: threeUsed),
            .deferred(.budget, until: tomorrowMorning)
        )
        // 预算不豁免清晨简报：清晨简报也计入主动开口
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, budget: threeUsed, isMorningBrief: true),
            .deferred(.budget, until: tomorrowMorning)
        )
    }

    func testMorningBriefOncePerDay() {
        let now = date(2026, 12, 21, 8, 0)
        let once = WakeBudgetSnapshot(morningBriefUsed: 1)
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, budget: once, isMorningBrief: true),
            .silent(.briefUsed)
        )
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, budget: .empty, isMorningBrief: true),
            .pass
        )
    }

    func testUserBusyTakesPriority() {
        let now = date(2026, 12, 21, 14, 0)
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, userBusy: true),
            .deferred(.userBusy, until: nil)
        )
        // 静默时段 + userBusy 同时成立时先报用户占用（调度器下一 tick 再评）
        XCTAssertEqual(
            WakeGate.canSpeak(now: date(2026, 12, 21, 23, 40), timeZone: tz, userBusy: true),
            .deferred(.userBusy, until: nil)
        )
    }

    func testUrgentQuietExceptionMaxOncePerDay() {
        XCTAssertTrue(WakeGate.urgentExceptionAllowed(isUrgentExpiring: true, urgentReminderUsed: 0))
        XCTAssertFalse(WakeGate.urgentExceptionAllowed(isUrgentExpiring: true, urgentReminderUsed: 1))
        XCTAssertFalse(WakeGate.urgentExceptionAllowed(isUrgentExpiring: false, urgentReminderUsed: 0))
        // 静默时段即使 urgent 也不在夜里开口：仍然延迟到 08:00，次日是否放行由预算 / 队列决定
        XCTAssertEqual(
            WakeGate.canSpeak(now: date(2026, 12, 21, 23, 45), timeZone: tz),
            .deferred(.quiet, until: date(2026, 12, 22, 8, 0))
        )
    }

    // MARK: - 门 3 · 说得出处吗

    func testEvidenceRequiresNonEmptyKnownSeqs() {
        let allowed: Set<Int64> = [10, 11, 12]
        XCTAssertEqual(WakeGate.evidence(evidenceSeqs: [10], allowedSeqs: allowed), .pass)
        XCTAssertEqual(WakeGate.evidence(evidenceSeqs: [], allowedSeqs: allowed), .silent(.noSource))
        XCTAssertEqual(WakeGate.evidence(evidenceSeqs: [99], allowedSeqs: allowed), .silent(.noSource))
        XCTAssertEqual(WakeGate.evidence(evidenceSeqs: [10, 99], allowedSeqs: allowed), .silent(.noSource),
                       "只要有一条出处不在允许集合就不过")
        XCTAssertEqual(WakeGate.evidence(evidenceSeqs: [10], allowedSeqs: []), .silent(.noSource))
        XCTAssertEqual(WakeGate.evidence(evidenceSeqs: [0], allowedSeqs: allowed), .silent(.noSource))
    }

    // MARK: - 预算快照与结果形状

    func testBudgetSnapshotRemainingAndReasons() {
        let budget = WakeBudgetSnapshot(
            proactiveSpeakUsed: 2, morningBriefUsed: 1,
            urgentReminderUsed: 1, selfWakeUsed: WakeLimits.selfWakeDailyLimit
        )
        XCTAssertEqual(budget.proactiveSpeakRemaining, 1)
        XCTAssertEqual(budget.morningBriefRemaining, 0)
        XCTAssertEqual(budget.urgentReminderRemaining, 0)
        XCTAssertEqual(budget.selfWakeRemaining, 0)
        XCTAssertEqual(WakeBudgetSnapshot.empty.proactiveSpeakRemaining, 3)

        XCTAssertEqual(WakeGateResult.pass.passed, true)
        XCTAssertEqual(WakeGateResult.pass.reason, .allPass)
        XCTAssertEqual(WakeGateResult.silent(.noThing).passed, false)
        XCTAssertEqual(WakeGateResult.silent(.noThing).reason, .noThing)
        XCTAssertNil(WakeGateResult.silent(.noThing).deferredUntil)
        let deferred = WakeGateResult.deferred(.quiet, until: date(2026, 12, 22, 8, 0))
        XCTAssertFalse(deferred.passed)
        XCTAssertEqual(deferred.reason, .quiet)
        XCTAssertEqual(deferred.deferredUntil, date(2026, 12, 22, 8, 0))
    }

    // MARK: - P6.5 偏好参数（主动档位 / 自定义静默）

    func testPreferencesProactiveLimitDaily() {
        let now = date(2026, 12, 21, 14, 0)
        let tomorrow = date(2026, 12, 22, 8, 0)
        let quiet = RelationPreferences(proactiveDailyLimit: 1)
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, budget: WakeBudgetSnapshot(proactiveSpeakUsed: 0), preferences: quiet),
            .pass
        )
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, budget: WakeBudgetSnapshot(proactiveSpeakUsed: 1), preferences: quiet),
            .deferred(.budget, until: tomorrow),
            "安静档 1 次/天，第 2 次 deferred"
        )
        let active = RelationPreferences(proactiveDailyLimit: 5)
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, budget: WakeBudgetSnapshot(proactiveSpeakUsed: 4), preferences: active),
            .pass,
            "积极档 5 次/天，第 5 次仍可开口"
        )
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, budget: WakeBudgetSnapshot(proactiveSpeakUsed: 5), preferences: active),
            .deferred(.budget, until: tomorrow)
        )
        // 默认档（3/天）不变
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, budget: WakeBudgetSnapshot(proactiveSpeakUsed: 2)),
            .pass
        )
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, budget: WakeBudgetSnapshot(proactiveSpeakUsed: 3)),
            .deferred(.budget, until: tomorrow)
        )
    }

    func testCustomQuietWindowDeferral() {
        let prefs = RelationPreferences(quietStartMinute: 22 * 60, quietEndMinute: 7 * 60)
        XCTAssertEqual(
            WakeGate.canSpeak(now: date(2026, 12, 21, 21, 59), timeZone: tz, preferences: prefs),
            .pass
        )
        XCTAssertEqual(
            WakeGate.canSpeak(now: date(2026, 12, 21, 22, 0), timeZone: tz, preferences: prefs),
            .deferred(.quiet, until: date(2026, 12, 22, 7, 0))
        )
        XCTAssertEqual(
            WakeGate.canSpeak(now: date(2026, 12, 22, 6, 30), timeZone: tz, preferences: prefs),
            .deferred(.quiet, until: date(2026, 12, 22, 7, 0))
        )
        XCTAssertEqual(
            WakeGate.canSpeak(now: date(2026, 12, 22, 7, 0), timeZone: tz, preferences: prefs),
            .pass
        )
    }

    func testBudgetSnapshotCustomProactiveLimit() {
        XCTAssertEqual(
            WakeBudgetSnapshot(proactiveSpeakUsed: 4, proactiveLimit: 5).proactiveSpeakRemaining, 1
        )
        XCTAssertEqual(
            WakeBudgetSnapshot(proactiveSpeakUsed: 5, proactiveLimit: 5).proactiveSpeakRemaining, 0
        )
        XCTAssertEqual(
            WakeBudgetSnapshot(proactiveSpeakUsed: 2, proactiveLimit: 1).proactiveSpeakRemaining, 0,
            "剩余不为负"
        )
        XCTAssertEqual(WakeBudgetSnapshot(proactiveSpeakUsed: 1).proactiveLimit, 3)
    }
    // MARK: - P7.3 评估策略叠加偏好

    func testPausedPolicyZeroLimitBlocksProactiveSpeak() {
        // RED01 降级后 policy 把日上限压到 0（当天不再主动开口）
        let paused = RelationPreferences(proactiveDailyLimit: 0)
        let now = date(2026, 12, 21, 14, 0)
        let tomorrow = date(2026, 12, 22, 8, 0)
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: now, timeZone: tz,
                budget: WakeBudgetSnapshot(proactiveSpeakUsed: 0), preferences: paused
            ),
            .deferred(.budget, until: tomorrow)
        )
        // RED04 减半后的上限 1 照样按预算走
        let halved = RelationPreferences(proactiveDailyLimit: 1)
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: now, timeZone: tz,
                budget: WakeBudgetSnapshot(proactiveSpeakUsed: 0), preferences: halved
            ),
            .pass
        )
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: now, timeZone: tz,
                budget: WakeBudgetSnapshot(proactiveSpeakUsed: 1), preferences: halved
            ),
            .deferred(.budget, until: tomorrow)
        )
    }

}
