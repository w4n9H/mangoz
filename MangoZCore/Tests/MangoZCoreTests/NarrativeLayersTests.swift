import XCTest
@testable import MangoZCore

/// P5.8：叙事层后四页读模型（`UserModelBoard` / `EpisodesBoard` / `ProceduresBoard` / `ArchiveOverview`）
/// + 投影读 API（`Projector.episodes()` / `procedures()`）。
final class NarrativeLayersTests: XCTestCase {
    private var root: URL!
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-narrative-layers-\(UUID().uuidString)", directoryHint: .isDirectory)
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

    private func factEvent(
        _ seq: Int64, about: String = "self", topic: String? = nil, statement: String,
        sourceSeq: Int64, origin: String? = nil, at: String? = nil
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: at ?? day(10, 0), type: .correction, source: .user,
            payload: CorrectionPayload(
                about: about, topic: topic, statement: statement,
                sourceSeq: sourceSeq, origin: origin
            ).json
        )
    }

    private func forgetEvent(_ seq: Int64, op: String, ids: [String], at: String? = nil) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: at ?? day(10, 0), type: .forget, source: .user,
            payload: ForgetPayload(op: op, ids: ids).json
        )
    }

    private func episodeEvent(
        _ seq: Int64, id: String, day dayString: String, title: String, body: String,
        fromSeq: Int64, toSeq: Int64, at: String? = nil
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: at ?? day(22, 0), type: .episode, source: .nightly,
            payload: EpisodePayload(
                id: id, day: dayString, title: title, body: body, fromSeq: fromSeq, toSeq: toSeq
            ).json
        )
    }

    private func procedureEvent(
        _ seq: Int64, name: String, whenToUse: String, steps: [String],
        evidence: [Int64] = [], at: String? = nil
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: at ?? day(3, 0), type: .growth, source: .nightly,
            payload: GrowthPayload(
                op: "apply", tool: "procedural_learn", proposalID: "gp_\(seq)",
                args: .object([
                    "name": .string(name),
                    "when_to_use": .string(whenToUse),
                    "steps": .array(steps.map { .string($0) }),
                ]),
                evidence: evidence
            ).json
        )
    }

    // MARK: - 用户模型

    func testConfidenceAndValidityLabels() {
        XCTAssertEqual(UserModelBoard.confidence(forWeight: 1.0), "高")
        XCTAssertEqual(UserModelBoard.confidence(forWeight: 0.9), "高")
        XCTAssertEqual(UserModelBoard.confidence(forWeight: 0.89), "中")
        XCTAssertEqual(UserModelBoard.confidence(forWeight: 0.5), "中")
        XCTAssertEqual(UserModelBoard.confidence(forWeight: 0.49), "低")
        XCTAssertEqual(UserModelBoard.confidenceLabel(forWeight: 0.95), "置信度 高")
        XCTAssertEqual(UserModelBoard.confidenceLabel(forWeight: 0.6), "置信度 中")
        XCTAssertEqual(UserModelBoard.confidenceLabel(forWeight: 0.3), "置信度 低")

        XCTAssertEqual(UserModelBoard.validityLabel(origin: "user_said", weight: 1.0), "长期有效")
        XCTAssertEqual(UserModelBoard.validityLabel(origin: "user_said", weight: 0.9), "长期有效")
        XCTAssertEqual(UserModelBoard.validityLabel(origin: "user_said", weight: 0.6), "持续观察")
        XCTAssertEqual(UserModelBoard.validityLabel(origin: "tool_output", weight: 1.0), "持续观察")
        XCTAssertEqual(UserModelBoard.validityLabel(origin: "inference", weight: 0.6), "推断 · 待确认")
        XCTAssertEqual(UserModelBoard.validityLabel(origin: "user_said", weight: 0.3), "已降权")
        XCTAssertEqual(UserModelBoard.validityLabel(origin: "inference", weight: 0.4), "已降权",
                       "降权优先于推断标签")
    }

    func testUserModelBoardSortsBySourceSeqDescAndDerivesLabels() throws {
        let projector = try makeProjector([
            factEvent(1, topic: "作息", statement: "你习惯早起", sourceSeq: 10,
                      origin: "user_said", at: day(9, 0, day: 19)),
            factEvent(2, topic: "口味", statement: "你爱喝拿铁", sourceSeq: 12,
                      origin: "tool_output", at: day(8, 0, day: 20)),
            factEvent(3, about: "p_1", topic: "吃", statement: "不吃辣", sourceSeq: 99,
                      origin: "user_said", at: day(9, 0)),
            factEvent(4, topic: "脾气", statement: "你性子急", sourceSeq: 12,
                      origin: "inference", at: day(8, 30, day: 21)),
            forgetEvent(5, op: "demote", ids: ["f_1"], at: day(10, 0)),
        ])
        let board = try UserModelBoard.build(projector: projector, timeZone: tz)
        XCTAssertFalse(board.isEmpty)
        XCTAssertEqual(board.facts.map(\.factID), ["f_4", "f_2", "f_1"],
                       "source_seq 降序、同 source 按 observed_at 降序；只取 about=self 的 active 行")

        let inference = board.facts[0]
        XCTAssertEqual(inference.statement, "你性子急")
        XCTAssertEqual(inference.sourceLabel, "来源 · 12-21 seq 12")
        XCTAssertEqual(inference.confidenceLabel, "置信度 低")
        XCTAssertEqual(inference.validityLabel, "已降权")
        XCTAssertEqual(inference.confidence, "低")
        XCTAssertTrue(inference.isInference)
        XCTAssertTrue(inference.isDemoted)

        let tool = board.facts[1]
        XCTAssertEqual(tool.statement, "你爱喝拿铁")
        XCTAssertEqual(tool.sourceLabel, "来源 · 12-20 seq 12")
        XCTAssertEqual(tool.confidenceLabel, "置信度 高")
        XCTAssertEqual(tool.validityLabel, "持续观察")
        XCTAssertFalse(tool.isInference)
        XCTAssertFalse(tool.isDemoted)

        let demoted = board.facts[2]
        XCTAssertEqual(demoted.statement, "你习惯早起")
        XCTAssertEqual(demoted.sourceLabel, "来源 · 12-19 seq 10")
        XCTAssertEqual(demoted.confidenceLabel, "置信度 低")
        XCTAssertEqual(demoted.validityLabel, "已降权")
        XCTAssertEqual(demoted.weight, 0.3, accuracy: 0.0001)
    }

    func testUserModelOpenStateAndCopy() throws {
        let empty = try UserModelBoard.build(projector: try makeProjector([]), timeZone: tz)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(UserModelBoard.heading(), "她眼中的你")
        XCTAssertEqual(UserModelBoard.subtitle, "核心层 · 带来源 / 置信度")
        XCTAssertEqual(UserModelBoard.emptyNotice, "还没形成关于你的画像")
        XCTAssertEqual(UserModelBoard.footer,
                       "每条都带来源、置信度、有效期；改的是叙事投影，原始档案只追加。")

        let onlyOther = try UserModelBoard.build(
            projector: try makeProjector([
                factEvent(1, about: "p_1", topic: "吃", statement: "不吃辣", sourceSeq: 2),
            ]),
            timeZone: tz
        )
        XCTAssertTrue(onlyOther.isEmpty, "别人的事实不进「她眼中的你」")
    }

    // MARK: - 情景

    func testEpisodesBoardActiveOnlySortedByCreatedSeqDesc() throws {
        let projector = try makeProjector([
            episodeEvent(2, id: "ep_2", day: "2026-12-20", title: "周六爬山",
                         body: "你和阿哲去爬山", fromSeq: 3, toSeq: 7),
            episodeEvent(5, id: "ep_5", day: "2026-12-20", title: "周一赶工",
                         body: "你把方案改完", fromSeq: 20, toSeq: 20),
            forgetEvent(6, op: "expire", ids: ["ep_2"], at: day(23, 0)),
            episodeEvent(8, id: "ep_8", day: "2026-12-21", title: "深夜长谈",
                         body: "你和小满聊到很晚", fromSeq: 9, toSeq: 12),
        ])
        let board = try EpisodesBoard.build(projector: projector)
        XCTAssertEqual(board.episodes.map(\.id), ["ep_8", "ep_5"],
                       "只取 active，按 created_seq 降序")
        XCTAssertFalse(board.isEmpty)

        let first = board.episodes[0]
        XCTAssertEqual(first.title, "深夜长谈")
        XCTAssertEqual(first.body, "你和小满聊到很晚")
        XCTAssertEqual(first.day, "2026-12-21")
        XCTAssertEqual(first.dayLabel, "12-21")
        XCTAssertEqual(first.seqLabel, "src seq 9–12")
        XCTAssertEqual(first.fromSeq, 9)
        XCTAssertEqual(first.toSeq, 12)
        XCTAssertEqual(first.createdSeq, 8)

        let second = board.episodes[1]
        XCTAssertEqual(second.dayLabel, "12-20")
        XCTAssertEqual(second.seqLabel, "src seq 20", "from == to 时只显示单个 seq")
    }

    func testEpisodesEmptyStateAndDeleteFiltered() throws {
        let empty = try EpisodesBoard.build(projector: try makeProjector([]))
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(EpisodesBoard.emptyNotice, "还没有情景摘要（夜间整理后出现）")
        XCTAssertEqual(EpisodesBoard.heading, "情景记忆")
        XCTAssertEqual(EpisodesBoard.subtitle, "带时间 · 衰减快")
        XCTAssertEqual(EpisodesBoard.footer, "事件原样留在原始档案；这里只放带时间、地点、人物的回忆。")

        let deleted = try EpisodesBoard.build(
            projector: try makeProjector([
                episodeEvent(2, id: "ep_2", day: "2026-12-20", title: "周六爬山",
                             body: "…", fromSeq: 1, toSeq: 4),
                forgetEvent(3, op: "delete", ids: ["ep_2"], at: day(23, 0)),
            ])
        )
        XCTAssertTrue(deleted.isEmpty)
    }

    // MARK: - 程序

    func testProceduresBoardFieldsStepsAndSorting() throws {
        let projector = try makeProjector([
            procedureEvent(3, name: "早间简报流程", whenToUse: "每天早上先看日历",
                           steps: ["读日历", "列三件事"], evidence: [1, 2]),
            procedureEvent(6, name: "修 CI", whenToUse: "流水线红了",
                           steps: ["看日志", "复现", "修"], evidence: [5]),
            procedureEvent(9, name: "旧习惯", whenToUse: "已经不用了",
                           steps: ["旧步骤"], evidence: []),
            forgetEvent(10, op: "expire", ids: ["pr_9"], at: day(4, 0)),
        ])
        let board = try ProceduresBoard.build(projector: projector)
        XCTAssertFalse(board.isEmpty)
        XCTAssertEqual(board.procedures.map(\.id), ["pr_6", "pr_3"],
                       "只取 active，按 updated_seq 降序")

        let first = board.procedures[0]
        XCTAssertEqual(first.name, "修 CI")
        XCTAssertEqual(first.whenToUse, "流水线红了")
        XCTAssertEqual(first.steps, ["看日志", "复现", "修"])
        XCTAssertEqual(first.sourceSeq, 5)
        XCTAssertEqual(first.sourceLabel, "来源 seq 5")
        XCTAssertEqual(first.updatedSeq, 6)

        let second = board.procedures[1]
        XCTAssertEqual(second.sourceSeq, 1, "来源取 evidence 首个")
    }

    func testProceduresDecodeStepsAndEmptyState() throws {
        XCTAssertEqual(ProceduresBoard.decodeSteps("[\"a\",\"b\"]"), ["a", "b"])
        XCTAssertEqual(ProceduresBoard.decodeSteps("[]"), [])
        XCTAssertEqual(ProceduresBoard.decodeSteps(""), [])
        XCTAssertEqual(ProceduresBoard.decodeSteps("不是 JSON 的旧文本"), ["不是 JSON 的旧文本"],
                       "解析失败按原样文本一条")

        let empty = try ProceduresBoard.build(projector: try makeProjector([]))
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(ProceduresBoard.emptyNotice, "还没有提炼出做事程序")
        XCTAssertEqual(ProceduresBoard.heading, "程序记忆")
        XCTAssertEqual(ProceduresBoard.subtitle, "做事的方式 · 改前确认 · 可回滚")
        XCTAssertEqual(ProceduresBoard.footer,
                       "从反复成功的协作里提炼；自然语言改不动的习惯，才叫程序记忆。")
    }

    // MARK: - 投影读 API

    func testProjectorEpisodesAndProceduresActiveSortedAndRebuildStable() throws {
        let events: [LedgerEvent] = [
            factEvent(1, topic: "作息", statement: "你习惯早起", sourceSeq: 10),
            episodeEvent(2, id: "ep_a", day: "2026-12-20", title: "旧事", body: "…",
                         fromSeq: 1, toSeq: 2),
            procedureEvent(3, name: "早间简报流程", whenToUse: "每天早", steps: ["读日历"]),
            procedureEvent(4, name: "修 CI", whenToUse: "流水线红了", steps: ["看日志", "修"]),
            episodeEvent(5, id: "ep_b", day: "2026-12-21", title: "新事", body: "…",
                         fromSeq: 3, toSeq: 4),
            forgetEvent(6, op: "expire", ids: ["ep_a"], at: day(23, 0)),
            forgetEvent(7, op: "delete", ids: ["pr_3"], at: day(23, 5)),
        ]
        let rebuilt = try makeProjector(events)
        let episodes = try rebuilt.episodes()
        XCTAssertEqual(episodes.map(\.id), ["ep_b"])
        let episode = try XCTUnwrap(episodes.first)
        XCTAssertEqual(episode.day, "2026-12-21")
        XCTAssertEqual(episode.title, "新事")
        XCTAssertEqual(episode.body, "…")
        XCTAssertEqual(episode.fromSeq, 3)
        XCTAssertEqual(episode.toSeq, 4)
        XCTAssertEqual(episode.createdSeq, 5)
        XCTAssertEqual(episode.status, "active")

        let procedures = try rebuilt.procedures()
        XCTAssertEqual(procedures.map(\.id), ["pr_4"])
        let procedure = try XCTUnwrap(procedures.first)
        XCTAssertEqual(procedure.name, "修 CI")
        XCTAssertEqual(procedure.whenToUse, "流水线红了")
        XCTAssertEqual(ProceduresBoard.decodeSteps(procedure.stepsText), ["看日志", "修"])
        XCTAssertEqual(procedure.sourceSeq, nil, "无 evidence 时来源为 nil")
        XCTAssertEqual(procedure.status, "active")
        XCTAssertEqual(procedure.updatedSeq, 4)

        // 增量 apply 逐条折 == 整库 rebuild
        let incremental = try Projector(databaseURL: root.appending(path: "db/inc-\(UUID().uuidString).sqlite"))
        for event in events.sorted(by: { $0.seq < $1.seq }) {
            try incremental.apply(event)
        }
        XCTAssertEqual(try incremental.episodes(), episodes)
        XCTAssertEqual(try incremental.procedures(), procedures)
    }

    // MARK: - 原始档案概览

    func testArchiveOverviewCountsLedgerVolumesOnlyAndAbbreviatesHome() throws {
        let home = root.appending(path: "home", directoryHint: .isDirectory)
        let dataRoot = home.appending(path: ".mangoz", directoryHint: .isDirectory)
        let ledger = dataRoot.appending(path: "ledger", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: true)
        try Data("x\n".utf8).write(to: ledger.appending(path: "ledger-0001.jsonl"))
        try Data("x\n".utf8).write(to: ledger.appending(path: "ledger-0002.jsonl"))
        try Data("tick\n".utf8).write(to: ledger.appending(path: "ticks.jsonl"))

        let overview = ArchiveOverview.build(root: dataRoot, lastSeq: 42, homeDirectory: home)
        XCTAssertEqual(overview.volumeCount, 2, "ticks.jsonl 与其它文件不计入卷数")
        XCTAssertEqual(overview.lastSeq, 42)
        XCTAssertEqual(overview.path, "~/.mangoz/ledger")
        XCTAssertEqual(overview.line, "账本 2 卷 · 最后 seq 42 · 路径 ~/.mangoz/ledger")

        let outside = ArchiveOverview.build(root: root, lastSeq: 0, homeDirectory: home)
        XCTAssertEqual(outside.volumeCount, 0, "没有卷的目录为 0")
        XCTAssertEqual(outside.path, root.appending(path: "ledger").path, "不在 home 下的路径原样显示")
    }
}
