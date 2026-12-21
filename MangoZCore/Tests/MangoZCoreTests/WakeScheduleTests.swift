import XCTest
import MangoZKit
@testable import MangoZCore

/// P4.1：节律 / 退避 / 时间窗 / 合盖补账纯计算。
final class WakeScheduleTests: XCTestCase {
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

    // MARK: - 静默时段

    func testQuietHoursBoundaries() {
        XCTAssertFalse(WakeSchedule.isQuiet(now: date(2026, 12, 21, 8, 0), timeZone: tz))
        XCTAssertFalse(WakeSchedule.isQuiet(now: date(2026, 12, 21, 23, 29, 59), timeZone: tz))
        XCTAssertTrue(WakeSchedule.isQuiet(now: date(2026, 12, 21, 23, 30), timeZone: tz))
        XCTAssertTrue(WakeSchedule.isQuiet(now: date(2026, 12, 21, 23, 59, 59), timeZone: tz))
        XCTAssertTrue(WakeSchedule.isQuiet(now: date(2026, 12, 22, 0, 0), timeZone: tz))
        XCTAssertTrue(WakeSchedule.isQuiet(now: date(2026, 12, 22, 7, 59, 59), timeZone: tz))
        XCTAssertFalse(WakeSchedule.isQuiet(now: date(2026, 12, 22, 8, 0), timeZone: tz))
    }

    func testQuietEndAndNextMorning() {
        XCTAssertEqual(
            WakeSchedule.quietEnd(after: date(2026, 12, 21, 23, 35), timeZone: tz),
            date(2026, 12, 22, 8, 0)
        )
        XCTAssertEqual(
            WakeSchedule.quietEnd(after: date(2026, 12, 22, 7, 59, 59), timeZone: tz),
            date(2026, 12, 22, 8, 0)
        )
        XCTAssertEqual(
            WakeSchedule.nextMorning(after: date(2026, 12, 21, 14, 0), timeZone: tz),
            date(2026, 12, 22, 8, 0)
        )
        XCTAssertEqual(
            WakeSchedule.nextMorning(after: date(2026, 12, 21, 7, 59), timeZone: tz),
            date(2026, 12, 21, 8, 0)
        )
        XCTAssertEqual(
            WakeSchedule.nextMorning(after: date(2026, 12, 21, 8, 0), timeZone: tz),
            date(2026, 12, 22, 8, 0),
            "08:00 整已过，下一次是次日"
        )
    }

    // MARK: - 心跳格

    func testHeartbeatGridHas31SlotsFrom0800To2300() {
        let day = date(2026, 12, 21, 12, 0)
        let slots = WakeSchedule.heartbeatSlots(day: day, timeZone: tz)
        XCTAssertEqual(slots.count, 31)
        XCTAssertEqual(slots.first, date(2026, 12, 21, 8, 0))
        XCTAssertEqual(slots.last, date(2026, 12, 21, 23, 0))
        XCTAssertEqual(slots[1], date(2026, 12, 21, 8, 30))
        for (a, b) in zip(slots, slots.dropFirst()) {
            XCTAssertEqual(b.timeIntervalSince(a), 1800, "每 30 分钟一格")
        }
        let byString = WakeSchedule.heartbeatSlots(day: "2026-12-21", timeZone: tz)
        XCTAssertEqual(byString, slots)
    }

    func testHeartbeatBackoffIntervals() {
        XCTAssertEqual(WakeSchedule.heartbeatInterval(consecutiveSilent: 0), 1800)
        XCTAssertEqual(WakeSchedule.heartbeatInterval(consecutiveSilent: 1), 3600)
        XCTAssertEqual(WakeSchedule.heartbeatInterval(consecutiveSilent: 2), 7200)
        XCTAssertEqual(WakeSchedule.heartbeatInterval(consecutiveSilent: 9), 7200, "最多退到 2 小时")
        XCTAssertEqual(WakeSchedule.heartbeatInterval(consecutiveSilent: -1), 1800)
    }

