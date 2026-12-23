import XCTest
@testable import MangoZCore

/// 方案 1 + 2：自我设定（性别 → 代词 他/她、主要性格标签 + 自定义标签）与文档 / 叙事文案随代词渲染。
final class SelfProfileTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)
    private var root: URL!

    private final class CaptureModel: ModelClient, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [ModelRequest] = []
        private let reply: String

        init(reply: String) { self.reply = reply }

        func complete(_ request: ModelRequest) async throws -> ModelResponse {
            lock.lock()
            recorded.append(request)
            lock.unlock()
            return ModelResponse(text: reply)
        }

        var requests: [ModelRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }
    }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-self-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func makeProjector(_ events: [LedgerEvent] = []) throws -> Projector {
        let projector = try Projector(databaseURL: root.appending(path: "db/\(UUID().uuidString).sqlite"))
        if !events.isEmpty { try projector.apply(events) }
        return projector
    }

    private func configEvent(_ seq: Int64, _ value: JSONValue) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: "2026-12-23T10:00:0\(seq).000+08:00",
            type: .system, source: .system,
            payload: SystemPayload(op: "config", detail: "", key: "self", value: value).json
        )
    }

    private func ts(_ second: Int) -> String {
        String(format: "2026-12-21T12:10:%02d+08:00", second)
    }

    // MARK: - 配置

    func testConfigDefaultsNormalizationAndRoundtrip() throws {
        let defaults = SelfProfileConfig()
        XCTAssertEqual(defaults.gender, .female)
        XCTAssertEqual(defaults.pronoun, "她")
        XCTAssertEqual(defaults.traits, SelfProfileConfig.defaultTraits)
        XCTAssertTrue(defaults.customTraits.isEmpty)
        XCTAssertEqual(SelfGender.allCases.map(\.title), ["女", "男"])
        XCTAssertEqual(SelfGender.allCases.map(\.pronoun), ["她", "他"])
        for gender in SelfGender.allCases {
            let config = SelfProfileConfig(gender: gender)
            XCTAssertEqual(SelfProfileConfig(json: config.json), config)
            XCTAssertEqual(config.gender.rawValue, gender == .female ? "female" : "male")
        }
        XCTAssertNil(SelfProfileConfig(json: .object(["gender": .string("robot")])))
        XCTAssertNil(SelfProfileConfig(json: .object([:])))

        // 标签规范化：只留预设、按预设顺序去重；自定义去空 / 去重 / 不撞预设 / 截长 / 限量
        let long = String(repeating: "长", count: 20)
        let normalized = SelfProfileConfig(
            gender: .male,
            traits: ["可靠", "安静", "不存在", "安静"],
            customTraits: ["  慢热  ", "慢热", "", "安静", long, "甲", "乙", "丙", "丁"]
        )
        XCTAssertEqual(normalized.traits, ["安静", "可靠"])
        XCTAssertEqual(
            normalized.customTraits,
            ["慢热", String(repeating: "长", count: SelfProfileConfig.maxCustomTraitLength), "甲", "乙", "丙"]
        )
        XCTAssertEqual(normalized.pronoun, "他")
        XCTAssertTrue(SelfProfileConfig(gender: .male).canonicalText.contains("\"male\""))
    }

    func testConfigFoldsMetaAndIgnoresBadValue() throws {
        let projector = try makeProjector()
        defer { projector.close() }

        XCTAssertNil(SelfProfileConfig.configured(projector: projector), "未配置时不当成已设置")
        XCTAssertEqual(SelfProfileConfig.load(projector: projector), SelfProfileConfig())

        try projector.apply([configEvent(1, SelfProfileConfig(gender: .male, traits: ["利落"], customTraits: ["慢热"]).json)])
        XCTAssertEqual(
            SelfProfileConfig.configured(projector: projector),
            SelfProfileConfig(gender: .male, traits: ["利落"], customTraits: ["慢热"])
        )
        XCTAssertEqual(SelfProfileConfig.load(projector: projector).pronoun, "他")

        // 坏值忽略、保留旧 meta
        try projector.apply([configEvent(2, .object(["gender": .string("robot")]))])
        XCTAssertEqual(SelfProfileConfig.load(projector: projector).pronoun, "他")
        XCTAssertEqual(SelfProfileConfig.load(projector: projector).traits, ["利落"])
    }

    // MARK: - 画像

    func testProfileRendersSelfSectionOnlyWhenConfigured() throws {
        let plain = try makeProjector()
        defer { plain.close() }
        let plainProfile = try Narrative(projector: plain).profile()
        XCTAssertFalse(plainProfile.contains("关于我自己"), "未配置不改旧画像")
        XCTAssertEqual(
            plainProfile,
            """
            # 当前画像
            ## 关于你
            （暂无）
            ## 挂着的承诺
            （暂无）
            ## 人物
            （暂无）
            ## 程序
            （暂无）
            """
        )

        let projector = try makeProjector([
            configEvent(1, SelfProfileConfig(
                gender: .male, traits: ["安静", "可靠"], customTraits: ["慢热"]
            ).json),
        ])
        defer { projector.close() }
        let profile = try Narrative(projector: projector).profile()
        XCTAssertEqual(
            profile,
            """
            # 当前画像
            ## 关于我自己
            - 性别：男 · 代词：他（前文里的「她」一律读作「他」）
            - 主要性格：安静、可靠
            - 补充性格：慢热
            ## 关于你
            （暂无）
            ## 挂着的承诺
            （暂无）
            ## 人物
            （暂无）
            ## 程序
            （暂无）
            """
        )

        // 默认女她时只换性别行，不追加「读作」说明
        let female = try makeProjector([
            configEvent(1, SelfProfileConfig(gender: .female, traits: ["幽默"]).json),
        ])
        defer { female.close() }
        let femaleProfile = try Narrative(projector: female).profile()
        XCTAssertTrue(femaleProfile.contains("- 性别：女 · 代词：她\n- 主要性格：幽默\n## 关于你"))
    }

    // MARK: - 文案随代词

    func testPronounRendersAcrossCoreCopy() throws {
        // 承诺卡标签（含投影构建）
        XCTAssertEqual(CommitmentBoard.kindLabel("promise", pronoun: "他"), "他许给你")
        XCTAssertEqual(CommitmentBoard.kindLabel("promise"), "她许给你")
        let boardProjector = try makeProjector([
            configEvent(1, SelfProfileConfig(gender: .male).json),
            LedgerEvent(
                seq: 2, ts: "2026-12-23T10:01:00.000+08:00", type: .prospect, source: .tool,
                payload: ProspectPayload(op: "add", id: "p_1", kind: "promise", title: "交房租").json
            ),
        ])
        defer { boardProjector.close() }
        let board = try CommitmentBoard.build(projector: boardProjector, now: fixedDate, timeZone: tz)
        XCTAssertEqual(board.open.first?.kindLabel, "他许给你")

        // 用户模型标题
        XCTAssertEqual(UserModelBoard.heading(pronoun: "他"), "他眼中的你")
        XCTAssertEqual(UserModelBoard.heading(), "她眼中的你")

        // 召回块
        let hit = TestFixtures.hit(
            kind: .message, refID: "15", seq: 15, ts: "2026-12-18T15:31:00+08:00",
            quote: "我记住了", origin: .assistantSaid, weight: 0.6, evidence: false
        )
        XCTAssertTrue(ContextAssembler.recallBlock([hit], pronoun: "他").contains("他之前说过 ⚠︎非证据"))
        XCTAssertTrue(ContextAssembler.recallBlock([hit]).contains("她之前说过 ⚠︎非证据"))

        // 红线 / 异常 / 探针展示名
        let card = Scorecard(
            week: "2026-W51",
            windowStart: "2026-12-14T00:00:00.000+08:00",
            windowEnd: "2026-12-21T00:00:00.000+08:00",
            generatedAt: "2026-12-22T10:00:00.000+08:00",
            truth: TrustScore(unsourcedClaims: 2, unsourcedDays: 1, sampleSize: 5),
            selfScore: SelfScore(probesPassed: 3, probesTotal: 5, probesFailed: 2)
        )
        XCTAssertEqual(
            RedlineGuard.evaluate(card, pronoun: "他").first(where: { $0.id == .red05 })?.message,
            "成长已冻结，先看他为什么变成这样"
        )
        XCTAssertEqual(
            RedlineGuard.evaluate(card).first(where: { $0.id == .red05 })?.message,
            "成长已冻结，先看她为什么变成这样"
        )
        XCTAssertTrue(
            ScorecardRender.anomalies(card, hits: [], pronoun: "他")
                .contains { $0.contains("他 2 次把「你说过」和「他查到」混着说") }
        )
        XCTAssertEqual(DriftProbes.displayName("口吻还是她吗", pronoun: "他"), "口吻还是他吗")
        XCTAssertEqual(DriftProbes.probeNames[1], "口吻还是她吗", "落账探针名保持稳定")
    }

    func testLookbackFeedUsesPronoun() {
        let user = LedgerEvent(
            seq: 1, ts: ts(0), turn: "t_1", type: .userMessage, source: .user,
            payload: UserMessagePayload(text: "在吗", channel: "m").json
        )
        let reply = LedgerEvent(
            seq: 2, ts: ts(5), turn: "t_1", type: .assistantMessage, source: .assistant,
            payload: AssistantMessagePayload(text: "在", kind: "chat", ctxHash: "").json
        )
        let proactive = LedgerEvent(
            seq: 3, ts: ts(30), type: .assistantMessage, source: .assistant,
            payload: AssistantMessagePayload(text: "早", kind: "proactive", ctxHash: "").json
        )
        let noReplyUser = LedgerEvent(
            seq: 4, ts: ts(40), turn: "t_2", type: .userMessage, source: .user,
            payload: UserMessagePayload(text: "查一下", channel: "m").json
        )
        let toolCall = LedgerEvent(
            seq: 5, ts: ts(41), turn: "t_2", type: .toolCall, source: .tool,
            payload: ToolCallPayload(callID: "c_1", tool: "web.search", args: .object([:]), effect: .read, gate: .auto).json
        )
        let toolResult = LedgerEvent(
            seq: 6, ts: ts(42), turn: "t_2", type: .toolResult, source: .tool,
            payload: ToolResultPayload(callID: "c_1", tool: "web.search", status: .ok, content: "ok").json
        )

        let days = LookbackFeed.build(
            events: [user, reply, proactive, noReplyUser, toolCall, toolResult],
            ticks: [], now: Timestamp.parse(ts(59))!, timeZone: tz, pronoun: "他"
        )
        let headlines = days.flatMap(\.groups).map(\.headline)
        XCTAssertTrue(headlines.contains { $0.contains("他回 \"在\"") })
        XCTAssertTrue(headlines.contains { $0.contains("他主动开口 · 早") })
        XCTAssertTrue(headlines.contains { $0.contains("他查了 1 步") })
        let rows = days.flatMap(\.groups).flatMap(\.rows).map(\.text)
        XCTAssertTrue(rows.contains("他：在"))

        let defaultDays = LookbackFeed.build(
            events: [user, reply], ticks: [], now: Timestamp.parse(ts(59))!, timeZone: tz
        )
        XCTAssertTrue(defaultDays.flatMap(\.groups).map(\.headline).contains { $0.contains("她回 \"在\"") })

        // 无回复：只有 user，没有 assistant / tool_result
        let noReplyDays = LookbackFeed.build(
            events: [noReplyUser], ticks: [], now: Timestamp.parse(ts(59))!, timeZone: tz, pronoun: "他"
        )
        XCTAssertTrue(noReplyDays.flatMap(\.groups).map(\.headline).contains { $0.contains("他还没回") })
    }

    func testWakeJudgePromptUsesPronoun() async throws {
        let projector = try makeProjector([configEvent(1, SelfProfileConfig(gender: .male).json)])
        defer { projector.close() }
        let model = CaptureModel(reply: #"{"matter": false, "items": []}"#)
        let judge = ModelWakeJudge(model: model, projector: projector, timeZone: tz)
        _ = await judge.judgeHeartbeat([
            HeartbeatCandidate(refSeq: 1, kind: "prospect", summary: "交房租"),
        ])
        let request = try XCTUnwrap(model.requests.first)
        let system = try XCTUnwrap(request.messages.first?.content)
        XCTAssertTrue(system.contains("你是他的心跳预筛"))
        XCTAssertTrue(system.contains("值得他醒一次检查"))
    }
}
