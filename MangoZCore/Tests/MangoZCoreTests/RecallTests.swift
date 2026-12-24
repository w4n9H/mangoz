import XCTest
import MangoZKit
@testable import MangoZCore

final class RecallTests: XCTestCase {
    private var root: URL!
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let nowDate: Date = {
        var c = DateComponents()
        c.calendar = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        c.year = 2026; c.month = 12; c.day = 18; c.hour = 12; c.minute = 0
        return c.date!
    }()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-recall-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func ts(_ minute: Int, second: Int = 0) -> String {
        String(format: "2026-12-18T09:%02d:%02d.000+08:00", minute, second)
    }

    private func event(_ seq: Int64, _ type: EventType, _ source: EventSource, _ payload: JSONValue, ts: String? = nil) -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts ?? self.ts(Int(seq)), turn: nil, type: type, source: source, payload: payload)
    }

    @discardableResult
    private func makeProjector(_ events: [LedgerEvent]) throws -> Projector {
        let url = root.appending(path: "db/\(UUID().uuidString).sqlite")
        let projector = try Projector(databaseURL: url)
        try projector.rebuild(from: events, clock: FixedClock(nowDate))
        return projector
    }

    private func planner(_ projector: Projector) -> RecallPlanner {
        RecallPlanner(storage: SQLiteRecallIndex(projector: projector, clock: FixedClock(nowDate)), clock: FixedClock(nowDate))
    }

    private func user(_ seq: Int64, _ text: String, minute: Int? = nil) -> LedgerEvent {
        var ts: String?
        if let minute { ts = self.ts(minute) }
        return event(seq, .userMessage, .user, UserMessagePayload(text: text, channel: "s").json, ts: ts)
    }

    private func assistant(_ seq: Int64, _ text: String, minute: Int? = nil) -> LedgerEvent {
        var ts: String?
        if let minute { ts = self.ts(minute) }
        return event(seq, .assistantMessage, .assistant, AssistantMessagePayload(text: text, ctxHash: "h").json, ts: ts)
    }

    private func correction(_ seq: Int64, statement: String, sourceSeq: Int64 = 1, origin: String? = nil, about: String? = nil, targetID: String? = nil, minute: Int? = nil) -> LedgerEvent {
        var ts: String?
        if let minute { ts = self.ts(minute) }
        return event(seq, .correction, .user, CorrectionPayload(
            targetID: targetID, about: about, topic: "杂项", statement: statement,
            sourceSeq: sourceSeq, origin: origin
        ).json, ts: ts)
    }

    // MARK: - 基础命中

    func testTwoCharBigramHitsUserMessageWithSeq() async throws {
        let projector = try makeProjector([
            event(1, .system, .system, SystemPayload(op: "start").json),
            user(2, "我爱拿铁"),
        ])
        let hits = try await planner(projector).plan(query: "拿铁")
        XCTAssertEqual(hits.map(\.refID), ["2"])
        let hit = try XCTUnwrap(hits.first)
        XCTAssertEqual(hit.kind, .message)
        XCTAssertEqual(hit.seq, 2)
        XCTAssertEqual(hit.quote, "我爱拿铁")
        XCTAssertEqual(hit.origin, .userSaid)
        XCTAssertEqual(hit.weight, 1.0)
        XCTAssertTrue(hit.evidence)
    }

    func testAssistantMessageSearchableButNotEvidenceAndLowerWeight() async throws {
        let projector = try makeProjector([
            event(1, .system, .system, SystemPayload(op: "start").json),
            user(2, "我爱拿铁"),
            assistant(3, "拿铁不错"),
        ])
        let hits = try await planner(projector).plan(query: "拿铁")
        XCTAssertEqual(hits.count, 2)
        let userHit = try XCTUnwrap(hits.first(where: { $0.kind == .message && $0.seq == 2 }))
        let aiHit = try XCTUnwrap(hits.first(where: { $0.kind == .message && $0.seq == 3 }))
        XCTAssertEqual(userHit.origin, .userSaid)
        XCTAssertTrue(userHit.evidence)
        XCTAssertEqual(aiHit.origin, .assistantSaid)
        XCTAssertEqual(aiHit.weight, 0.6)
        XCTAssertFalse(aiHit.evidence)
        XCTAssertEqual(hits.first?.seq, 2, "自己的话权重低，排在你说的之后")
    }

    func testInferenceWeight04KeepsOriginAndRanksBehindUserSaid() async throws {
        let projector = try makeProjector([
            event(1, .system, .system, SystemPayload(op: "start").json),
            event(2, .correction, .user, CorrectionPayload(topic: "甲", statement: "爱喝拿铁", sourceSeq: 1, origin: "user_said").json),
            event(3, .correction, .user, CorrectionPayload(topic: "乙", statement: "可能爱喝拿铁", sourceSeq: 1, origin: "inference").json),
        ])
        let hits = try await planner(projector).plan(query: "拿铁")
        let inferred = try XCTUnwrap(hits.first(where: { $0.refID == "f_3" }))
        let said = try XCTUnwrap(hits.first(where: { $0.refID == "f_2" }))
        XCTAssertEqual(inferred.origin, .inference)
        XCTAssertEqual(inferred.weight, 0.4, accuracy: 0.0001)
        XCTAssertFalse(inferred.evidence)
        XCTAssertEqual(said.origin, .userSaid)
        XCTAssertEqual(said.weight, 1.0, accuracy: 0.0001)
        XCTAssertTrue(said.evidence)
        let inferredIndex = try XCTUnwrap(hits.firstIndex(where: { $0.refID == "f_3" }))
        let saidIndex = try XCTUnwrap(hits.firstIndex(where: { $0.refID == "f_2" }))
        XCTAssertLessThan(saidIndex, inferredIndex)
    }

    func testStatusFilterExcludesExpiredDeletedSupersededRows() async throws {
        let projector = try makeProjector([
            event(1, .system, .system, SystemPayload(op: "start").json),
            correction(2, statement: "拿铁一", origin: "user_said"),
            correction(3, statement: "拿铁二", origin: "user_said"),
            event(4, .forget, .user, ForgetPayload(op: "expire", ids: ["f_2"]).json),
            correction(5, statement: "拿铁三", origin: "user_said"),
            event(6, .forget, .user, ForgetPayload(op: "delete", ids: ["f_3"]).json),
            correction(7, statement: "拿铁四", origin: "user_said"),
            event(8, .correction, .user, CorrectionPayload(targetID: "f_5", statement: "拿铁五", sourceSeq: 1, origin: "user_said").json),
        ])
        let hits = try await planner(projector).plan(query: "拿铁")
        let ids = Set(hits.map(\.refID))
        XCTAssertFalse(ids.contains("f_2"), "expired 不返回")
        XCTAssertFalse(ids.contains("f_3"), "deleted 不返回")
        XCTAssertFalse(ids.contains("f_5"), "superseded 不返回")
        XCTAssertTrue(ids.contains("f_7"))
        XCTAssertTrue(ids.contains("f_8"), "新的 correction fact 是 active")
    }

    func testOrphanFTSRowsAreDropped() async throws {
        let projector = try makeProjector([event(1, .system, .system, SystemPayload(op: "start").json)])
        let index = SQLiteRecallIndex(projector: projector, clock: FixedClock(nowDate))
        // FTS 行在、messages 行不在
        try index.index(kind: .message, refID: "2", seq: 2, ts: ts(0), toks: Bigram.index("拿铁"))
        // FTS 行在、facts 行不在
        try index.index(kind: .fact, refID: "f_99", seq: 1, ts: ts(0), toks: Bigram.index("拿铁"))
        let hits = try await planner(projector).plan(query: "拿铁")
        XCTAssertTrue(hits.isEmpty, "孤儿 FTS 行绝不返回")
    }

    func testSeqMissingFromLedgerIsDropped() async throws {
        // fact 存在但 source_seq 不在账本（99）
        let projector = try makeProjector([
            event(1, .system, .system, SystemPayload(op: "start").json),
            event(2, .correction, .user, CorrectionPayload(statement: "拿铁拿铁", sourceSeq: 99, origin: "user_said").json),
        ])
        let hits = try await planner(projector).plan(query: "拿铁")
        XCTAssertTrue(hits.isEmpty, "seq 在账本查不到 → 丢")
    }

    // MARK: - 过滤 / 排序 / 截断

    func testKindsPersonSinceUntilLimitFilters() async throws {
        let events: [LedgerEvent] = [
            event(1, .system, .system, SystemPayload(op: "start").json, ts: ts(0)),
            user(2, "我爱拿铁", minute: 0),
            assistant(3, "拿铁不错", minute: 1),
            event(4, .correction, .user, CorrectionPayload(about: "p_ali", topic: "饮品", statement: "阿哲爱喝拿铁", sourceSeq: 2, origin: "user_said").json, ts: ts(2)),
            event(5, .episode, .nightly, EpisodePayload(id: "ep_5", day: "2026-12-18", title: "聊拿铁", body: "聊到拿铁", fromSeq: 2, toSeq: 3).json, ts: ts(3)),
            event(6, .growth, .nightly, GrowthPayload(op: "propose", tool: "procedural_learn", proposalID: "gp_6", args: .object(["name": .string("冲拿铁"), "when_to_use": .string("想喝拿铁时")]), evidence: [2]).json, ts: ts(4)),
            event(7, .growth, .nightly, GrowthPayload(op: "apply", tool: "procedural_learn", proposalID: "gp_6", args: .object(["name": .string("冲拿铁"), "when_to_use": .string("想喝拿铁时")]), evidence: [2]).json, ts: ts(4)),
        ]
        let projector = try makeProjector(events)
        let p = planner(projector)

        let all = try await p.plan(query: "拿铁")
        XCTAssertEqual(Set(all.map(\.kind)), [.message, .personFact, .episode, .procedure])

        let factsOnly = try await p.plan(query: "拿铁", kinds: [.fact])
        XCTAssertTrue(factsOnly.isEmpty, "关于阿哲的是 person_fact 不是 fact")
        let personFacts = try await p.plan(query: "拿铁", kinds: [.personFact])
        XCTAssertEqual(personFacts.map(\.refID), ["f_4"])
        let withPerson = try await p.plan(query: "拿铁", kinds: [.personFact], person: "p_ali")
        XCTAssertEqual(withPerson.map(\.refID), ["f_4"])
        let otherPerson = try await p.plan(query: "拿铁", kinds: [.personFact], person: "p_other")
        XCTAssertTrue(otherPerson.isEmpty)
        let episodesOnly = try await p.plan(query: "拿铁", kinds: [.episode])
        XCTAssertEqual(episodesOnly.map(\.refID), ["ep_5"])
        XCTAssertFalse(try XCTUnwrap(episodesOnly.first).evidence)
        let proceduresOnly = try await p.plan(query: "拿铁", kinds: [.procedure])
        let procedure = try XCTUnwrap(proceduresOnly.first)
        XCTAssertEqual(procedure.refID, "pr_7")
        XCTAssertEqual(procedure.seq, 2)
        XCTAssertEqual(procedure.origin, .procedure)
        XCTAssertEqual(procedure.quote, "冲拿铁：想喝拿铁时")

        let since = try await p.plan(
            query: "拿铁", since: "2026-12-18T09:02:00.000+08:00"
        )
        XCTAssertTrue(since.allSatisfy { Timestamp.parse($0.ts)! >= Timestamp.parse("2026-12-18T09:02:00.000+08:00")! })
        XCTAssertFalse(since.contains(where: { $0.kind == .message && $0.seq == 2 }))
        XCTAssertTrue(since.contains(where: { $0.refID == "f_4" }))

        let until = try await p.plan(
            query: "拿铁", until: "2026-12-18T09:02:00.000+08:00"
        )
        XCTAssertTrue(until.contains(where: { $0.kind == .message && $0.seq == 2 }))
        XCTAssertTrue(until.contains(where: { $0.refID == "f_4" }))
        XCTAssertFalse(until.contains(where: { $0.refID == "ep_5" }))

        let limited = try await p.plan(query: "拿铁", limit: 2)
        XCTAssertEqual(limited.count, 2)
    }

    func testQuoteTruncatedAt240Characters() async throws {
        let long = "拿铁" + String(repeating: "啊", count: 300)
        let projector = try makeProjector([
            event(1, .system, .system, SystemPayload(op: "start").json),
            user(2, long),
        ])
        let hits = try await planner(projector).plan(query: "拿铁")
        let hit = try XCTUnwrap(hits.first)
        XCTAssertEqual(hit.quote.count, 240)
        XCTAssertTrue(hit.quote.hasSuffix("…"))
        XCTAssertEqual(hit.quote, String(long.prefix(239)) + "…")
    }

    func testDemotedFactWeight03DropsBehind() async throws {
        let projector = try makeProjector([
            event(1, .system, .system, SystemPayload(op: "start").json, ts: ts(0)),
            event(2, .correction, .user, CorrectionPayload(topic: "甲", statement: "拿铁一", sourceSeq: 1, origin: "user_said").json, ts: ts(1)),
            event(3, .correction, .user, CorrectionPayload(topic: "乙", statement: "拿铁二", sourceSeq: 1, origin: "user_said").json, ts: ts(2)),
            event(4, .forget, .user, ForgetPayload(op: "demote", ids: ["f_3"]).json, ts: ts(3)),
        ])
        let hits = try await planner(projector).plan(query: "拿铁")
        let first = try XCTUnwrap(hits.first(where: { $0.refID == "f_2" }))
        let second = try XCTUnwrap(hits.first(where: { $0.refID == "f_3" }))
        XCTAssertEqual(first.weight, 1.0, accuracy: 0.0001)
        XCTAssertEqual(second.weight, 0.3, accuracy: 0.0001)
        let firstIndex = try XCTUnwrap(hits.firstIndex(where: { $0.refID == "f_2" }))
        let secondIndex = try XCTUnwrap(hits.firstIndex(where: { $0.refID == "f_3" }))
        XCTAssertLessThan(firstIndex, secondIndex, "降权 0.3 掉到后面")
    }

    func testEmptyQueryReturnsEmpty() async throws {
        let projector = try makeProjector([
            event(1, .system, .system, SystemPayload(op: "start").json),
            user(2, "拿铁"),
        ])
        let p = planner(projector)
        let blank = try await p.plan(query: "   ")
        let empty = try await p.plan(query: "")
        XCTAssertEqual(blank, [])
        XCTAssertEqual(empty, [])
    }

    func testSQLiteRecallIndexConformsToProtocol() async throws {
        let projector = try makeProjector([
            event(1, .system, .system, SystemPayload(op: "start").json),
            user(2, "拿铁"),
        ])
        let index: any RecallIndex = SQLiteRecallIndex(projector: projector, clock: FixedClock(nowDate))
        let hits = try await index.plan(RecallQuery(query: "拿铁"))
        XCTAssertEqual(hits.map(\.seq), [2])
    }
}