    func testNextHeartbeatFollowsBackoffAndWakingWindow() {
        XCTAssertEqual(
            WakeSchedule.nextHeartbeat(after: date(2026, 12, 21, 10, 0), consecutiveSilent: 0, timeZone: tz),
            date(2026, 12, 21, 10, 30)
        )
        XCTAssertEqual(
            WakeSchedule.nextHeartbeat(after: date(2026, 12, 21, 10, 0), consecutiveSilent: 1, timeZone: tz),
            date(2026, 12, 21, 11, 0)
        )
        XCTAssertEqual(
            WakeSchedule.nextHeartbeat(after: date(2026, 12, 21, 10, 0), consecutiveSilent: 2, timeZone: tz),
            date(2026, 12, 21, 12, 0)
        )
        XCTAssertEqual(
            WakeSchedule.nextHeartbeat(after: date(2026, 12, 21, 23, 0), consecutiveSilent: 0, timeZone: tz),
            date(2026, 12, 22, 8, 0),
            "23:00 后不再有心跳，落到次日 08:00"
        )
        XCTAssertEqual(
            WakeSchedule.nextHeartbeat(after: date(2026, 12, 21, 22, 45), consecutiveSilent: 1, timeZone: tz),
            date(2026, 12, 22, 8, 0),
            "退避到 23:45 越出清醒时段 → 次日 08:00"
        )
        XCTAssertEqual(
            WakeSchedule.nextHeartbeat(after: date(2026, 12, 21, 7, 0), consecutiveSilent: 0, timeZone: tz),
            date(2026, 12, 21, 8, 0),
            "静默里还没到 08:00：首格 08:00"
        )
    }

    // MARK: - 自定唤醒退避与次数

    func testBackoffOneThreeSixAndClamp() {
        let base: TimeInterval = 1800
        XCTAssertEqual(
            WakeSchedule.effectiveScheduleInterval(requested: 1800, baseInterval: base, previousFires: 0),
            .init(interval: 1800, clamped: false)
        )
        XCTAssertEqual(
            WakeSchedule.effectiveScheduleInterval(requested: 1800, baseInterval: base, previousFires: 1),
            .init(interval: 5400, clamped: true),
            "第 2 次至少 3×"
        )
        XCTAssertEqual(
            WakeSchedule.effectiveScheduleInterval(requested: 1800, baseInterval: base, previousFires: 2),
            .init(interval: 10800, clamped: true),
            "第 3 次至少 6×"
        )
        XCTAssertEqual(
            WakeSchedule.effectiveScheduleInterval(requested: 7200, baseInterval: base, previousFires: 1),
            .init(interval: 7200, clamped: false),
            "请求更长就按他的来"
        )
        XCTAssertNil(WakeSchedule.effectiveScheduleInterval(requested: 1800, baseInterval: base, previousFires: 3),
                     "同一目标最多连续 3 次")
        XCTAssertNil(WakeSchedule.effectiveScheduleInterval(requested: 1800, baseInterval: 0, previousFires: 0))
        XCTAssertNil(WakeSchedule.effectiveScheduleInterval(requested: 1800, baseInterval: base, previousFires: -1))
        XCTAssertEqual(
            WakeSchedule.effectiveScheduleInterval(requested: 600, baseInterval: 600, previousFires: 2),
            .init(interval: 3600, clamped: true),
            "基准取首次成功 schedule 的间隔"
        )
        XCTAssertFalse(WakeSchedule.canScheduleMoreFires(previousFires: 3))
        XCTAssertTrue(WakeSchedule.canScheduleMoreFires(previousFires: 2))
    }

    // MARK: - 时间窗校验

