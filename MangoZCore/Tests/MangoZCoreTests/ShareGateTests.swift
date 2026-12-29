import XCTest
import MangoZKit
@testable import MangoZCore

/// P11.3：随口说（share）门 2 额度分支 + 预算快照字段（与事务开口互不挤占）。
final class ShareGateTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = tz
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = 0
        return components.date!
    }

    func testShareLimitDerivedFromProactiveLevel() {
        XCTAssertEqual(WakeLimits.shareDailyLimit(forProactiveLimit: 0), 0, "暂停档 → 0")
        XCTAssertEqual(WakeLimits.shareDailyLimit(forProactiveLimit: 1), 1, "安静档 1")
        XCTAssertEqual(WakeLimits.shareDailyLimit(forProactiveLimit: 3), 2, "适度档 2")
        XCTAssertEqual(WakeLimits.shareDailyLimit(forProactiveLimit: 5), 4, "积极档 4")
    }

    func testShareBudgetIndependentOfProactive() {
        let now = date(2026, 12, 21, 14, 0)
        let tomorrow = date(2026, 12, 22, 8, 0)
        let shareBudget = WakeBudgetSnapshot(shareUsed: 1, shareLimit: 2)
        XCTAssertEqual(
            WakeGate.canSpeak(now: now, timeZone: tz, budget: shareBudget, isShare: true),
            .pass,
            "适度档 share 2 次/天，第 2 次仍可开口"
        )
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: now, timeZone: tz,
                budget: WakeBudgetSnapshot(shareUsed: 2, shareLimit: 2), isShare: true
            ),
            .deferred(.budget, until: tomorrow),
            "share 额度用完 → defer 到次日 08:00"
        )
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: now, timeZone: tz,
                budget: WakeBudgetSnapshot(proactiveSpeakUsed: 2, shareUsed: 2, shareLimit: 2),
                isShare: true
            ),
            .deferred(.budget, until: tomorrow),
            "share 独立上限：事务额度剩 1 也不放宽 share"
        )
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: now, timeZone: tz,
                budget: WakeBudgetSnapshot(shareUsed: 4, shareLimit: 2)
            ),
            .pass,
            "share 超限不挡事务开口"
        )
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: now, timeZone: tz,
                budget: WakeBudgetSnapshot(proactiveSpeakUsed: 3, shareUsed: 0, shareLimit: 2),
                isShare: true
            ),
            .pass,
            "事务额度用满不挡 share"
        )
    }

    func testShareStillObeysQuietUserBusyAndRecentChat() {
        let afternoon = date(2026, 12, 21, 14, 0)
        let budget = WakeBudgetSnapshot(shareUsed: 0, shareLimit: 2)
        let quiet = date(2026, 12, 21, 23, 40)
        XCTAssertEqual(
            WakeGate.canSpeak(now: quiet, timeZone: tz, budget: budget, isShare: true),
            .deferred(.quiet, until: date(2026, 12, 22, 8, 0)),
            "静默时段 share 同样不开口"
        )
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: afternoon, timeZone: tz, budget: budget, userBusy: true, isShare: true
            ),
            .deferred(.userBusy, until: nil)
        )
        let lastChat = date(2026, 12, 21, 13, 30)
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: afternoon, timeZone: tz, lastChatAt: lastChat, budget: budget, isShare: true
            ),
            .deferred(.recentChat, until: lastChat.addingTimeInterval(WakeLimits.chatCooldown)),
            "没豁免时 share 也吃 1h 冷却"
        )
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: afternoon, timeZone: tz, lastChatAt: lastChat, budget: budget,
                recentChatExempt: true, isShare: true
            ),
            .pass,
            "她约好的时间（自定唤醒 / 自记自醒）豁免冷却"
        )
    }

    func testSharePausedWhenProactiveLimitZero() {
        let now = date(2026, 12, 21, 14, 0)
        let paused = RelationPreferences(proactiveDailyLimit: 0)
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: now, timeZone: tz,
                budget: WakeBudgetSnapshot(shareUsed: 0, shareLimit: 2),
                preferences: paused, isShare: true
            ),
            .deferred(.budget, until: date(2026, 12, 22, 8, 0)),
            "暂停主动（上限 0）时 share 一并停"
        )
    }

    func testMorningBriefChecksKeepOwnBranch() {
        let now = date(2026, 12, 21, 14, 0)
        let tomorrow = date(2026, 12, 22, 8, 0)
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: now, timeZone: tz,
                budget: WakeBudgetSnapshot(morningBriefUsed: 1), isMorningBrief: true
            ),
            .silent(.briefUsed)
        )
        XCTAssertEqual(
            WakeGate.canSpeak(
                now: now, timeZone: tz,
                budget: WakeBudgetSnapshot(proactiveSpeakUsed: 3), isMorningBrief: true
            ),
            .deferred(.budget, until: tomorrow)
        )
    }

    func testBudgetSnapshotShareRemainingAndDefaults() {
        XCTAssertEqual(WakeBudgetSnapshot.empty.shareLimit, 2, "缺省适度档 share 2")
        XCTAssertEqual(WakeBudgetSnapshot.empty.shareRemaining, 2)
        XCTAssertEqual(
            WakeBudgetSnapshot(shareUsed: 3, shareLimit: 2).shareRemaining, 0, "剩余不为负"
        )
        XCTAssertEqual(
            WakeBudgetSnapshot(shareUsed: 1, shareLimit: 4).shareRemaining, 3
        )
        // 旧构造参数不受影响（缺省 share 字段）
        let legacy = WakeBudgetSnapshot(
            proactiveSpeakUsed: 2, morningBriefUsed: 1,
            urgentReminderUsed: 1, selfWakeUsed: 5
        )
        XCTAssertEqual(legacy.shareUsed, 0)
        XCTAssertEqual(legacy.shareLimit, 2)
        XCTAssertEqual(legacy.proactiveSpeakRemaining, 1)
    }
}
