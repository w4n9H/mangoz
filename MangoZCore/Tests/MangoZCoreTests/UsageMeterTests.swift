import XCTest
@testable import MangoZCore

private final class UsageTestClock: Clock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date) {
        self.current = date
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

/// P3.4：`UsageMeter`（按天 / 周计数；ask 2 次/天先接，跨日 / 跨周重置）。
final class UsageMeterTests: XCTestCase {
    private let timeZone = TimeZone(secondsFromGMT: 8 * 3600)!

    private func date(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = timeZone
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        return components.date!
    }

    func testAutoRevisionPolicyIsThreePerISOWeek() async {
        XCTAssertEqual(UsageMeter.autoRevisionPolicy, UsagePolicy(limit: 3, period: .week))
        // 2026-12-16 周三（ISO 2026-W51）
        let clock = UsageTestClock(date(year: 2026, month: 12, day: 16, hour: 12, minute: 0))
        let meter = UsageMeter(clock: clock, timeZone: timeZone)
        let policy = await meter.policy(for: "auto_revision")
        XCTAssertEqual(policy, UsagePolicy(limit: 3, period: .week))
        let remaining0 = await meter.remaining("auto_revision")
        XCTAssertEqual(remaining0, 3)
        for _ in 0..<3 {
            let ok = await meter.tryConsume("auto_revision")
            XCTAssertTrue(ok)
        }
        let used = await meter.used("auto_revision")
        XCTAssertEqual(used, 3)
        let fourth = await meter.tryConsume("auto_revision")
        XCTAssertFalse(fourth, "第 4 条自动修订超周预算")
        let remaining = await meter.remaining("auto_revision")
        XCTAssertEqual(remaining, 0)

        // 同一 ISO 周跨到周一前仍受上限
        clock.advance(4 * 24 * 3600) // 2026-12-20 周日 12:00
        let stillBlocked = await meter.tryConsume("auto_revision")
        XCTAssertFalse(stillBlocked)

        // 下一 ISO 周（周一 12:00）重置
        clock.advance(24 * 3600)
        let resetRemaining = await meter.remaining("auto_revision")
        XCTAssertEqual(resetRemaining, 3)
        let nextWeek = await meter.tryConsume("auto_revision")
        XCTAssertTrue(nextWeek)

        // 回填：重启后不重置
        let restarted = UsageMeter(clock: clock, timeZone: timeZone)
        await restarted.hydrate(kind: "auto_revision", used: 3)
        let restartedRemaining = await restarted.remaining("auto_revision")
        XCTAssertEqual(restartedRemaining, 0)
        let blockedAfterHydrate = await restarted.tryConsume("auto_revision")
        XCTAssertFalse(blockedAfterHydrate)
    }

    func testDefaultAskPolicyIsTwoPerDay() async {
        let meter = UsageMeter()
        let policy = await meter.policy(for: "ask")
        XCTAssertEqual(policy, UsagePolicy(limit: 2, period: .day))
        let unknown = await meter.policy(for: "wake_schedule")
        XCTAssertNil(unknown, "未知 kind 不设默认上限")
    }

    func testP4DefaultPoliciesAndDayReset() async {
        let clock = UsageTestClock(date(year: 2026, month: 12, day: 21, hour: 9, minute: 0))
        let meter = UsageMeter(clock: clock, timeZone: timeZone)
        let selfWake = await meter.policy(for: "self_wake")
        let speak = await meter.policy(for: "proactive_speak")
        let brief = await meter.policy(for: "morning_brief")
        let urgent = await meter.policy(for: "urgent_reminder")
        XCTAssertEqual(selfWake, UsagePolicy(limit: WakeLimits.selfWakeDailyLimit, period: .day))
        XCTAssertEqual(speak, UsagePolicy(limit: 3, period: .day))
        XCTAssertEqual(brief, UsagePolicy(limit: 1, period: .day))
        XCTAssertEqual(urgent, UsagePolicy(limit: 1, period: .day))

        let selfWakeRemaining = await meter.remaining("self_wake")
        let speakRemaining = await meter.remaining("proactive_speak")
        let briefRemaining = await meter.remaining("morning_brief")
        let urgentRemaining = await meter.remaining("urgent_reminder")
        XCTAssertEqual(selfWakeRemaining, WakeLimits.selfWakeDailyLimit)
        XCTAssertEqual(speakRemaining, 3)
        XCTAssertEqual(briefRemaining, 1)
        XCTAssertEqual(urgentRemaining, 1)

        for _ in 0..<3 {
            let ok = await meter.tryConsume("proactive_speak")
            XCTAssertTrue(ok)
        }
        let fourth = await meter.tryConsume("proactive_speak")
        XCTAssertFalse(fourth)
        let usedSpeak = await meter.used("proactive_speak")
        XCTAssertEqual(usedSpeak, 3)

        clock.advance(23 * 3600 + 59 * 60) // 次日 08:59（跨自然日）
        let nextDay = await meter.remaining("proactive_speak")
        XCTAssertEqual(nextDay, 3, "按自然日重置")
    }

