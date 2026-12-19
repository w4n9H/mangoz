import XCTest
import MangoZKit
@testable import MangoZCore

/// 证据分级与 grounding（P2 §8.4 / §11）。
final class GroundingTests: XCTestCase {
    private var root: URL!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-grounding-\(UUID().uuidString)", directoryHint: .isDirectory)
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

    private func system(_ seq: Int64) -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts(0), type: .system, source: .system, payload: SystemPayload(op: "start").json)
    }

    func testGroundingJSONSplitsRecallAndEvidenceSeqs() {
        let hits = [
            TestFixtures.hit(kind: .message, refID: "2", seq: 2, origin: .userSaid, weight: 1.0, evidence: true),
            TestFixtures.hit(kind: .message, refID: "3", seq: 3, origin: .assistantSaid, weight: 0.6, evidence: false),
            TestFixtures.hit(kind: .fact, refID: "f_4", seq: 4, origin: .inference, weight: 0.4, evidence: false),
            TestFixtures.hit(kind: .fact, refID: "f_5", seq: 5, origin: .toolOutput, weight: 1.0, evidence: true),
            TestFixtures.hit(kind: .episode, refID: "ep_6", seq: 6, origin: .episode, weight: 1.0, evidence: false),
        ]
        let json = AgentRuntime.groundingJSON(recalled: hits)
        XCTAssertEqual(json["recall_seqs"], .array([.int(2), .int(3), .int(4), .int(5), .int(6)]))
        XCTAssertEqual(json["evidence_seqs"], .array([.int(2), .int(5)]), "只有 user_said / tool_output 算证据")
        XCTAssertEqual(json["tool_seqs"], .array([]), "没调工具时 tool_seqs 为空数组")
        XCTAssertEqual(
            AgentRuntime.groundingJSON(recalled: []),
            .object([
                "recall_seqs": .array([]),
                "evidence_seqs": .array([]),
                "tool_seqs": .array([]),
            ])
        )
        let withTools = AgentRuntime.groundingJSON(recalled: hits, toolSeqs: [9, 12, 9])
        XCTAssertEqual(withTools["tool_seqs"], .array([.int(9), .int(12)]), "本轮 tool_result seq 去重保序")
        XCTAssertEqual(withTools["recall_seqs"], json["recall_seqs"])
        XCTAssertEqual(withTools["evidence_seqs"], json["evidence_seqs"])
    }

    func testAssistantOwnWordsAreNeverEvidence() async throws {
        let projector = try makeProjector([
            system(1),
            LedgerEvent(seq: 2, ts: ts(1), type: .userMessage, source: .user,
                        payload: UserMessagePayload(text: "我爱拿铁", channel: "s").json),
            LedgerEvent(seq: 3, ts: ts(2), type: .assistantMessage, source: .assistant,
                        payload: AssistantMessagePayload(text: "拿铁好喝", ctxHash: "h").json),
        ])
        let plan = try await RecallPlanner(storage: SQLiteRecallIndex(projector: projector, clock: FixedClock(fixedDate)), clock: FixedClock(fixedDate))
            .plan(query: "拿铁")
        let assistantHit = try XCTUnwrap(plan.first { $0.kind == .message && $0.seq == 3 })
        XCTAssertEqual(assistantHit.weight, 0.6)
        XCTAssertFalse(assistantHit.evidence)
        let grounding = AgentRuntime.groundingJSON(recalled: plan)
        XCTAssertEqual(grounding["evidence_seqs"], .array([.int(2)]), "她自己的话不进 evidence 集")
        XCTAssertTrue((grounding["recall_seqs"]?.arrayValue ?? []).contains(.int(3)))
    }

    func testInferenceFactStaysInferenceUntilAppliedOrCorrected() async throws {
        // 1) 推断写入：origin inference / weight 0.4 / 不可升格
        let events: [LedgerEvent] = [
            system(1),
            LedgerEvent(seq: 2, ts: ts(1), type: .userMessage, source: .user,
                        payload: UserMessagePayload(text: "拿铁", channel: "s").json),
            LedgerEvent(seq: 3, ts: ts(2), type: .correction, source: .user,
                        payload: CorrectionPayload(topic: "饮品", statement: "可能爱喝拿铁", sourceSeq: 1, origin: "inference").json),
            LedgerEvent(seq: 4, ts: ts(3), type: .growth, source: .nightly,
                        payload: GrowthPayload(op: "propose", tool: "user_model.propose", proposalID: "gp_4",
                                               args: .object(["topic": .string("饮品"), "statement": .string("爱喝拿铁")]), evidence: [1]).json),
        ]
        let projector = try makeProjector(events)
        let existing = try projector.readLocked { box in
            try box.rows("SELECT id, origin, status, weight FROM facts ORDER BY id;")
        }
        XCTAssertEqual(existing.count, 1, "growth(propose) 不落 facts")
        XCTAssertEqual(existing[0][1].stringValue, "inference")
        XCTAssertEqual(existing[0][2].stringValue, "active")
        XCTAssertEqual(existing[0][3].doubleValue, 0.4)

        let planner = RecallPlanner(
            storage: SQLiteRecallIndex(projector: projector, clock: FixedClock(fixedDate)),
            clock: FixedClock(fixedDate)
        )
        let before = try await planner.plan(query: "拿铁")
        let inferred = try XCTUnwrap(before.first { $0.kind == .fact })
        XCTAssertEqual(inferred.origin, .inference)
        XCTAssertEqual(inferred.weight, 0.4, accuracy: 0.0001)
        XCTAssertFalse(inferred.evidence)
        let beforeEvidence = AgentRuntime.groundingJSON(recalled: before)["evidence_seqs"]?.arrayValue ?? []
        XCTAssertFalse(beforeEvidence.contains(.int(1)), "推断 fact（seq 1）不进 evidence 集")

        // 2) 你点头 apply → 升格为 user_said 1.0（新 fact f_5）
        let apply = LedgerEvent(seq: 5, ts: ts(4), type: .growth, source: .user,
                                payload: GrowthPayload(op: "apply", tool: "user_model.propose", proposalID: "gp_4",
                                                       args: .object(["topic": .string("饮品"), "statement": .string("爱喝拿铁")]), evidence: [1]).json)
        try projector.apply(apply)
        let after = try await planner.plan(query: "爱喝拿铁")
        let upgraded = try XCTUnwrap(after.first { $0.refID == "f_5" })
        XCTAssertEqual(upgraded.origin, .userSaid)
        XCTAssertEqual(upgraded.weight, 1.0, accuracy: 0.0001)
        XCTAssertTrue(upgraded.evidence)
        let grounding = AgentRuntime.groundingJSON(recalled: after)
        XCTAssertTrue((grounding["evidence_seqs"]?.arrayValue ?? []).contains(.int(1)))
    }

    func testCorrectionSupersedesOldFactAndNewIsEvidenceWhenUserSaid() async throws {
        let projector = try makeProjector([
            system(1),
            LedgerEvent(seq: 2, ts: ts(1), type: .correction, source: .user,
                        payload: CorrectionPayload(topic: "饮品", statement: "可能爱喝拿铁", sourceSeq: 1, origin: "inference").json),
            LedgerEvent(seq: 3, ts: ts(2), type: .correction, source: .user,
                        payload: CorrectionPayload(topic: "饮品", statement: "确实爱喝拿铁", sourceSeq: 1, origin: "user_said").json),
        ])
        let planner = RecallPlanner(
            storage: SQLiteRecallIndex(projector: projector, clock: FixedClock(fixedDate)),
            clock: FixedClock(fixedDate)
        )
        let hits = try await planner.plan(query: "拿铁")
        XCTAssertFalse(hits.contains(where: { $0.refID == "f_2" }), "旧 inference 被 superseded")
        let latest = try XCTUnwrap(hits.first { $0.refID == "f_3" })
        XCTAssertEqual(latest.origin, .userSaid)
        XCTAssertTrue(latest.evidence)
    }

    func testEmptyRecallOmitsSectionAndEmptyProfileUsesNoDataText() throws {
        let projector = try makeProjector([system(1)])
        let profile = try Narrative(projector: projector).profile()
        XCTAssertTrue(profile.contains("（暂无）"))
        XCTAssertFalse(profile.contains("- "), "空画像没有任何条目")

        let assembler = ContextAssembler(persona: try TestFixtures.loadPersona())
        let ctx = assembler.build(
            input: "在吗", channel: "s", history: [], profile: profile, recalled: [],
            now: Date(timeIntervalSince1970: 1_800_000_000), timeZone: TimeZone(secondsFromGMT: 8 * 3600)!
        )
        XCTAssertFalse(ctx.dynamic.contains("【想起的事】"))
        XCTAssertFalse(ctx.dynamic.contains("【摘要】"))
        XCTAssertEqual(ctx.blocks.first(where: { $0.name == "recall" })?.tokens, 0)
        XCTAssertTrue(ctx.system.contains("# 当前画像"))
    }
}
