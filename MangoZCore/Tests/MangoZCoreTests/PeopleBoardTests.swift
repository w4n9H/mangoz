import XCTest
@testable import MangoZCore

/// P5.2：朋友抽屉读模型（`PeopleBoard`）+ 投影读 API（`people()` / `facts(about:)`）。
final class PeopleBoardTests: XCTestCase {
    private var root: URL!
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-people-board-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func day(_ hour: Int, _ minute: Int, day: Int = 21) -> String {
        String(format: "2026-12-%02dT%02d:%02d:00.000+08:00", day, hour, minute)
    }

    private func makeProjector(_ events: [LedgerEvent]) throws -> Projector {
        let projector = try Projector(databaseURL: root.appending(path: "db/\(UUID().uuidString).sqlite"))
        try projector.rebuild(from: events, clock: FixedClock(fixedDate))
        return projector
    }

    private func personEvent(
        _ seq: Int64, name: String, rel: String? = nil, privacy: String? = nil, at: String? = nil
    ) -> LedgerEvent {
        var args: [String: JSONValue] = ["name": .string(name)]
        if let rel { args["rel"] = .string(rel) }
        if let privacy { args["privacy"] = .string(privacy) }
        return LedgerEvent(
            seq: seq, ts: at ?? day(10, 0), type: .growth, source: .nightly,
            payload: GrowthPayload(
                op: "apply", tool: "relationship.propose", proposalID: "gp_\(seq)",
                args: .object(args), evidence: []
            ).json
        )
    }

