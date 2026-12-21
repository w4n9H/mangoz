import XCTest
import MangoZKit
@testable import MangoZCore

/// P5.2：`meta.lookback` 读模型（周记开关 / 朋友抽屉 / 隐藏的人）编解码。
final class LookbackConfigTests: XCTestCase {
    private var root: URL!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-lookback-config-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeProjector() throws -> Projector {
        try Projector(databaseURL: root.appending(path: "db/mangoz.sqlite"))
    }

    func testDefaultValuesAndCanonicalText() {
        let config = LookbackConfig()
        XCTAssertTrue(config.weekly)
        XCTAssertFalse(config.peopleHidden)
        XCTAssertEqual(config.hiddenPeople, [])
        XCTAssertEqual(LookbackConfig.default, config)
        XCTAssertEqual(
            config.canonicalText,
            #"{"hidden_people":[],"people_hidden":false,"weekly":true}"#,
            "canonical 文本按键排序、无多余空白"
        )
        XCTAssertEqual(config.canonicalText, config.canonicalText, "两次输出稳定")
    }

    func testCanonicalTextSortedKeysWithValues() {
        let config = LookbackConfig(weekly: false, peopleHidden: true, hiddenPeople: ["p_1", "p_2"])
        XCTAssertEqual(
            config.canonicalText,
            #"{"hidden_people":["p_1","p_2"],"people_hidden":true,"weekly":false}"#
        )
        XCTAssertEqual(config.canonicalText, try? LedgerCodec.encodePayloadText(config.json))
    }

    func testJSONRoundTripAndLenientMissingFields() {
        let full = LookbackConfig(weekly: false, peopleHidden: true, hiddenPeople: ["p_9"])
        XCTAssertEqual(LookbackConfig(json: full.json), full)

        // 缺字段用默认
        let partial = LookbackConfig(json: .object(["weekly": .bool(false)]))
        XCTAssertEqual(partial, LookbackConfig(weekly: false))
        XCTAssertEqual(LookbackConfig(json: .object([:])), .default)
        XCTAssertEqual(LookbackConfig(json: .object(["hidden_people": .array([.string("p_1")])])),
                       LookbackConfig(hiddenPeople: ["p_1"]))
    }

    func testInvalidTypesReturnNil() {
        XCTAssertNil(LookbackConfig(json: .string("nope")))
        XCTAssertNil(LookbackConfig(json: .array([])))
        XCTAssertNil(LookbackConfig(json: .object(["weekly": .string("yes")])))
        XCTAssertNil(LookbackConfig(json: .object(["people_hidden": .int(1)])))
        XCTAssertNil(LookbackConfig(json: .object(["hidden_people": .string("p_1")])))
        XCTAssertNil(LookbackConfig(json: .object(["hidden_people": .array([.string("p_1"), .int(2)])])))
    }

    func testHiddenPeopleDeduplicatesPreservingOrderAndDropsEmpty() {
        let config = LookbackConfig(hiddenPeople: ["p_2", "p_1", "p_2", "", "p_1", "p_3"])
        XCTAssertEqual(config.hiddenPeople, ["p_2", "p_1", "p_3"])
        let fromJSON = LookbackConfig(json: .object([
            "hidden_people": .array([.string("p_b"), .string("p_a"), .string("p_b"), .string("")]),
        ]))
        XCTAssertEqual(fromJSON?.hiddenPeople, ["p_b", "p_a"])
    }

    func testDecodeMetaTextFallsBackToDefault() {
        XCTAssertEqual(LookbackConfig.decode(metaText: nil), .default)
        XCTAssertEqual(LookbackConfig.decode(metaText: ""), .default)
        XCTAssertEqual(LookbackConfig.decode(metaText: "不是 JSON"), .default)
        XCTAssertEqual(LookbackConfig.decode(metaText: #"{"weekly":"oops"}"#), .default)
        XCTAssertEqual(
            LookbackConfig.decode(metaText: #"{"weekly":false,"people_hidden":true,"hidden_people":["p_3"]}"#),
            LookbackConfig(weekly: false, peopleHidden: true, hiddenPeople: ["p_3"])
        )
    }

    func testLoadDefaultsWhenMetaMissingOrCorrupt() throws {
        let projector = try makeProjector()
        defer { projector.close() }
        XCTAssertEqual(LookbackConfig.load(projector: projector), .default, "全新库缺 meta.lookback → 默认")

        try projector.writeLocked { box in
            try box.run("INSERT OR REPLACE INTO meta(key, value) VALUES('lookback', ?);",
                        [.text("坏数据")])
        }
        XCTAssertEqual(LookbackConfig.load(projector: projector), .default, "非法 meta 文本回落默认")

        try projector.writeLocked { box in
            try box.run("INSERT OR REPLACE INTO meta(key, value) VALUES('lookback', ?);",
                        [.text(#"{"weekly":"oops"}"#)])
        }
        XCTAssertEqual(LookbackConfig.load(projector: projector), .default, "非法字段类型回落默认")
    }

    func testLoadReadsStoredMetaText() throws {
        let projector = try makeProjector()
        defer { projector.close() }
        let stored = LookbackConfig(weekly: false, peopleHidden: true, hiddenPeople: ["p_7", "p_8"])
        try projector.writeLocked { box in
            try box.run("INSERT OR REPLACE INTO meta(key, value) VALUES('lookback', ?);",
                        [.text(stored.canonicalText)])
        }
        XCTAssertEqual(LookbackConfig.load(projector: projector), stored)
    }

    func testSaveWritesOnlyWhenDifferent() async throws {
        let log = EventLog(directory: AppPaths.ledgerDirectory(root: root), maxVolumeBytes: 64 * 1024 * 1024)
        let writer = LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { "t_0001" }))
        let projector = try makeProjector()
        defer { projector.close() }

        let same = try await LookbackConfig.save(.default, via: writer, projector: projector)
        XCTAssertEqual(same.events, [], "同值不写事件")
        XCTAssertFalse(same.refresh)
        let seqAfterSame = await writer.nextSequence
        XCTAssertEqual(seqAfterSame, 1)
        XCTAssertNil(try projector.metaValue("lookback"))

        let target = LookbackConfig(weekly: false, peopleHidden: true, hiddenPeople: ["p_1"])
        let written = try await LookbackConfig.save(target, via: writer, projector: projector)
        XCTAssertTrue(written.refresh)
        XCTAssertEqual(written.events.count, 1)
        XCTAssertEqual(written.events[0].type, .system)
        XCTAssertEqual(SystemPayload(json: written.events[0].payload).key, "lookback")
        XCTAssertEqual(try projector.metaValue("lookback"), target.canonicalText)
        XCTAssertEqual(LookbackConfig.load(projector: projector), target)

        let again = try await LookbackConfig.save(target, via: writer, projector: projector)
        XCTAssertEqual(again.events, [], "再次同值不写")
        let seqAfterRepeat = await writer.nextSequence
        XCTAssertEqual(seqAfterRepeat, 2)
    }
}
