import XCTest
import MangoZKit
@testable import MangoZCore

/// P4.1：唤醒表骨架纯逻辑（七条路 / 优先级 / 合并 / 常量）。
final class WakeTableTests: XCTestCase {
    func testExactlySevenPathsWithStableRawValues() {
        XCTAssertEqual(WakePath.allCases.count, 7, "七条路，没有第八条")
        XCTAssertEqual(
            WakePath.allCases.map(\.rawValue),
            [
                "user_message", "connector_event", "prospective_due", "self_scheduled",
                "heartbeat", "day_rhythm_morning", "day_rhythm_night",
            ]
        )
    }

    func testPriorityOrderAndDefaultSpeech() {
        let ordered = WakePath.sortedByPriority(WakePath.allCases)
        XCTAssertEqual(ordered, [
            .userMessage, .connectorEvent, .prospectiveDue, .selfScheduled,
            .dayRhythmMorning, .heartbeat, .dayRhythmNight,
        ])
        XCTAssertEqual(WakePath.userMessage.defaultSpeech, .direct)
        XCTAssertEqual(WakePath.connectorEvent.defaultSpeech, .gated)
        XCTAssertEqual(WakePath.prospectiveDue.defaultSpeech, .gated)
        XCTAssertEqual(WakePath.selfScheduled.defaultSpeech, .gated)
        XCTAssertEqual(WakePath.heartbeat.defaultSpeech, .gated)
        XCTAssertEqual(WakePath.dayRhythmMorning.defaultSpeech, .gated)
        XCTAssertEqual(WakePath.dayRhythmNight.defaultSpeech, .never)
    }

    func testPrimaryMergeAndDedup() {
        XCTAssertNil(WakePath.primary(in: []))
        XCTAssertEqual(WakePath.primary(in: [.heartbeat, .dayRhythmMorning]), .dayRhythmMorning,
                       "08:00 清晨与心跳合并，清晨当主触发")
        XCTAssertEqual(WakePath.primary(in: [.dayRhythmNight, .heartbeat, .userMessage]), .userMessage)
        XCTAssertEqual(WakePath.primary(in: [.prospectiveDue, .connectorEvent]), .connectorEvent)
        XCTAssertEqual(WakePath.primary(in: [.selfScheduled, .prospectiveDue]), .prospectiveDue)
        XCTAssertEqual(WakePath.primary(in: [.heartbeat, .heartbeat]), .heartbeat, "同路去重")
    }

    func testLimitsMatchWakeTableV02() {
        XCTAssertEqual(WakeLimits.heartbeatStartMinute, 8 * 60)
        XCTAssertEqual(WakeLimits.heartbeatEndMinute, 23 * 60)
        XCTAssertEqual(WakeLimits.heartbeatInterval, 30 * 60)
        XCTAssertEqual(WakeLimits.quietStartMinute, 23 * 60 + 30)
        XCTAssertEqual(WakeLimits.quietEndMinute, 8 * 60)
        XCTAssertEqual(WakeLimits.chatCooldown, 3600)
        XCTAssertEqual(WakeLimits.selfWakeDailyLimit, 10)
        XCTAssertEqual(WakeLimits.targetMaxFires, 3)
        XCTAssertEqual(WakeLimits.selfNoteArmedMinGap, 5 * 60)
        XCTAssertEqual(WakeLimits.backoffMultipliers, [1, 3, 6])
        XCTAssertEqual(WakeLimits.defaultWakeInterval, 30 * 60)
        XCTAssertEqual(WakeLimits.defaultExpireAfter, 3 * 3600)
        XCTAssertEqual(WakeLimits.maxScheduleHorizon, 24 * 3600)
        XCTAssertEqual(WakeLimits.proactiveSpeakDailyLimit, 3)
        XCTAssertEqual(WakeLimits.morningBriefDailyLimit, 1)
        XCTAssertEqual(WakeLimits.urgentReminderDailyLimit, 1)
    }
}