    private func factEvent(
        _ seq: Int64, about: String, topic: String? = nil, statement: String,
        sourceSeq: Int64 = 1, origin: String? = nil, at: String? = nil
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: at ?? day(10, 0), type: .correction, source: .user,
            payload: CorrectionPayload(
                about: about, topic: topic, statement: statement, sourceSeq: sourceSeq, origin: origin
            ).json
        )
    }

    // MARK: - 卡片与排序

    func testPeopleOrderedByCreatedSeqWithCards() throws {
        let projector = try makeProjector([
            personEvent(1, name: "阿哲", rel: "朋友", at: day(9, 0)),
            personEvent(2, name: "小满", at: day(9, 5)),
            factEvent(3, about: "p_1", topic: "吃", statement: "不吃辣", sourceSeq: 4, at: day(11, 0)),
            factEvent(4, about: "p_1", topic: "玩", statement: "喜欢爬山", sourceSeq: 5, at: day(11, 5)),
            factEvent(5, about: "p_2", topic: "住", statement: "住在杭州", sourceSeq: 6, at: day(11, 10)),
        ])
        let board = try PeopleBoard.build(projector: projector, config: .default, timeZone: tz)
        XCTAssertFalse(board.hidden)
        XCTAssertEqual(board.people.map(\.id), ["p_1", "p_2"], "人物按 created_seq 升序")

        let first = board.people[0]
        XCTAssertEqual(first.name, "阿哲")
        XCTAssertEqual(first.initial, "阿")
        XCTAssertEqual(first.rel, "朋友")
        XCTAssertFalse(first.isPrivate)
        XCTAssertNil(first.privacyLabel)
        XCTAssertEqual(first.factCount, 2)
        XCTAssertEqual(first.factCountLabel, "2 条")
        XCTAssertEqual(first.timeline.map(\.statement), ["喜欢爬山", "不吃辣"], "时间线按 source_seq 降序")

        let second = board.people[1]
        XCTAssertEqual(second.name, "小满")
        XCTAssertEqual(second.initial, "小")
        XCTAssertNil(second.rel)
        XCTAssertEqual(second.factCount, 1)
        XCTAssertEqual(second.factCountLabel, "1 条")
    }

    func testFactsOrderedBySourceSeqDescThenObservedAtDescThenID() throws {
        let projector = try makeProjector([
            personEvent(1, name: "阿哲"),
            factEvent(2, about: "p_1", topic: "作息", statement: "早", sourceSeq: 10, at: day(10, 0)),
            factEvent(3, about: "p_1", topic: "吃", statement: "晚一", sourceSeq: 10, at: day(11, 0)),
            factEvent(4, about: "p_1", topic: "玩", statement: "晚二", sourceSeq: 10, at: day(11, 0)),
            factEvent(5, about: "p_1", topic: "住", statement: "最高", sourceSeq: 12, at: day(9, 0)),
        ])
        let board = try PeopleBoard.build(projector: projector, config: .default, timeZone: tz)
        let timeline = try XCTUnwrap(board.people.first).timeline
        XCTAssertEqual(timeline.map(\.factID), ["f_5", "f_3", "f_4", "f_2"])

        // 投影读 API 同口径（只 active）
        XCTAssertEqual(try projector.facts(about: "p_1").map(\.id), ["f_5", "f_3", "f_4", "f_2"])
    }

    // MARK: - 来源标签与行格式

    func testUserSaidLineFormat() throws {
        let projector = try makeProjector([
            personEvent(1, name: "阿哲"),
            factEvent(2, about: "p_1", statement: "不吃辣", sourceSeq: 921,
                      origin: nil, at: "2026-11-02T09:00:00.000+08:00"),
        ])
        let board = try PeopleBoard.build(projector: projector, config: .default, timeZone: tz)
        let row = try XCTUnwrap(board.people.first?.timeline.first)
        XCTAssertEqual(row.origin, "user_said", "缺 origin 默认 user_said")
        XCTAssertEqual(row.originLabel, "你说过")
        XCTAssertFalse(row.isInference)
        XCTAssertEqual(row.seq, 921)
        XCTAssertEqual(row.observedDay, "11-02")
        XCTAssertEqual(row.line, "· 不吃辣（你说过 · seq 921 · 11-02）")
    }

    func testInferenceFactLabeledInferenceNotUserSaid() throws {
        let projector = try makeProjector([
            personEvent(1, name: "阿哲"),
            factEvent(2, about: "p_1", statement: "不吃辣", sourceSeq: 7,
                      origin: "inference", at: "2026-11-02T09:00:00.000+08:00"),
        ])
        let board = try PeopleBoard.build(projector: projector, config: .default, timeZone: tz)
        let row = try XCTUnwrap(board.people.first?.timeline.first)
        XCTAssertEqual(row.origin, "inference")
        XCTAssertEqual(row.originLabel, "推断")
        XCTAssertTrue(row.isInference)
        XCTAssertEqual(row.line, "· 不吃辣（推断 · seq 7 · 11-02）")
        XCTAssertFalse(row.line.contains("你说过"), "推断不升格成你说过")
    }

    func testToolOutputFactLabeledChecked() throws {
        let projector = try makeProjector([
            personEvent(1, name: "阿哲"),
            factEvent(2, about: "p_1", statement: "人在上海", sourceSeq: 8,
                      origin: "tool_output", at: "2026-11-03T09:00:00.000+08:00"),
        ])
        let board = try PeopleBoard.build(projector: projector, config: .default, timeZone: tz)
        let row = try XCTUnwrap(board.people.first?.timeline.first)
        XCTAssertEqual(row.originLabel, "查到")
        XCTAssertFalse(row.isInference)
        XCTAssertTrue(row.line.hasPrefix("· 人在上海（查到 · seq 8 · 11-03）"))
    }

    // MARK: - 隐私 / 隐藏

    func testPrivatePrivacyChipAndNormalHasNone() throws {
        let projector = try makeProjector([
            personEvent(1, name: "阿哲", privacy: "private"),
            personEvent(2, name: "小满", privacy: "normal"),
        ])
        let board = try PeopleBoard.build(projector: projector, config: .default, timeZone: tz)
        let cards = Dictionary(uniqueKeysWithValues: board.people.map { ($0.id, $0) })
        XCTAssertEqual(cards["p_1"]?.isPrivate, true)
        XCTAssertEqual(cards["p_1"]?.privacyLabel, "私密")
        XCTAssertEqual(cards["p_2"]?.isPrivate, false)
        XCTAssertNil(cards["p_2"]?.privacyLabel)
    }

    func testHiddenPeopleAreFilteredOutButNotDeleted() throws {
        let projector = try makeProjector([
            personEvent(1, name: "阿哲", rel: "朋友"),
            personEvent(2, name: "小满"),
            factEvent(3, about: "p_1", statement: "不吃辣", sourceSeq: 4),
        ])
        let config = LookbackConfig(hiddenPeople: ["p_1"])
        let board = try PeopleBoard.build(projector: projector, config: config, timeZone: tz)
        XCTAssertFalse(board.hidden)
        XCTAssertEqual(board.people.map(\.id), ["p_2"], "隐藏的人不显示")
        XCTAssertEqual(try projector.people().map(\.id), ["p_1", "p_2"], "人还在投影里，不删数据")
        XCTAssertEqual(try projector.facts(about: "p_1").count, 1, "事实也还在")
    }

    func testPeopleHiddenGivesHiddenNotice() throws {
        let projector = try makeProjector([
            personEvent(1, name: "阿哲"),
            personEvent(2, name: "小满"),
        ])
        let config = LookbackConfig(peopleHidden: true)
        let board = try PeopleBoard.build(projector: projector, config: config, timeZone: tz)
        XCTAssertTrue(board.hidden)
        XCTAssertTrue(board.people.isEmpty)
        XCTAssertEqual(PeopleBoard.hiddenNotice, "关系已隐藏")
        XCTAssertTrue(try projector.people().count == 2, "整个抽屉隐藏也不删数据")
    }

    func testHiddenPeopleKeepNamesInConfigOrder() throws {
        let projector = try makeProjector([
            personEvent(1, name: "阿哲", rel: "朋友"),
            personEvent(2, name: "小满"),
        ])
        let config = LookbackConfig(hiddenPeople: ["p_2", "ghost", "p_1"])
        let board = try PeopleBoard.build(projector: projector, config: config, timeZone: tz)
        XCTAssertTrue(board.people.isEmpty, "两人都隐藏")
        XCTAssertEqual(board.hiddenPeople.map(\.id), ["p_2", "ghost", "p_1"], "按配置顺序列已隐藏")
        XCTAssertEqual(board.hiddenPeople.map(\.name), ["小满", "ghost", "阿哲"], "投影里有名字就用真名，查不到回退 id")
    }

    func testHiddenPeopleListSurvivesWholesaleDrawerHide() throws {
        let projector = try makeProjector([
            personEvent(1, name: "阿哲"),
            personEvent(2, name: "小满"),
        ])
        let config = LookbackConfig(peopleHidden: true, hiddenPeople: ["p_1"])
        let board = try PeopleBoard.build(projector: projector, config: config, timeZone: tz)
        XCTAssertTrue(board.hidden, "整个抽屉隐藏态不变")
        XCTAssertEqual(board.hiddenPeople.map(\.name), ["阿哲"], "整个抽屉隐藏时仍能列出单个已隐藏的人")
    }

    // MARK: - 空态与过滤

    func testPersonWithoutFactsHasEmptyTimeline() throws {
        let projector = try makeProjector([personEvent(1, name: "阿哲")])
        let board = try PeopleBoard.build(projector: projector, config: .default, timeZone: tz)
        let card = try XCTUnwrap(board.people.first)
        XCTAssertEqual(card.factCount, 0)
        XCTAssertEqual(card.factCountLabel, "0 条")
        XCTAssertTrue(card.timeline.isEmpty)
        XCTAssertEqual(PeopleBoard.emptyFactsNotice, "只知道名字，你还没细说")
    }

    func testEmptyPeopleBoard() throws {
        let projector = try makeProjector([])
        let board = try PeopleBoard.build(projector: projector, config: .default, timeZone: tz)
        XCTAssertTrue(board.people.isEmpty)
        XCTAssertFalse(board.hidden)
        XCTAssertEqual(try projector.people(), [])
    }

    func testSupersededAndExpiredFactsAreExcluded() throws {
        let projector = try makeProjector([
            personEvent(1, name: "阿哲"),
            factEvent(2, about: "p_1", topic: "吃", statement: "旧说法", sourceSeq: 1),
            factEvent(3, about: "p_1", topic: "吃", statement: "新说法", sourceSeq: 1),
            factEvent(4, about: "p_1", topic: "住", statement: "会被失效", sourceSeq: 2),
            LedgerEvent(seq: 5, ts: day(10, 10), type: .forget, source: .user,
                        payload: ForgetPayload(op: "expire", ids: ["f_4"]).json),
        ])
        let board = try PeopleBoard.build(projector: projector, config: .default, timeZone: tz)
        XCTAssertEqual(board.people.first?.timeline.map(\.statement), ["新说法"],
                       "被覆盖 / 失效的 fact 不出现在时间线")
        XCTAssertEqual(try projector.facts(about: "p_1").map(\.statement), ["新说法"])
    }

    func testSelfFactsAreNotMixedIntoPersonTimeline() throws {
        let projector = try makeProjector([
            personEvent(1, name: "阿哲"),
            factEvent(2, about: "self", statement: "我爱拿铁", sourceSeq: 3),
            factEvent(3, about: "p_1", statement: "不吃辣", sourceSeq: 4),
        ])
        let board = try PeopleBoard.build(projector: projector, config: .default, timeZone: tz)
        XCTAssertEqual(board.people.first?.timeline.map(\.statement), ["不吃辣"])
    }

    func testBuildIsDeterministic() throws {
        let projector = try makeProjector([
            personEvent(1, name: "阿哲", rel: "朋友"),
            personEvent(2, name: "小满", privacy: "private"),
            factEvent(3, about: "p_1", statement: "不吃辣", sourceSeq: 4),
            factEvent(4, about: "p_2", statement: "住在杭州", sourceSeq: 5, origin: "inference"),
        ])
        let first = try PeopleBoard.build(projector: projector, config: .default, timeZone: tz)
        let second = try PeopleBoard.build(projector: projector, config: .default, timeZone: tz)
        XCTAssertEqual(first, second)
    }
}