    func testDefaultExpireAndWindowValidation() {
        let now = date(2026, 12, 21, 14, 0)
        XCTAssertEqual(WakeSchedule.defaultExpireAt(now: now), date(2026, 12, 21, 17, 0))

        let due = date(2026, 12, 21, 14, 30)
        XCTAssertEqual(
            WakeSchedule.validateWindow(dueAt: due, expireAt: nil, now: now),
            .success(.init(dueAt: due, expireAt: date(2026, 12, 21, 17, 0)))
        )
        let explicit = date(2026, 12, 22, 10, 0)
        XCTAssertEqual(
            WakeSchedule.validateWindow(dueAt: due, expireAt: explicit, now: now),
            .success(.init(dueAt: due, expireAt: explicit))
        )

        XCTAssertEqual(
            WakeSchedule.validateWindow(dueAt: now, expireAt: explicit, now: now),
            .failure(.dueInPast)
        )
        XCTAssertEqual(
            WakeSchedule.validateWindow(dueAt: date(2026, 12, 21, 13, 59), expireAt: nil, now: now),
            .failure(.dueInPast)
        )
        XCTAssertEqual(
            WakeSchedule.validateWindow(dueAt: due, expireAt: due, now: now),
            .failure(.expireNotAfterDue)
        )
        XCTAssertEqual(
            WakeSchedule.validateWindow(dueAt: due, expireAt: date(2026, 12, 21, 14, 0), now: now),
            .failure(.expireNotAfterDue)
        )
        XCTAssertEqual(
            WakeSchedule.validateWindow(
                dueAt: date(2026, 12, 22, 14, 0).addingTimeInterval(1),
                expireAt: date(2026, 12, 22, 14, 0).addingTimeInterval(2),
                now: now
            ),
            .failure(.dueBeyondHorizon),
            "due 超过 now + 24h 不行"
        )
        XCTAssertEqual(
            WakeSchedule.validateWindow(
                dueAt: due,
                expireAt: now.addingTimeInterval(24 * 3600 + 1),
                now: now
            ),
            .failure(.expireBeyondHorizon)
        )
    }

    // MARK: - 合盖补账计划

    func testCatchUpPlanEmpty() {
        let plan = WakeSchedule.catchUpPlan(.init(
            now: date(2026, 12, 21, 14, 0),
            missedHeartbeatCount: 0,
            dueProspects: [],
            selfWakes: [],
            connectorEventIDs: [],
            nightlyDue: false
        ))
        XCTAssertEqual(plan, .init(
            heartbeatSweep: false,
            dueProspectIDs: [],
            selfWakeIDs: [],
            expiredSelfWakeIDs: [],
            connectorEventIDs: [],
            runNightlyCatchUp: false
        ))
        XCTAssertTrue(plan.isEmpty)
    }

    func testCatchUpPlanMergesHeartsortsAndExpires() {
        let now = date(2026, 12, 21, 14, 0)
        let input = WakeSchedule.CatchUpInput(
            now: now,
            missedHeartbeatCount: 5,
            dueProspects: [
                .init(id: "p_late", dueAt: date(2026, 12, 21, 12, 0)),
                .init(id: "p_early", dueAt: date(2026, 12, 21, 9, 0)),
            ],
            selfWakes: [
                .init(id: "wk_expired", dueAt: date(2026, 12, 21, 10, 0), expireAt: date(2026, 12, 21, 11, 0)),
                .init(id: "wk_live_late", dueAt: date(2026, 12, 21, 13, 0), expireAt: date(2026, 12, 21, 16, 0)),
                .init(id: "wk_live_early", dueAt: date(2026, 12, 21, 11, 0), expireAt: date(2026, 12, 21, 15, 0)),
                .init(id: "wk_at_expire", dueAt: date(2026, 12, 21, 10, 0), expireAt: now),
                .init(id: "wk_no_expire", dueAt: date(2026, 12, 21, 10, 30), expireAt: nil),
            ],
            connectorEventIDs: ["evt_1", "evt_2"],
            nightlyDue: true
        )
        let plan = WakeSchedule.catchUpPlan(input)
        XCTAssertTrue(plan.heartbeatSweep, "错过的多个心跳只合并一次巡查")
        XCTAssertEqual(plan.dueProspectIDs, ["p_early", "p_late"], "到期前瞻必补、按 due 升序")
        XCTAssertEqual(plan.expiredSelfWakeIDs, ["wk_at_expire", "wk_expired"], "过期边界含等于；过期只记不追")
        XCTAssertEqual(plan.selfWakeIDs, ["wk_no_expire", "wk_live_early", "wk_live_late"],
                       "错过的自定唤醒只追一次、按 due 升序")
        XCTAssertEqual(plan.connectorEventIDs, ["evt_1", "evt_2"])
        XCTAssertTrue(plan.runNightlyCatchUp)
        XCTAssertFalse(plan.isEmpty)
    }

