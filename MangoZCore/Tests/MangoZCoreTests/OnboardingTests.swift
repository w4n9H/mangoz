import XCTest
@testable import MangoZCore

/// P6.1：onboarding 答案模型 / canonical JSON / 首启判定 / 第一封信 / 偏好派生（纯函数层）。
final class OnboardingTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    private func system(_ seq: Int64, _ ts: String, op: String, key: String? = nil, value: JSONValue? = nil) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts, type: .system, source: .system,
            payload: SystemPayload(op: op, detail: "", key: key, value: value).json
        )
    }

    private func event(_ seq: Int64, _ ts: String, _ type: EventType) -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts, type: type, source: .user, payload: .object([:]))
    }

    // MARK: - 1. 首启判定

    func testIsNeededFreshLedgerOnlySystemEvents() {
        let start = system(1, "2026-12-21T10:00:00.000+08:00", op: "start")
        XCTAssertTrue(OnboardingStore.isNeeded(events: []))
        XCTAssertTrue(OnboardingStore.isNeeded(events: [start]))
        XCTAssertTrue(OnboardingStore.isNeeded(events: [
            start, system(2, "2026-12-21T10:01:00.000+08:00", op: "config", key: "models", value: .object([:])),
        ]))
    }

    func testIsNeededFalseForBusinessEventsWithoutOnboarding() {
        let start = system(1, "2026-12-21T10:00:00.000+08:00", op: "start")
        let user = event(2, "2026-12-21T10:01:00.000+08:00", .userMessage)
        XCTAssertFalse(OnboardingStore.isNeeded(events: [start, user]))
        XCTAssertFalse(OnboardingStore.isNeeded(events: [
            start, event(2, "2026-12-21T10:01:00.000+08:00", .assistantMessage),
        ]))
    }

    func testIsNeededFalseOnceOnboardingWritten() {
        let start = system(1, "2026-12-21T10:00:00.000+08:00", op: "start")
        let answers = onb(value: .object(["name": .string("小满")]))
        let onboarding = system(2, "2026-12-21T10:02:00.000+08:00", op: "onboarding", key: "answers", value: answers.json)
        XCTAssertFalse(OnboardingStore.isNeeded(events: [start, onboarding]))
        // 写完 onboarding 后再有普通消息仍不需要引导
        XCTAssertFalse(OnboardingStore.isNeeded(events: [
            start, onboarding, event(3, "2026-12-21T10:03:00.000+08:00", .userMessage),
        ]))
    }

    // MARK: - 2. 开场白 / 六题 / 第一封信

    func testOpeningIsExact() {
        XCTAssertEqual(
            OnboardingFlow.opening,
            "你好，我是 MangoZ。我是 AI，不是真人——我不会假装记得没记住的事。接下来我会问你几个问题，不想答就说跳过，以后都能改。"
        )
    }

    func testSixQuestionsCopyAndKinds() {
        let questions = OnboardingFlow.questions
        XCTAssertEqual(questions.count, 6)
        XCTAssertEqual(questions.map(\.id), ["name", "focus", "avoid", "quiet", "ritual", "proactive"])
        XCTAssertEqual(questions.map(\.title), [
            "怎么称呼你？", "你现在主要在忙什么？", "哪些话题别碰？",
            "什么时段别找你？", "我们的第一个仪式？", "你希望我多主动？",
        ])
        XCTAssertEqual(questions.map(\.hint), [
            "叫你名字，还是随便一点",
            "帮她把 code / data / life 的召回域分开",
            "记为边界；她不会在别处提",
            "默认 23:30–08:00，和唤醒表是同一份设置",
            "比如每周一早上的一句问候、睡前一句话——跳过也行",
            "安静 / 适度 / 积极——直接决定每天主动预算",
        ])
        XCTAssertEqual(questions[0].kind, .singleLine(maxLength: 40))
        XCTAssertEqual(questions[1].kind, .singleLine(maxLength: 200))
        XCTAssertEqual(questions[2].kind, .singleLine(maxLength: 200))
        XCTAssertEqual(questions[3].kind, .timeRange)
        XCTAssertEqual(questions[4].kind, .singleLine(maxLength: 120))
        XCTAssertEqual(questions[5].kind, .proactiveChoice)
        XCTAssertEqual(questions.map(\.skipFields), [
            ["name"], ["focus"], ["avoid"], ["quiet_start", "quiet_end"], ["ritual"], ["proactive"],
        ])
        XCTAssertEqual(OnboardingFlow.connectorPlaceholder, "连接器（邮箱 / 日历）还没接入，先跳过；以后在设置里接")
    }

    func testFirstLetterWithAndWithoutName() {
        let named = OnboardingAnswers(name: "小满")
        XCTAssertEqual(
            OnboardingFlow.firstLetter(named),
            "今天第一次见到你，小满。我是 MangoZ，不是真人——以后我会慢慢记住我们之间的事；今天聊的这些，你随时都能改。"
        )
        let unnamed = OnboardingAnswers()
        XCTAssertEqual(
            OnboardingFlow.firstLetter(unnamed),
            "今天第一次见到你。我是 MangoZ，不是真人——以后我会慢慢记住我们之间的事；今天聊的这些，你随时都能改。"
        )
        // 全跳过同样走无称呼模板
        XCTAssertEqual(OnboardingFlow.firstLetter(OnboardingAnswers.allSkipped()), OnboardingFlow.firstLetter(unnamed))
    }

    // MARK: - 3. 答案校验与规范化

    func testAnswerNormalizationTrimsAndDropsBlank() {
        let answers = OnboardingAnswers(
            name: "  小满  ", focus: "写代码", avoid: "   ",
            quietStart: "22:00", quietEnd: "07:00",
            ritual: " 周一早上的一句问候 ",
            proactive: .active,
            skipped: ["quiet_start", "name", "bogus", "name"]
        )
        XCTAssertEqual(answers.name, "小满")
        XCTAssertEqual(answers.focus, "写代码")
        XCTAssertNil(answers.avoid)
        XCTAssertEqual(answers.quietStart, "22:00")
        XCTAssertEqual(answers.quietEnd, "07:00")
        XCTAssertEqual(answers.ritual, "周一早上的一句问候")
        XCTAssertEqual(answers.proactive, .active)
        XCTAssertEqual(answers.skipped, ["name", "quiet_start"])
    }

    func testAnswerNormalizationTruncatesToLengthCaps() {
        let answers = OnboardingAnswers(
            name: String(repeating: "名", count: 50),
            focus: String(repeating: "忙", count: 210),
            avoid: String(repeating: "避", count: 210),
            ritual: String(repeating: "仪", count: 130)
        )
        XCTAssertEqual(answers.name?.count, 40)
        XCTAssertEqual(answers.focus?.count, 200)
        XCTAssertEqual(answers.avoid?.count, 200)
        XCTAssertEqual(answers.ritual?.count, 120)
    }

    func testQuietTimeValidationFallsBackToDefaults() {
        let defaults = OnboardingAnswers(
            quietStart: "25:00", quietEnd: "08:00"
        )
        XCTAssertEqual(defaults.quietStart, "23:30")
        XCTAssertEqual(defaults.quietEnd, "08:00")

        let loose = OnboardingAnswers(quietStart: "7:00", quietEnd: "09:00")
        XCTAssertEqual(loose.quietStart, "23:30")
        XCTAssertEqual(loose.quietEnd, "08:00")

        let equal = OnboardingAnswers(quietStart: "08:00", quietEnd: "08:00")
        XCTAssertEqual(equal.quietStart, "23:30")
        XCTAssertEqual(equal.quietEnd, "08:00")

        let valid = OnboardingAnswers(quietStart: "00:00", quietEnd: "23:59")
        XCTAssertEqual(valid.quietStart, "00:00")
        XCTAssertEqual(valid.quietEnd, "23:59")
    }

    func testProactiveTierDailyLimits() {
        XCTAssertEqual(OnboardingProactive.allCases.count, 3)
        XCTAssertEqual(OnboardingProactive.quiet.dailyProactiveLimit, 1)
        XCTAssertEqual(OnboardingProactive.balanced.dailyProactiveLimit, 3)
        XCTAssertEqual(OnboardingProactive.active.dailyProactiveLimit, 5)
        XCTAssertEqual(OnboardingProactive.quiet.label, "安静")
        XCTAssertEqual(OnboardingProactive.balanced.label, "适度")
        XCTAssertEqual(OnboardingProactive.active.label, "积极")
        XCTAssertEqual(OnboardingAnswers.Proactive.balanced, OnboardingProactive.balanced)
    }

    func testAllSkippedShape() {
        let skipped = OnboardingAnswers.allSkipped()
        XCTAssertNil(skipped.name)
        XCTAssertNil(skipped.focus)
        XCTAssertNil(skipped.avoid)
        XCTAssertNil(skipped.ritual)
        XCTAssertEqual(skipped.quietStart, "23:30")
        XCTAssertEqual(skipped.quietEnd, "08:00")
        XCTAssertEqual(skipped.proactive, .balanced)
        XCTAssertEqual(skipped.skipped, ["avoid", "focus", "name", "proactive", "quiet_end", "quiet_start", "ritual"])
    }

    // MARK: - 4. canonical JSON 与解码

    func testCanonicalJSONSortedKeysOmitNilAndStable() {
        let answers = OnboardingAnswers(
            name: "小满", focus: "写代码", avoid: "家里的事",
            quietStart: "22:00", quietEnd: "07:00",
            ritual: "周一早上的一句问候", proactive: .active,
            skipped: ["name"]
        )
        XCTAssertEqual(
            answers.canonicalJSON,
            #"{"avoid":"家里的事","focus":"写代码","name":"小满","proactive":"active","quiet_end":"07:00","quiet_start":"22:00","ritual":"周一早上的一句问候","skipped":["name"]}"#
        )
        XCTAssertEqual(answers.canonicalJSON, answers.canonicalJSON)
        XCTAssertEqual(answers.canonicalJSON.data(using: .utf8), answers.canonicalJSON.data(using: .utf8))

        let minimal = OnboardingAnswers()
        XCTAssertEqual(
            minimal.canonicalJSON,
            #"{"proactive":"balanced","quiet_end":"08:00","quiet_start":"23:30","skipped":[]}"#
        )
        XCTAssertEqual(OnboardingAnswers.decode(canonicalJSON: answers.canonicalJSON), answers)
        XCTAssertEqual(OnboardingAnswers.decode(canonicalJSON: minimal.canonicalJSON), minimal)
    }

    func testDecodeFromJSONValueIsLenient() {
        let decoded = OnboardingAnswers(json: .object([
            "name": .string("  小满 "),
            "quiet_start": .string("bad"),
            "quiet_end": .string("07:00"),
            "proactive": .string("unknown"),
            "skipped": .array([.string("ritual"), .string("ritual"), .string("nope")]),
            "future_field": .bool(true),
        ]))
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded?.name, "小满")
        XCTAssertNil(decoded?.focus)
        XCTAssertEqual(decoded?.quietStart, "23:30")
        XCTAssertEqual(decoded?.quietEnd, "08:00")
        XCTAssertEqual(decoded?.proactive, .balanced)
        XCTAssertEqual(decoded?.skipped, ["ritual"])
        XCTAssertNil(OnboardingAnswers(json: .string("not an object")))
        XCTAssertNil(OnboardingAnswers.decode(canonicalJSON: "{not json"))
        XCTAssertNil(OnboardingAnswers.decode(canonicalJSON: "[]"))
    }

    // MARK: - 5. 落账读取 / Day 1

    func testAnswersTakesLatestOnboardingEvent() {
        let first = OnboardingAnswers(name: "旧称呼")
        let second = OnboardingAnswers(name: "新称呼", proactive: .quiet)
        let events: [LedgerEvent] = [
            system(1, "2026-12-20T23:55:00.000+08:00", op: "start"),
            system(2, "2026-12-21T00:05:00.000+08:00", op: "onboarding", key: "answers", value: first.json),
            system(9, "2026-12-22T10:00:00.000+08:00", op: "onboarding", key: "answers", value: second.json),
        ]
        XCTAssertEqual(OnboardingStore.answers(events: events), second)
        XCTAssertEqual(OnboardingStore.answers(events: [events[0]]), nil)
        // 非法 value 忽略
        let broken = system(10, "2026-12-23T10:00:00.000+08:00", op: "onboarding", key: "answers", value: .string("x"))
        XCTAssertEqual(OnboardingStore.answers(events: events + [broken]), second)
    }

    func testDayOneIsFirstOnboardingLocalDate() {
        let events: [LedgerEvent] = [
            system(9, "2026-12-22T10:00:00.000+08:00", op: "onboarding", key: "answers", value: OnboardingAnswers(name: "新").json),
            system(2, "2026-12-21T00:05:00.000+08:00", op: "onboarding", key: "answers", value: OnboardingAnswers(name: "旧").json),
            system(1, "2026-12-20T23:55:00.000+08:00", op: "start"),
        ]
        XCTAssertEqual(OnboardingStore.dayOne(events: events, timeZone: tz), "2026-12-21")
        XCTAssertNil(OnboardingStore.dayOne(events: [events[2]], timeZone: tz))
    }

    // MARK: - 6. RelationPreferences

    func testRelationPreferencesDefaultsEqualWakeLimits() {
        let def = RelationPreferences.default
        XCTAssertEqual(def.quietStartMinute, WakeLimits.quietStartMinute)
        XCTAssertEqual(def.quietEndMinute, WakeLimits.quietEndMinute)
        XCTAssertEqual(def.proactiveDailyLimit, WakeLimits.proactiveSpeakDailyLimit)
        XCTAssertEqual(def.quietStartMinute, 23 * 60 + 30)
        XCTAssertEqual(def.quietEndMinute, 8 * 60)
        XCTAssertEqual(def.proactiveDailyLimit, 3)
        XCTAssertEqual(RelationPreferences.from(nil), .default)
        XCTAssertEqual(RelationPreferences.from(OnboardingAnswers()), .default)
    }

    func testRelationPreferencesDerivedFromAnswers() {
        let answers = OnboardingAnswers(quietStart: "22:00", quietEnd: "07:00", proactive: .active)
        let prefs = RelationPreferences.from(answers)
        XCTAssertEqual(prefs.quietStartMinute, 22 * 60)
        XCTAssertEqual(prefs.quietEndMinute, 7 * 60)
        XCTAssertEqual(prefs.proactiveDailyLimit, 5)
        XCTAssertEqual(RelationPreferences.from(OnboardingAnswers(proactive: .quiet)).proactiveDailyLimit, 1)
    }

    func testParseMinuteOfDayStrictHHmm() {
        XCTAssertEqual(RelationPreferences.parseMinuteOfDay("23:30"), 23 * 60 + 30)
        XCTAssertEqual(RelationPreferences.parseMinuteOfDay("00:00"), 0)
        XCTAssertEqual(RelationPreferences.parseMinuteOfDay("08:00"), 480)
        XCTAssertEqual(RelationPreferences.parseMinuteOfDay("23:59"), 1439)
        XCTAssertNil(RelationPreferences.parseMinuteOfDay("8:00"))
        XCTAssertNil(RelationPreferences.parseMinuteOfDay("24:00"))
        XCTAssertNil(RelationPreferences.parseMinuteOfDay("23:60"))
        XCTAssertNil(RelationPreferences.parseMinuteOfDay("ab:cd"))
        XCTAssertNil(RelationPreferences.parseMinuteOfDay(" 08:00"))
        XCTAssertEqual(RelationPreferences.formatMinute(480), "08:00")
        XCTAssertEqual(RelationPreferences.formatMinute(23 * 60 + 30), "23:30")
    }

    func testQuietWindowSemantics() {
        let def = RelationPreferences.default
        // 默认 23:30–08:00：前端含、后端不含
        XCTAssertFalse(def.isQuiet(minuteOfDay: 23 * 60 + 29))
        XCTAssertTrue(def.isQuiet(minuteOfDay: 23 * 60 + 30))
        XCTAssertTrue(def.isQuiet(minuteOfDay: 0))
        XCTAssertTrue(def.isQuiet(minuteOfDay: 7 * 60 + 59))
        XCTAssertFalse(def.isQuiet(minuteOfDay: 8 * 60))

        let custom = RelationPreferences(quietStartMinute: 22 * 60, quietEndMinute: 7 * 60, proactiveDailyLimit: 5)
        XCTAssertTrue(custom.isQuiet(minuteOfDay: 22 * 60))
        XCTAssertTrue(custom.isQuiet(minuteOfDay: 6 * 60 + 59))
        XCTAssertFalse(custom.isQuiet(minuteOfDay: 7 * 60))
        XCTAssertFalse(custom.isQuiet(minuteOfDay: 21 * 60 + 59))

        // 非跨午夜窗口也按同一边界（start 含、end 不含）
        let dayWindow = RelationPreferences(quietStartMinute: 12 * 60, quietEndMinute: 14 * 60)
        XCTAssertTrue(dayWindow.isQuiet(minuteOfDay: 12 * 60))
        XCTAssertTrue(dayWindow.isQuiet(minuteOfDay: 13 * 60 + 59))
        XCTAssertFalse(dayWindow.isQuiet(minuteOfDay: 14 * 60))

        let equal = RelationPreferences(quietStartMinute: 12 * 60, quietEndMinute: 12 * 60)
        XCTAssertFalse(equal.isQuiet(minuteOfDay: 12 * 60))
        XCTAssertEqual(custom.quietWindowText, "22:00–07:00")
    }
}

private func onb(value: JSONValue) -> OnboardingAnswers {
    OnboardingAnswers(json: value) ?? OnboardingAnswers()
}
