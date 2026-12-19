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

    func testDefaultAskPolicyIsTwoPerDay() async {
        let meter = UsageMeter()
        let policy = await meter.policy(for: "ask")
        XCTAssertEqual(policy, UsagePolicy(limit: 2, period: .day))
        let unknown = await meter.policy(for: "wake.schedule")
        XCTAssertNil(unknown, "自醒 / 修订的预算留给 P4 / P6；未知 kind 不设默认上限")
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