    func testCatchUpPlanHeartbeatZeroAndNoNightly() {
        let now = date(2026, 12, 21, 14, 0)
        let plan = WakeSchedule.catchUpPlan(.init(
            now: now,
            missedHeartbeatCount: 0,
            dueProspects: [],
            selfWakes: [.init(id: "wk_1", dueAt: date(2026, 12, 21, 13, 0), expireAt: nil)],
            connectorEventIDs: [],
            nightlyDue: false
        ))
        XCTAssertFalse(plan.heartbeatSweep)
        XCTAssertEqual(plan.selfWakeIDs, ["wk_1"])
        XCTAssertTrue(plan.expiredSelfWakeIDs.isEmpty)
        XCTAssertFalse(plan.runNightlyCatchUp)
    }

    // MARK: - P6.5 偏好参数（默认不变 + 自定义静默）

    func testDefaultPreferencesMatchLegacyBehavior() {
        XCTAssertEqual(
            WakeSchedule.isQuiet(now: date(2026, 12, 21, 23, 30), timeZone: tz, preferences: .default),
            WakeSchedule.isQuiet(now: date(2026, 12, 21, 23, 30), timeZone: tz)
        )
        XCTAssertEqual(
            WakeSchedule.quietEnd(after: date(2026, 12, 21, 23, 35), timeZone: tz, preferences: .default),
            date(2026, 12, 22, 8, 0)
        )
        XCTAssertEqual(
            WakeSchedule.nextMorning(after: date(2026, 12, 21, 14, 0), timeZone: tz, preferences: .default),
            date(2026, 12, 22, 8, 0)
        )
    }

    func testCustomQuietWindow22To07() {
        let prefs = RelationPreferences(quietStartMinute: 22 * 60, quietEndMinute: 7 * 60, proactiveDailyLimit: 3)
        XCTAssertFalse(WakeSchedule.isQuiet(now: date(2026, 12, 21, 21, 59, 59), timeZone: tz, preferences: prefs))
        XCTAssertTrue(WakeSchedule.isQuiet(now: date(2026, 12, 21, 22, 0), timeZone: tz, preferences: prefs))
        XCTAssertTrue(WakeSchedule.isQuiet(now: date(2026, 12, 21, 23, 30), timeZone: tz, preferences: prefs))
        XCTAssertTrue(WakeSchedule.isQuiet(now: date(2026, 12, 22, 3, 0), timeZone: tz, preferences: prefs))
        XCTAssertTrue(WakeSchedule.isQuiet(now: date(2026, 12, 22, 6, 59, 59), timeZone: tz, preferences: prefs))
        XCTAssertFalse(WakeSchedule.isQuiet(now: date(2026, 12, 22, 7, 0), timeZone: tz, preferences: prefs))
        XCTAssertFalse(WakeSchedule.isQuiet(now: date(2026, 12, 22, 12, 0), timeZone: tz, preferences: prefs))

        XCTAssertEqual(
            WakeSchedule.quietEnd(after: date(2026, 12, 21, 22, 30), timeZone: tz, preferences: prefs),
            date(2026, 12, 22, 7, 0)
        )
        XCTAssertEqual(
            WakeSchedule.quietEnd(after: date(2026, 12, 22, 6, 59, 59), timeZone: tz, preferences: prefs),
            date(2026, 12, 22, 7, 0)
        )
        XCTAssertEqual(
            WakeSchedule.nextMorning(after: date(2026, 12, 22, 7, 0), timeZone: tz, preferences: prefs),
            date(2026, 12, 23, 7, 0),
            "07:00 整已过，下一次是次日"
        )
    }

    func testPreferencesFromOnboardingAnswers() {
        let prefs = RelationPreferences.from(
            OnboardingAnswers(
                quietStart: "22:00", quietEnd: "07:00", proactive: .quiet,
                skipped: ["name", "focus", "avoid", "ritual"]
            )
        )
        XCTAssertEqual(prefs, RelationPreferences(quietStartMinute: 1320, quietEndMinute: 420, proactiveDailyLimit: 1))
        XCTAssertEqual(RelationPreferences.from(nil), .default)
        XCTAssertEqual(RelationPreferences.from(.allSkipped()), .default)
    }
}
