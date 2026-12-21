import XCTest
@testable import MangoZCore

final class NarrativeTests: XCTestCase {
    private var root: URL!
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-narrative-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func ts(_ minute: Int) -> String {
        String(format: "2026-12-18T09:%02d:00.000+08:00", minute)
    }

    private func makeProjector(_ events: [LedgerEvent]) throws -> Projector {
        let projector = try Projector(databaseURL: root.appending(path: "db/\(UUID().uuidString).sqlite"))
        try projector.rebuild(from: events, clock: FixedClock(fixedDate))
        return projector
    }

    private func correction(_ seq: Int64, topic: String?, statement: String, sourceSeq: Int64 = 1, origin: String = "user_said") -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts(Int(seq) % 60), type: .correction, source: .user,
            payload: CorrectionPayload(topic: topic, statement: statement, sourceSeq: sourceSeq, origin: origin).json
        )
    }

    private func system(_ seq: Int64) -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts(0), type: .system, source: .system, payload: SystemPayload(op: "start").json)
    }

    func testEmptyProfileHasFourSectionsInFixedOrderWithEmptyText() throws {
        let projector = try makeProjector([system(1)])
        let profile = try Narrative(projector: projector).profile()
        XCTAssertEqual(profile, """
        # 当前画像
        ## 关于你
        （暂无）
        ## 挂着的承诺
        （暂无）
        ## 人物
        （暂无）
        ## 程序
        （暂无）
        """)
    }

    func testProfileRendersFactsProspectsPeopleProceduresInOrder() throws {
        var events: [LedgerEvent] = [system(1)]
        events.append(correction(2, topic: "咖啡", statement: "爱拿铁", sourceSeq: 2))
        events.append(correction(3, topic: "茶", statement: "可能喜欢拿铁", sourceSeq: 2, origin: "inference"))
        events.append(correction(4, topic: "咖啡", statement: "其实爱美式", sourceSeq: 5)) // supersedes f_2
        // prospects: 一个 due=12-20、一个无 due；另建一个 done 不显示
        events.append(LedgerEvent(seq: 5, ts: ts(1), type: .prospect, source: .tool, payload: ProspectPayload(
            op: "add", id: "p_late", kind: "promise", title: "给妈妈回电话", dueAt: "2026-12-20T10:00:00.000+08:00"
        ).json))
        events.append(LedgerEvent(seq: 6, ts: ts(2), type: .prospect, source: .tool, payload: ProspectPayload(
            op: "add", id: "p_nodue", kind: "promise", title: "买个杯子"
        ).json))
        events.append(LedgerEvent(seq: 7, ts: ts(3), type: .prospect, source: .tool, payload: ProspectPayload(
            op: "add", id: "p_done", kind: "promise", title: "交电费", dueAt: "2026-12-19T10:00:00.000+08:00"
        ).json))
        events.append(LedgerEvent(seq: 8, ts: ts(4), type: .prospect, source: .tool, payload: ProspectPayload(op: "done", id: "p_done").json))
        // people / procedures 通过 growth(apply)
        events.append(LedgerEvent(seq: 9, ts: ts(5), type: .growth, source: .nightly, payload: GrowthPayload(
            op: "apply", tool: "relationship.propose", proposalID: "gp_1",
            args: .object(["name": .string("阿哲"), "rel": .string("朋友")]), evidence: [2]
        ).json))
        events.append(LedgerEvent(seq: 10, ts: ts(6), type: .growth, source: .nightly, payload: GrowthPayload(
            op: "apply", tool: "procedural.learn", proposalID: "gp_2",
            args: .object(["name": .string("周报"), "when_to_use": .string("写周报"), "steps": .array([.string("先结论")])]),
            evidence: [2]
        ).json))

        let profile = try Narrative(projector: makeProjector(events)).profile()
        XCTAssertEqual(profile, """
        # 当前画像
        ## 关于你
        - 咖啡：其实爱美式（user_said · seq 5 · 2026-12-18）
        - 茶：可能喜欢拿铁（inference · seq 2 · 2026-12-18） · 推断
        ## 挂着的承诺
        - [due 2026-12-20] 给妈妈回电话（promise · seq 5）
        - 买个杯子（promise · seq 6）
        ## 人物
        - 阿哲（朋友）
        ## 程序
        - 周报：写周报
        """)
        XCTAssertFalse(profile.contains("交电费"))
    }

    func testFactOrderingWeightThenSourceSeqThenID() throws {
        var events: [LedgerEvent] = [system(1)]
        // seq2 source 1 weight 1 / seq3 source 2 weight 1 / seq4 source 2 then demote? 保持 weight 1 同 source → id 升序
        events.append(correction(2, topic: "a", statement: "甲一", sourceSeq: 1))
        events.append(correction(3, topic: "b", statement: "乙二", sourceSeq: 1))
        events.append(correction(4, topic: "c", statement: "丙三", sourceSeq: 1))
        events.append(LedgerEvent(seq: 5, ts: ts(5), type: .forget, source: .user, payload: ForgetPayload(op: "demote", ids: ["f_2"]).json))
        let profile = try Narrative(projector: makeProjector(events)).profile()
        let lines = profile.components(separatedBy: "\n").filter { $0.hasPrefix("- ") }
        // 权重 1 的 f_3 / f_4 先（source_seq 相等 → id 升序 f_3 < f_4），权重 0.3 的 f_2 最后
        XCTAssertEqual(lines.map { String($0.prefix(6)) }, ["- b：乙二", "- c：丙三", "- a：甲一"])
    }

    func testProfileTruncatesOver2000TokensAndMarks() throws {
        var events: [LedgerEvent] = [system(1)]
        let filler = String(repeating: "长", count: 500)
        for index in 0..<30 {
            events.append(correction(Int64(index + 2), topic: "话题\(index)", statement: "\(filler)\(index)", sourceSeq: 1))
        }
        let profile = try Narrative(projector: makeProjector(events)).profile()
        XCTAssertTrue(profile.hasSuffix(Narrative.truncatedMarker))
        XCTAssertLessThanOrEqual(Narrative.estimateTokens(profile), 2000)
        let factLines = profile.components(separatedBy: "\n").filter { $0.hasPrefix("- 话题") }
        XCTAssertLessThan(factLines.count, 20, "从末尾逐条丢")
        XCTAssertTrue(profile.contains("## 程序\n（暂无）"))
    }

    func testSectionLimitsApplied() throws {
        var events: [LedgerEvent] = [system(1)]
        for index in 0..<25 {
            events.append(correction(Int64(index + 2), topic: "t\(index)", statement: "短\(index)", sourceSeq: 1))
        }
        let profile = try Narrative(projector: makeProjector(events)).profile()
        let factLines = profile.components(separatedBy: "\n").filter { $0.hasPrefix("- t") }
        XCTAssertEqual(factLines.count, 20)
        XCTAssertFalse(profile.contains(Narrative.truncatedMarker), "短行不超 2k 不截断")
    }

    // MARK: - P6.2：关系初始（meta.onboarding）

    private func onboarding(_ seq: Int64, answers: OnboardingAnswers) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts(Int(seq) % 60), type: .system, source: .onboarding,
            payload: SystemPayload(op: "onboarding", detail: "", key: "answers", value: answers.json).json
        )
    }

    func testProfileIncludesRelationInitialSectionFirst() throws {
        let answers = OnboardingAnswers(
            name: "小满", focus: "写代码",
            replyStyle: .conclusionFirst, answerLength: .concise, presence: .adaptive,
            avoid: "家里的事",
            quietStart: "23:30", quietEnd: "08:00", ritual: "周一早上的一句问候",
            proactive: .balanced
        )
        let events = [
            system(1),
            onboarding(2, answers: answers),
            correction(3, topic: "咖啡", statement: "爱拿铁", sourceSeq: 2),
        ]
        let profile = try Narrative(projector: makeProjector(events)).profile()
        XCTAssertEqual(profile, """
        # 当前画像
        ## 关系初始
        - 称呼：小满
        - 在忙：写代码
        - 沟通风格：先给结论，再展开
        - 回答长度：简短要点
        - 存在感：看场合切换
        - 静默时段：23:30–08:00
        - 主动程度：适度（每天最多 3 次主动开口）
        ## 关于你
        - 咖啡：爱拿铁（user_said · seq 2 · 2026-12-18）
        ## 挂着的承诺
        （暂无）
        ## 人物
        （暂无）
        ## 程序
        （暂无）
        """)
        // 旧字段不渲染
        XCTAssertFalse(profile.contains("别碰的话题"))
        XCTAssertFalse(profile.contains("第一个仪式"))
        XCTAssertFalse(profile.contains("家里的事"))
        XCTAssertFalse(profile.contains("周一早上的一句问候"))
    }

    func testRelationInitialOmitsSkippedTextFieldsButKeepsOptionsQuietAndProactive() throws {
        let allSkipped = OnboardingAnswers.allSkipped()
        let skippedProfile = try Narrative(projector: makeProjector([
            system(1), onboarding(2, answers: allSkipped),
        ])).profile()
        XCTAssertEqual(skippedProfile, """
        # 当前画像
        ## 关系初始
        - 沟通风格：先给结论，再展开
        - 回答长度：简短要点
        - 存在感：看场合切换
        - 静默时段：23:30–08:00
        - 主动程度：适度（每天最多 3 次主动开口）
        ## 关于你
        （暂无）
        ## 挂着的承诺
        （暂无）
        ## 人物
        （暂无）
        ## 程序
        （暂无）
        """)

        let partial = OnboardingAnswers(
            name: "小满",
            avoid: "家里的事",
            quietStart: "22:00", quietEnd: "07:00",
            ritual: "周一早上的问候",
            proactive: .active,
            skipped: ["focus", "avoid", "ritual", "reply_style", "answer_length", "presence"]
        )
        let partialProfile = try Narrative(projector: makeProjector([
            system(1), onboarding(2, answers: partial),
        ])).profile()
        XCTAssertTrue(partialProfile.contains("""
        ## 关系初始
        - 称呼：小满
        - 沟通风格：先给结论，再展开
        - 回答长度：简短要点
        - 存在感：看场合切换
        - 静默时段：22:00–07:00
        - 主动程度：积极（每天最多 5 次主动开口）
        ## 关于你
        """))
        XCTAssertFalse(partialProfile.contains("在忙"))
        XCTAssertFalse(partialProfile.contains("别碰的话题"))
        XCTAssertFalse(partialProfile.contains("第一个仪式"))
        XCTAssertFalse(partialProfile.contains("家里的事"))
        XCTAssertFalse(partialProfile.contains("周一早上的问候"))
    }

    func testRelationInitialUsesLatestOnboardingAndIgnoresInvalidMeta() throws {
        let first = OnboardingAnswers(name: "小满", proactive: .quiet)
        let second = OnboardingAnswers(name: "阿满", quietStart: "21:00", quietEnd: "06:00", proactive: .balanced)
        let profile = try Narrative(projector: makeProjector([
            system(1), onboarding(2, answers: first), onboarding(3, answers: second),
        ])).profile()
        XCTAssertTrue(profile.contains("- 称呼：阿满"))
        XCTAssertTrue(profile.contains("- 静默时段：21:00–06:00"))
        XCTAssertTrue(profile.contains("- 主动程度：适度（每天最多 3 次主动开口）"))
        XCTAssertFalse(profile.contains("小满"))

        let invalid = LedgerEvent(
            seq: 2, ts: ts(0), type: .system, source: .onboarding,
            payload: SystemPayload(op: "onboarding", detail: "", key: "answers", value: .string("broken")).json
        )
        let legacy = try Narrative(projector: makeProjector([system(1), invalid])).profile()
        XCTAssertEqual(legacy, """
        # 当前画像
        ## 关于你
        （暂无）
        ## 挂着的承诺
        （暂无）
        ## 人物
        （暂无）
        ## 程序
        （暂无）
        """)
    }

    func testProfileTruncationKeepsRelationInitialAndDropsFactsFirst() throws {
        let answers = OnboardingAnswers(name: "小满", focus: "写代码")
        var events: [LedgerEvent] = [system(1), onboarding(2, answers: answers)]
        let filler = String(repeating: "长", count: 500)
        for index in 0..<30 {
            events.append(correction(Int64(index + 3), topic: "话题\(index)", statement: "\(filler)\(index)", sourceSeq: 1))
        }
        let profile = try Narrative(projector: makeProjector(events)).profile()
        XCTAssertTrue(profile.contains("## 关系初始"))
        XCTAssertTrue(profile.contains("- 称呼：小满"))
        XCTAssertTrue(profile.contains("- 在忙：写代码"))
        XCTAssertTrue(profile.hasSuffix(Narrative.truncatedMarker))
        XCTAssertLessThanOrEqual(Narrative.estimateTokens(profile), 2000)
    }
    // MARK: - P7.3 评估事件不污染叙事画像

    func testEvalMetaDoesNotAlterProfileRelationInitial() throws {
        let answers = OnboardingAnswers(
            quietStart: "22:00", quietEnd: "07:00", proactive: .quiet,
            skipped: ["name", "focus", "avoid", "ritual"]
        )
        let events: [LedgerEvent] = [
            system(1),
            LedgerEvent(
                seq: 2, ts: ts(1), type: .system, source: .system,
                payload: SystemPayload(op: "onboarding", key: "answers", value: answers.json).json
            ),
            LedgerEvent(
                seq: 3, ts: ts(2), type: .system, source: .system,
                payload: SystemPayload(
                    op: "eval", key: "policy",
                    value: EvalPolicy(quietStart: "23:30", quietEnd: "08:00", proactiveDailyLimit: 0).json
                ).json
            ),
        ]
        let projector = try makeProjector(events)
        let before = try Narrative(projector: projector).profile()
        XCTAssertTrue(before.contains("## 关系初始"))
        XCTAssertTrue(before.contains("22:00–07:00"))
        XCTAssertEqual(try projector.evalPolicy().proactiveDailyLimit, 0)
        // 叙事画像只读 onboarding，不被 eval policy 改写
        XCTAssertEqual(try Narrative(projector: projector).profile(), before)
    }

}