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

    // MARK: - 2. 开场白 / 七题 / 第一封信

    func testOpeningIsExact() {
        XCTAssertEqual(
            OnboardingFlow.opening,
            "你好，我是 MangoZ。我是 AI，不是真人——我不会假装记得没记住的事。接下来我会问你几个问题，不想答就说跳过，以后都能改。"
        )
    }

    func testPrivacyAndCostNoticeCoversFourFacts() {
        XCTAssertEqual(OnboardingFlow.privacyTitle, "数据与费用，先说清楚")
        let points = OnboardingFlow.privacyPoints
        XCTAssertEqual(points.count, 4)
        XCTAssertTrue(points[0].contains("MiniMax") && points[0].contains("DeepSeek") && points[0].contains("生成回复"))
        XCTAssertTrue(points[1].contains("钥匙串"))
        XCTAssertTrue(points[2].contains("~/.mangoz") && points[2].contains("导出"))
        XCTAssertTrue(points[3].contains("额度") && points[3].contains("今日一页") && points[3].contains("估算"))
        // 只写事实，不写营销 / 不承诺免费
        XCTAssertFalse(points.joined().contains("免费"))
    }

    func testSevenQuestionsCopyAndKinds() {
        let questions = OnboardingFlow.questions
        XCTAssertEqual(questions.count, 7)
        XCTAssertEqual(questions.map(\.id), ["name", "focus", "style", "length", "presence", "quiet", "proactive"])
        XCTAssertEqual(questions.map(\.title), [
            "怎么称呼你？", "你现在主要在忙什么？", "你希望我平时怎么跟你说话？",
            "默认回答多长？", "你希望我更像哪种存在？",
            "什么时段别找你？", "你希望我多主动？",
        ])
        XCTAssertEqual(questions.map(\.hint), [
            "叫你名字，还是随便一点",
            "帮我把 code / data / life 的召回域分开",
            "直接影响我先给答案、先问清楚，还是先听你说",
            "能一句说清就一句，还是想听我展开",
            "利落的搭档、有点温度的朋友，还是看场合切换",
            "默认 23:30–08:00，和唤醒表是同一份设置",
            "安静 / 适度 / 积极——直接决定每天主动预算",
        ])
        XCTAssertEqual(questions[0].kind, .singleLine(maxLength: 40))
        XCTAssertEqual(questions[1].kind, .singleLine(maxLength: 200))
        XCTAssertEqual(questions[2].kind, .replyStyleChoice)
        XCTAssertEqual(questions[3].kind, .answerLengthChoice)
        XCTAssertEqual(questions[4].kind, .presenceChoice)
        XCTAssertEqual(questions[5].kind, .timeRange)
        XCTAssertEqual(questions[6].kind, .proactiveChoice)
        XCTAssertEqual(questions.map(\.skipFields), [
            ["name"], ["focus"], ["reply_style"], ["answer_length"], ["presence"],
            ["quiet_start", "quiet_end"], ["proactive"],
        ])
        XCTAssertFalse(questions.contains { $0.id == "avoid" || $0.id == "ritual" })
        XCTAssertEqual(OnboardingFlow.connectorPlaceholder, "连接器（邮箱 / 日历）还没接入，先跳过；以后在设置里接")
    }

    /// P10.2 首启 3 题：称呼 / 沟通风格 / 主动程度；其余 4 题归「完善关系初始」。
    func testEssentialAndFollowUpQuestionsPartition() {
        XCTAssertEqual(OnboardingFlow.essentialQuestionIDs, ["name", "style", "proactive"])
        XCTAssertEqual(OnboardingFlow.essentialQuestions.map(\.id), ["name", "style", "proactive"])
        XCTAssertEqual(OnboardingFlow.followUpQuestions.map(\.id), ["focus", "length", "presence", "quiet"])
        XCTAssertEqual(OnboardingFlow.followUpSkipFields, ["focus", "answer_length", "presence", "quiet_start", "quiet_end"])
        // 3 + 4 恰好是全部 7 题，不重不漏
        let all = (OnboardingFlow.essentialQuestions + OnboardingFlow.followUpQuestions).map(\.id)
        XCTAssertEqual(Set(all), Set(OnboardingFlow.questions.map(\.id)))
        XCTAssertEqual(all.count, OnboardingFlow.questions.count)
        // 未答的 4 题默认值仍明确、稳定（不是空串）
        let answers = OnboardingAnswers(skipped: OnboardingFlow.followUpSkipFields)
        XCTAssertEqual(answers.answerLength, .concise)
        XCTAssertEqual(answers.presence, .adaptive)
        XCTAssertEqual(answers.quietStart, OnboardingAnswers.defaultQuietStart)
        XCTAssertEqual(answers.quietEnd, OnboardingAnswers.defaultQuietEnd)
        XCTAssertNil(answers.focus)
    }

    func testChoiceLabelsAndDetails() {
        XCTAssertEqual(OnboardingReplyStyle.allCases.map(\.label), ["先给结论，再展开", "先问清楚，再动手", "先听你说，不急着给方案"])
        XCTAssertEqual(OnboardingReplyStyle.allCases.map(\.rawValue), ["conclusion_first", "ask_first", "listen_first"])
        XCTAssertFalse(OnboardingReplyStyle.allCases.contains { $0.detail.isEmpty })
        XCTAssertEqual(OnboardingAnswerLength.allCases.map(\.label), ["一句话", "简短要点", "想听你展开"])
        XCTAssertEqual(OnboardingAnswerLength.allCases.map(\.rawValue), ["brief", "concise", "detailed"])
        XCTAssertFalse(OnboardingAnswerLength.allCases.contains { $0.detail.isEmpty })
        XCTAssertEqual(OnboardingPresence.allCases.map(\.label), ["利落的搭档", "有点温度的朋友", "看场合切换"])
        XCTAssertEqual(OnboardingPresence.allCases.map(\.rawValue), ["partner", "friend", "adaptive"])
        XCTAssertFalse(OnboardingPresence.allCases.contains { $0.detail.isEmpty })
        XCTAssertEqual(OnboardingProactive.allCases.map(\.detail), ["每天最多 1 次主动开口", "每天最多 3 次（默认）", "每天最多 5 次"])
        XCTAssertEqual(OnboardingAnswers().replyStyle, .conclusionFirst)
        XCTAssertEqual(OnboardingAnswers().answerLength, .concise)
        XCTAssertEqual(OnboardingAnswers().presence, .adaptive)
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
            name: "  小满  ", focus: "写代码",
            replyStyle: .askFirst, answerLength: .detailed, presence: .friend,
            avoid: "   ",
            quietStart: "22:00", quietEnd: "07:00",
            ritual: " 周一早上的一句问候 ",
            proactive: .active,
            skipped: ["quiet_start", "name", "bogus", "name", "avoid", "ritual"]
        )
        XCTAssertEqual(answers.name, "小满")
        XCTAssertEqual(answers.focus, "写代码")
        XCTAssertEqual(answers.replyStyle, .askFirst)
        XCTAssertEqual(answers.answerLength, .detailed)
        XCTAssertEqual(answers.presence, .friend)
        XCTAssertNil(answers.avoid)
        XCTAssertEqual(answers.quietStart, "22:00")
        XCTAssertEqual(answers.quietEnd, "07:00")
        XCTAssertEqual(answers.ritual, "周一早上的一句问候")
        XCTAssertEqual(answers.proactive, .active)
        // 旧 skipped token 保留兼容（字典序）
        XCTAssertEqual(answers.skipped, ["avoid", "name", "quiet_start", "ritual"])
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
        XCTAssertEqual(skipped.replyStyle, .conclusionFirst)
        XCTAssertEqual(skipped.answerLength, .concise)
        XCTAssertEqual(skipped.presence, .adaptive)
        XCTAssertEqual(skipped.quietStart, "23:30")
        XCTAssertEqual(skipped.quietEnd, "08:00")
        XCTAssertEqual(skipped.proactive, .balanced)
        XCTAssertEqual(skipped.skipped, [
            "answer_length", "focus", "name", "presence", "proactive",
            "quiet_end", "quiet_start", "reply_style",
        ])
        XCTAssertEqual(OnboardingAnswers.allSkipFields, [
            "answer_length", "focus", "name", "presence", "proactive",
            "quiet_end", "quiet_start", "reply_style",
        ])
    }

    // MARK: - 4. canonical JSON 与解码

    func testCanonicalJSONSortedKeysOmitNilAndStable() {
        let answers = OnboardingAnswers(
            name: "小满", focus: "写代码",
            replyStyle: .askFirst, answerLength: .detailed, presence: .friend,
            quietStart: "22:00", quietEnd: "07:00",
            proactive: .active,
            skipped: ["name"]
        )
        XCTAssertEqual(
            answers.canonicalJSON,
            #"{"answer_length":"detailed","focus":"写代码","name":"小满","presence":"friend","proactive":"active","quiet_end":"07:00","quiet_start":"22:00","reply_style":"ask_first","skipped":["name"]}"#
        )
        XCTAssertEqual(answers.canonicalJSON, answers.canonicalJSON)
        XCTAssertEqual(answers.canonicalJSON.data(using: .utf8), answers.canonicalJSON.data(using: .utf8))

        let minimal = OnboardingAnswers()
        XCTAssertEqual(
            minimal.canonicalJSON,
            #"{"answer_length":"concise","presence":"adaptive","proactive":"balanced","quiet_end":"08:00","quiet_start":"23:30","reply_style":"conclusion_first","skipped":[]}"#
        )
        XCTAssertEqual(OnboardingAnswers.decode(canonicalJSON: answers.canonicalJSON), answers)
        XCTAssertEqual(OnboardingAnswers.decode(canonicalJSON: minimal.canonicalJSON), minimal)

        // 旧账本字段仍在时照常写出（兼容），与旧 6 题 JSON 互通
        let legacy = OnboardingAnswers(avoid: "家里的事", ritual: "周一早上的一句问候")
        XCTAssertEqual(
            legacy.canonicalJSON,
            #"{"answer_length":"concise","avoid":"家里的事","presence":"adaptive","proactive":"balanced","quiet_end":"08:00","quiet_start":"23:30","reply_style":"conclusion_first","ritual":"周一早上的一句问候","skipped":[]}"#
        )
        XCTAssertEqual(OnboardingAnswers.decode(canonicalJSON: legacy.canonicalJSON), legacy)
    }

    func testDecodeFromJSONValueIsLenient() {
        let decoded = OnboardingAnswers(json: .object([
            "name": .string("  小满 "),
            "quiet_start": .string("bad"),
            "quiet_end": .string("07:00"),
            "proactive": .string("unknown"),
            "reply_style": .string("unknown"),
            "answer_length": .string("unknown"),
            "presence": .string("unknown"),
            "avoid": .string("  旧边界  "),
            "ritual": .string(" 旧仪式 "),
            "skipped": .array([.string("ritual"), .string("ritual"), .string("nope")]),
            "future_field": .bool(true),
        ]))
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded?.name, "小满")
        XCTAssertNil(decoded?.focus)
        XCTAssertEqual(decoded?.quietStart, "23:30")
        XCTAssertEqual(decoded?.quietEnd, "08:00")
        XCTAssertEqual(decoded?.proactive, .balanced)
        XCTAssertEqual(decoded?.replyStyle, .conclusionFirst)
        XCTAssertEqual(decoded?.answerLength, .concise)
        XCTAssertEqual(decoded?.presence, .adaptive)
        XCTAssertEqual(decoded?.avoid, "旧边界")
        XCTAssertEqual(decoded?.ritual, "旧仪式")
        XCTAssertEqual(decoded?.skipped, ["ritual"])

        let explicit = OnboardingAnswers(json: .object([
            "reply_style": .string("listen_first"),
            "answer_length": .string("brief"),
            "presence": .string("partner"),
        ]))
        XCTAssertEqual(explicit?.replyStyle, .listenFirst)
        XCTAssertEqual(explicit?.answerLength, .brief)
        XCTAssertEqual(explicit?.presence, .partner)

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

    /// P10.5 补（M4a）：投影查询版（只扫 `system` 类型事件）与旧的全量事件扫描答案一致。
    func testProjectorQueriesMatchEventScan() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-onboarding-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let projector = try Projector(databaseURL: root.appending(path: "db/mangoz.sqlite"))
        defer { projector.close() }

        let first = OnboardingAnswers(name: "旧称呼")
        let second = OnboardingAnswers(name: "新称呼", proactive: .quiet)
        let events: [LedgerEvent] = [
            system(1, "2026-12-20T23:55:00.000+08:00", op: "start"),
            system(2, "2026-12-21T00:05:00.000+08:00", op: "onboarding", key: "answers", value: first.json),
            system(3, "2026-12-21T00:06:00.000+08:00", op: "config", key: "models", value: .object([:])),
            LedgerEvent(
                seq: 4, ts: "2026-12-21T00:07:00.000+08:00", type: .userMessage, source: .user,
                payload: UserMessagePayload(text: "嗨").json
            ),
            system(9, "2026-12-22T10:00:00.000+08:00", op: "onboarding", key: "answers", value: second.json),
            system(10, "2026-12-23T10:00:00.000+08:00", op: "onboarding", key: "answers", value: .string("x")),
        ]
        try projector.apply(events)

        XCTAssertEqual(
            try OnboardingStore.onboardingEvents(projector: projector).map(\.seq),
            OnboardingStore.onboardingEvents(in: events).map(\.seq)
        )
        XCTAssertEqual(try OnboardingStore.answers(projector: projector), OnboardingStore.answers(events: events))
        XCTAssertEqual(
            try OnboardingStore.dayOne(projector: projector, timeZone: tz),
            OnboardingStore.dayOne(events: events, timeZone: tz)
        )
        XCTAssertFalse(try OnboardingStore.isNeeded(events: events, projector: projector))

        // 只有 system 事件的新账本：投影版仍判需要引导
        let freshProjector = try Projector(databaseURL: root.appending(path: "db/fresh.sqlite"))
        defer { freshProjector.close() }
        let fresh: [LedgerEvent] = [system(11, "2026-12-23T11:00:00.000+08:00", op: "start")]
        try freshProjector.apply(fresh)
        XCTAssertTrue(try OnboardingStore.isNeeded(events: fresh, projector: freshProjector))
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