    func testRecordAllowsOverflowAndHydrateRestoresBudget() async {
        let clock = UsageTestClock(date(year: 2026, month: 12, day: 21, hour: 10, minute: 0))
        let meter = UsageMeter(clock: clock, timeZone: timeZone)
        let limit = WakeLimits.selfWakeDailyLimit
        await meter.hydrate(kind: "self_wake", used: limit - 1)
        let remainingAfterHydrate = await meter.remaining("self_wake")
        XCTAssertEqual(remainingAfterHydrate, 1)
        let lastInBudget = await meter.tryConsume("self_wake")
        XCTAssertTrue(lastInBudget)
        let overBudget = await meter.tryConsume("self_wake")
        XCTAssertFalse(overBudget, "第 \(limit + 1) 次正常拦截（走审批卡）")

        // 批准后的溢出：record 无条件计数（不设上限）
        await meter.record("self_wake")
        let used = await meter.used("self_wake")
        let remaining = await meter.remaining("self_wake")
        XCTAssertEqual(used, limit + 1)
        XCTAssertEqual(remaining, 0)

        // 重启回填：新 meter + hydrate 后预算不重置
        let restarted = UsageMeter(clock: clock, timeZone: timeZone)
        await restarted.hydrate(kind: "self_wake", used: limit)
        let restartedRemaining = await restarted.remaining("self_wake")
        XCTAssertEqual(restartedRemaining, 0)
        let next = await restarted.tryConsume("self_wake")
        XCTAssertFalse(next)
    }

    func testAskAllowedTwicePerDayThenBlocked() async {
        let clock = UsageTestClock(date(year: 2026, month: 12, day: 18, hour: 9, minute: 0))
        let meter = UsageMeter(clock: clock, timeZone: timeZone)
        let remaining0 = await meter.remaining("ask")
        XCTAssertEqual(remaining0, 2)
        let first = await meter.tryConsume("ask")
        let second = await meter.tryConsume("ask")
        let third = await meter.tryConsume("ask")
        XCTAssertTrue(first)
        XCTAssertTrue(second)
        XCTAssertFalse(third, "同日第 3 次超预算")
        let used = await meter.used("ask")
        let remaining = await meter.remaining("ask")
        XCTAssertEqual(used, 2)
        XCTAssertEqual(remaining, 0)
        let blockedAgain = await meter.tryConsume("ask")
        XCTAssertFalse(blockedAgain)
        let usedAfter = await meter.used("ask")
        XCTAssertEqual(usedAfter, 2, "被拒的不计数")
    }

    func testDailyBudgetResetsAfterMidnight() async {
        let clock = UsageTestClock(date(year: 2026, month: 12, day: 18, hour: 23, minute: 59))
        let meter = UsageMeter(clock: clock, timeZone: timeZone)
        let a = await meter.tryConsume("ask")
        let b = await meter.tryConsume("ask")
        XCTAssertTrue(a && b)
        clock.advance(30)
        let stillBlocked = await meter.tryConsume("ask")
        XCTAssertFalse(stillBlocked, "23:59:30 仍属同一天")

        clock.advance(70) // 00:00:40 次日
        let remaining = await meter.remaining("ask")
        XCTAssertEqual(remaining, 2, "跨自然日重置")
        let nextDay = await meter.tryConsume("ask")
        let used = await meter.used("ask")
        XCTAssertTrue(nextDay)
        XCTAssertEqual(used, 1, "新的一天从 1 开始算")
    }

    func testWeeklyPolicyResetsOnNextISOWeek() async {
        // 2026-12-16 是周三（ISO 2026-W51：周一 12-14 ~ 周日 12-20）
        let clock = UsageTestClock(date(year: 2026, month: 12, day: 16, hour: 12, minute: 0))
        let meter = UsageMeter(
            clock: clock, timeZone: timeZone,
            policies: ["revision": UsagePolicy(limit: 3, period: .week)]
        )
        for _ in 0..<3 {
            let ok = await meter.tryConsume("revision")
            XCTAssertTrue(ok)
        }
        let blocked = await meter.tryConsume("revision")
        XCTAssertFalse(blocked)
        let remaining = await meter.remaining("revision")
        XCTAssertEqual(remaining, 0)

        clock.advance(4 * 24 * 3600) // 2026-12-20 周日 12:00，仍是同一 ISO 周
        let stillBlocked = await meter.tryConsume("revision")
        XCTAssertFalse(stillBlocked, "周日仍属同一 ISO 周")

        clock.advance(24 * 3600) // 2026-12-21 周一 12:00，新的一周
        let resetRemaining = await meter.remaining("revision")
        XCTAssertEqual(resetRemaining, 3)
        let nextWeek = await meter.tryConsume("revision")
        XCTAssertTrue(nextWeek)
    }

    func testUnknownKindCountsWithoutLimit() async {
        let clock = UsageTestClock(date(year: 2026, month: 12, day: 18, hour: 9, minute: 0))
        let meter = UsageMeter(clock: clock, timeZone: timeZone)
        let remaining = await meter.remaining("ad-hoc")
        XCTAssertNil(remaining)
        for _ in 0..<5 {
            let ok = await meter.tryConsume("ad-hoc")
            XCTAssertTrue(ok)
        }
        let used = await meter.used("ad-hoc")
        XCTAssertEqual(used, 5)
        let askUsed = await meter.used("ask")
        XCTAssertEqual(askUsed, 0, "各 kind 互不影响")
    }
}
