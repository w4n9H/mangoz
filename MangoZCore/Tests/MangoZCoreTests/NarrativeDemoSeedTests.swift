import XCTest
import MangoZKit
@testable import MangoZCore

/// P5.8 手测数据注入（`NarrativeDemoSeed`）：把示例 用户模型 / 朋友 / 承诺 / 程序 / 情景
/// 写进账本（真实事件 + 投影），幂等；只由 DEBUG 启动开关触发。
final class NarrativeDemoSeedTests: XCTestCase {
    private var root: URL!
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-demo-seed-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeWriterAndProjector() throws -> (LedgerWriter, Projector) {
        let log = EventLog(directory: root.appending(path: "ledger", directoryHint: .isDirectory))
        let clock = FixedClock(Date(timeIntervalSince1970: 1_800_000_000))
        let writer = LedgerWriter(log: log, clock: clock)
        let projector = try Projector(databaseURL: root.appending(path: "db/test.sqlite"))
        try projector.rebuild(from: [], clock: clock)
        return (writer, projector)
    }

    func testSeedPopulatesAllNarrativePagesAndIsIdempotent() async throws {
        let (writer, projector) = try makeWriterAndProjector()
        let now = Timestamp.parse("2026-12-21T13:10:00.000+08:00")!

        let first = try await NarrativeDemoSeed.seed(
            writer: writer, projector: projector, now: now, timeZone: tz
        )
        XCTAssertTrue(first, "首次注入应写入")
        let second = try await NarrativeDemoSeed.seed(
            writer: writer, projector: projector, now: now, timeZone: tz
        )
        XCTAssertFalse(second, "已注入过 → 幂等跳过")

        let model = try UserModelBoard.build(projector: projector, timeZone: tz)
        XCTAssertEqual(model.facts.count, 5, "幂等：重复调用不追加")
        XCTAssertEqual(Set(model.facts.map(\.validityLabel)), ["长期有效", "持续观察", "已降权"])
        XCTAssertTrue(model.facts.contains {
            $0.statement.contains("六点半起床") && $0.validityLabel == "长期有效" && $0.confidence == "高"
        })
        XCTAssertTrue(model.facts.contains {
            $0.origin == "tool_output" && $0.validityLabel == "持续观察" && $0.confidence == "高"
        })
        XCTAssertTrue(model.facts.contains {
            $0.isInference && $0.validityLabel == "已降权" && $0.confidence == "低"
        })
        XCTAssertTrue(model.facts.contains {
            $0.origin == "user_said" && $0.isDemoted && $0.validityLabel == "已降权"
        })

        let people = try PeopleBoard.build(projector: projector, config: .default, timeZone: tz)
        XCTAssertEqual(people.people.map(\.name), ["阿哲", "小满"])
        XCTAssertEqual(people.people[0].rel, "朋友")
        XCTAssertEqual(people.people[0].timeline.count, 3)
        XCTAssertTrue(people.people[0].timeline.contains { $0.statement.contains("改简历") })
        XCTAssertTrue(people.people[0].timeline.contains { $0.statement.contains("九点后") })
        XCTAssertTrue(people.people[1].isPrivate)
        XCTAssertEqual(people.people[1].privacyLabel, "私密")

        let commitments = try CommitmentBoard.build(projector: projector, now: now, timeZone: tz)
        XCTAssertEqual(commitments.open.count, 2)
        XCTAssertEqual(commitments.done.count, 1)
        XCTAssertEqual(commitments.dropped.count, 1)
        XCTAssertTrue(commitments.open.contains { $0.isOverdue }, "有一条逾期示例")
        XCTAssertTrue(commitments.open.contains {
            $0.title.contains("复审报告") && $0.dueLabel != nil && !$0.isOverdue
        })
        XCTAssertEqual(commitments.dropped.first?.note, "最近太忙，先缓缓")

        let procedures = try ProceduresBoard.build(projector: projector)
        XCTAssertEqual(procedures.procedures.count, 2)
        XCTAssertEqual(procedures.procedures.first?.name, NarrativeDemoSeed.marker)
        XCTAssertEqual(procedures.procedures.first?.steps.count, 3)
        XCTAssertNotNil(procedures.procedures.first?.sourceLabel)

        let episodes = try EpisodesBoard.build(projector: projector)
        XCTAssertEqual(episodes.episodes.count, 2)
        XCTAssertEqual(episodes.episodes[0].dayLabel, "12-21")
        XCTAssertEqual(episodes.episodes[1].dayLabel, "12-20")
        XCTAssertTrue(episodes.episodes[0].title.contains("周一"))
        XCTAssertTrue(episodes.episodes[0].seqLabel.hasPrefix("src seq "))
    }
}
