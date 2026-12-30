import XCTest
@testable import MangoZCore

/// P6.1：统一证据门 / 提案校验 / 冻结门 / 自动修订周预算 / ISO 周（纯函数层）。
final class GrowthGateTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    private func event(
        _ seq: Int64, _ ts: String = "2026-12-21T10:00:00.000+08:00",
        _ type: EventType, payload: JSONValue = .object([:])
    ) -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts, type: type, source: .user, payload: payload)
    }

    private let baseEvents: [LedgerEvent] = {
        let ts = "2026-12-21T10:00:00.000+08:00"
        return [
            LedgerEvent(seq: 12, ts: ts, type: .userMessage, source: .user, payload: .object([:])),
            LedgerEvent(seq: 13, ts: ts, type: .toolResult, source: .tool, payload: .object([:])),
            LedgerEvent(seq: 14, ts: ts, type: .correction, source: .user, payload: .object([:])),
            LedgerEvent(seq: 15, ts: ts, type: .approval, source: .tool, payload: .object([:])),
            LedgerEvent(seq: 16, ts: ts, type: .prospect, source: .assistant, payload: .object([:])),
            LedgerEvent(seq: 17, ts: ts, type: .wake, source: .timer, payload: .object([:])),
            LedgerEvent(seq: 18, ts: ts, type: .forget, source: .user, payload: .object([:])),
            LedgerEvent(seq: 19, ts: ts, type: .userMessage, source: .user, payload: .object([:])),
            // 不可用：她自己的话 / 工具调用 / 派生 / 管理
            LedgerEvent(seq: 21, ts: ts, type: .assistantMessage, source: .assistant, payload: .object([:])),
            LedgerEvent(seq: 22, ts: ts, type: .toolCall, source: .assistant, payload: .object([:])),
            LedgerEvent(seq: 23, ts: ts, type: .growth, source: .assistant, payload: .object([:])),
            LedgerEvent(seq: 24, ts: ts, type: .episode, source: .nightly, payload: .object([:])),
            LedgerEvent(seq: 25, ts: ts, type: .nightly, source: .nightly, payload: .object([:])),
            LedgerEvent(seq: 26, ts: ts, type: .decision, source: .timer, payload: .object([:])),
            LedgerEvent(seq: 27, ts: ts, type: .contextSnapshot, source: .assistant, payload: .object([:])),
            LedgerEvent(seq: 28, ts: ts, type: .system, source: .system, payload: .object([:])),
        ]
    }()

    private func growthEvent(_ seq: Int64, _ ts: String, op: String, tool: String = "") -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts, type: .growth, source: .assistant,
            payload: GrowthPayload(op: op, tool: tool).json
        )
    }

    private func styleArgs(conf: String? = nil, trait: String = "回复简短", note: String = "默认一两句") -> JSONValue {
        var object: [String: JSONValue] = ["trait": .string(trait), "note": .string(note)]
        if let conf { object["conf"] = .string(conf) }
        return .object(object)
    }

    // MARK: - 1. 证据门

    func testEvidenceEmptyAndOrphan() {
        XCTAssertEqual(GrowthGate.validateEvidence([], events: baseEvents), .noEvidence)
        XCTAssertEqual(GrowthGate.validateEvidence([999], events: baseEvents), .evidenceNotFound(999))
        XCTAssertEqual(GrowthGate.validateEvidence([12, 999], events: baseEvents), .evidenceNotFound(999))
    }

    func testEvidenceAllowedSourceTypes() {
        for seq: Int64 in [12, 13, 14, 15, 16, 17, 18, 19] {
            XCTAssertNil(GrowthGate.validateEvidence([seq], events: baseEvents), "seq \(seq) 应可作为证据")
        }
        XCTAssertNil(GrowthGate.validateEvidence([12, 13, 14], events: baseEvents))
    }

    func testEvidenceRejectsOwnWordsAndDerivedEvents() {
        // assistant_message / tool_call / growth / episode / nightly / decision / context_snapshot / system
        for seq: Int64 in [21, 22, 23, 24, 25, 26, 27, 28] {
            XCTAssertEqual(
                GrowthGate.validateEvidence([seq], events: baseEvents), .evidenceIsOwnWords(seq),
                "seq \(seq) 不应可作为证据"
            )
        }
        // 先命中合法、再到非法 → 报非法那条
        XCTAssertEqual(GrowthGate.validateEvidence([12, 21], events: baseEvents), .evidenceIsOwnWords(21))
    }

    // MARK: - 2. 提案校验：style_note conf

    func testStyleNoteObservedNeedsTwoDistinctUserMessages() {
        // 默认 conf = observed：只有 1 条 user_message → 拒
        XCTAssertNotNil(GrowthGate.validateProposal(
            tool: "style_note", args: styleArgs(), evidence: [12], events: baseEvents
        ))
        if case .invalidArgs(let message)? = GrowthGate.validateProposal(
            tool: "style_note", args: styleArgs(), evidence: [12], events: baseEvents
        ) {
            XCTAssertTrue(message.contains("单次对话不生效"), "实际：\(message)")
        } else {
            XCTFail("应为 invalidArgs")
        }
        // 1 条 user_message + 1 条别的合法证据（非 user_message）仍不算「两次」
        XCTAssertNotNil(GrowthGate.validateProposal(
            tool: "style_note", args: styleArgs(), evidence: [12, 13], events: baseEvents
        ))
        // 2 条不同 user_message → 过
        XCTAssertNil(GrowthGate.validateProposal(
            tool: "style_note", args: styleArgs(), evidence: [12, 19], events: baseEvents
        ))
        // 同一 seq 重复两次不算两条
        XCTAssertNotNil(GrowthGate.validateProposal(
            tool: "style_note", args: styleArgs(), evidence: [12, 12], events: baseEvents
        ))
    }

    func testStyleNoteExplicitNeedsOnlyOneEvidence() {
        XCTAssertNil(GrowthGate.validateProposal(
            tool: "style_note", args: styleArgs(conf: "explicit"), evidence: [12], events: baseEvents
        ))
        // 非法 conf 值
        XCTAssertNotNil(GrowthGate.validateProposal(
            tool: "style_note", args: styleArgs(conf: "auto"), evidence: [12, 19], events: baseEvents
        ))
        // 写死的辅助读取
        XCTAssertEqual(GrowthGate.styleConf(args: styleArgs()), "observed")
        XCTAssertEqual(GrowthGate.styleConf(args: styleArgs(conf: "explicit")), "explicit")
        XCTAssertNil(GrowthGate.styleConf(args: styleArgs(conf: "auto")))
    }

    // MARK: - 3. 提案校验：user_model_propose origin / 工具与参数

    func testUserModelOriginParsing() {
        let args: (JSONValue?) -> JSONValue = { origin in
            var object: [String: JSONValue] = ["topic": .string("习惯"), "statement": .string("喜欢短回复")]
            if let origin { object["origin"] = origin }
            return .object(object)
        }
        XCTAssertNil(GrowthGate.validateProposal(tool: "user_model_propose", args: args(nil), evidence: [12], events: baseEvents))
        XCTAssertNil(GrowthGate.validateProposal(tool: "user_model_propose", args: args(.string("user_said")), evidence: [12], events: baseEvents))
        XCTAssertNil(GrowthGate.validateProposal(tool: "user_model_propose", args: args(.string("inference")), evidence: [12], events: baseEvents))
        XCTAssertNotNil(GrowthGate.validateProposal(tool: "user_model_propose", args: args(.string("guess")), evidence: [12], events: baseEvents))
        XCTAssertNotNil(GrowthGate.validateProposal(tool: "user_model_propose", args: args(.int(1)), evidence: [12], events: baseEvents))
        XCTAssertEqual(GrowthGate.userModelOrigin(args: args(nil)), "user_said")
        XCTAssertEqual(GrowthGate.userModelOrigin(args: args(.string("inference"))), "inference")
        XCTAssertNil(GrowthGate.userModelOrigin(args: args(.string("guess"))))
    }

    func testValidateProposalToolArgsAndEvidence() {
        let args = styleArgs(conf: "explicit")
        // 不是可提案的修订工具
        XCTAssertNotNil(GrowthGate.validateProposal(tool: "growth_freeze", args: .object(["frozen": .bool(true)]), evidence: [12], events: baseEvents))
        XCTAssertNotNil(GrowthGate.validateProposal(tool: "unknown.tool", args: args, evidence: [12], events: baseEvents))
        XCTAssertNotNil(GrowthGate.validateProposal(tool: "approve", args: args, evidence: [12], events: baseEvents))
        // args 非空对象
        XCTAssertNotNil(GrowthGate.validateProposal(tool: "style_note", args: .object([:]), evidence: [12], events: baseEvents))
        XCTAssertNotNil(GrowthGate.validateProposal(tool: "style_note", args: .string("bad"), evidence: [12], events: baseEvents))
        // 证据门先于工具差异
        XCTAssertEqual(GrowthGate.validateProposal(tool: "prospective_add", args: .object(["title": .string("x")]), evidence: [], events: baseEvents), .noEvidence)
        XCTAssertEqual(GrowthGate.validateProposal(tool: "relationship_propose", args: .object(["name": .string("x")]), evidence: [999], events: baseEvents), .evidenceNotFound(999))
        XCTAssertEqual(GrowthGate.validateProposal(tool: "procedural_learn", args: .object(["name": .string("x")]), evidence: [21], events: baseEvents), .evidenceIsOwnWords(21))
        // 无 conf / origin 特判的工具：合法证据即过
        XCTAssertNil(GrowthGate.validateProposal(tool: "procedural_learn", args: .object(["name": .string("x")]), evidence: [12], events: baseEvents))
        XCTAssertNil(GrowthGate.validateProposal(tool: "prospective_add", args: .object(["title": .string("x")]), evidence: [12], events: baseEvents))
        XCTAssertNil(GrowthGate.validateProposal(tool: "relationship_propose", args: .object(["name": .string("x")]), evidence: [12], events: baseEvents))
        XCTAssertEqual(GrowthGate.proposalToolNames.count, 7)
        XCTAssertFalse(GrowthGate.proposalToolNames.contains("growth_freeze"))
        XCTAssertEqual(GrowthGate.revisionToolNames.count, 7)
        // memory_merge：ids 1–20 条互不重复 + 非空 topic / statement
        let mergeBase: JSONValue = .object([
            "ids": .array([.string("f_1"), .string("f_2")]),
            "topic": .string("作息"), "statement": .string("合并后的说法"),
        ])
        XCTAssertNil(GrowthGate.validateProposal(tool: "memory_merge", args: mergeBase, evidence: [12], events: baseEvents))
        XCTAssertNil(GrowthGate.validateProposal(tool: "memory_merge", args: .object([
            "ids": .array([.string("f_1")]), "topic": .string("作息"), "statement": .string("改写"),
        ]), evidence: [12], events: baseEvents))
        XCTAssertNotNil(GrowthGate.validateProposal(tool: "memory_merge", args: .object([
            "ids": .array([]), "topic": .string("作息"), "statement": .string("x"),
        ]), evidence: [12], events: baseEvents))
        XCTAssertNotNil(GrowthGate.validateProposal(tool: "memory_merge", args: .object([
            "ids": .array([.string("f_1"), .string("f_1")]), "topic": .string("作息"), "statement": .string("x"),
        ]), evidence: [12], events: baseEvents))
        XCTAssertNotNil(GrowthGate.validateProposal(tool: "memory_merge", args: .object([
            "ids": .array([.string("f_1"), .string("f_2")]), "topic": .string("  "), "statement": .string("x"),
        ]), evidence: [12], events: baseEvents))
        XCTAssertNotNil(GrowthGate.validateProposal(tool: "memory_merge", args: .object([
            "ids": .array([.string("f_1"), .string("f_2")]), "topic": .string("作息"), "statement": .string(""),
        ]), evidence: [12], events: baseEvents))
    }

    // MARK: - 4. 冻结门

    func testFreezeGateBlocksAllSixRevisionTools() {
        let thawed = [event(1, "2026-12-21T09:00:00.000+08:00", .system)]
        XCTAssertNil(GrowthGate.freezeError(events: thawed, tool: "style_note", args: styleArgs(conf: "explicit")))

        let frozen = thawed + [
            growthEvent(2, "2026-12-21T09:10:00.000+08:00", op: "freeze", tool: "growth_freeze"),
        ]
        for tool in ["style_note", "procedural_learn", "question_ask", "prospective_add", "relationship_propose", "user_model_propose", "memory_merge"] {
            XCTAssertEqual(GrowthGate.freezeError(events: frozen, tool: tool, args: .object([:])), .frozen, tool)
        }
        // 解冻后恢复
        let unfrozen = frozen + [
            growthEvent(3, "2026-12-21T09:20:00.000+08:00", op: "unfreeze", tool: "growth_freeze"),
        ]
        XCTAssertNil(GrowthGate.freezeError(events: unfrozen, tool: "style_note", args: styleArgs(conf: "explicit")))
        // 多个 freeze/unfreeze 以 seq 最大者为准（乱序输入）
        XCTAssertNil(GrowthGate.freezeError(events: unfrozen.reversed(), tool: "style_note", args: styleArgs(conf: "explicit")))
    }

    // MARK: - 5. 自动修订周预算

    func testAutoRevisionWeeklyBudgetCountsStyleAndProcedureApplyOnly() {
        let monday = "2026-12-21T10:00:00.000+08:00"
        let tuesday = "2026-12-22T10:00:00.000+08:00"
        let wednesday = "2026-12-23T10:00:00.000+08:00"
        let now = date("2026-12-24T12:00:00.000+08:00") // 同周周四

        let events = [
            growthEvent(1, monday, op: "apply", tool: "style_note"),
            growthEvent(2, tuesday, op: "apply", tool: "procedural_learn"),
            // 不计：非 apply / 非自动修订 / 别的工具
            growthEvent(3, tuesday, op: "propose", tool: "style_note"),
            growthEvent(4, tuesday, op: "reject", tool: "style_note"),
            growthEvent(5, tuesday, op: "apply", tool: "user_model_propose"),
            growthEvent(6, tuesday, op: "apply", tool: "relationship_propose"),
            growthEvent(7, tuesday, op: "freeze", tool: "growth_freeze"),
        ]
        XCTAssertEqual(GrowthGate.autoRevisionUsedThisWeek(events: events, now: now, timeZone: tz), 2)
        XCTAssertFalse(GrowthGate.autoRevisionOverBudget(events: events, now: now, timeZone: tz))

        let third = events + [growthEvent(8, wednesday, op: "apply", tool: "procedural_learn")]
        XCTAssertEqual(GrowthGate.autoRevisionUsedThisWeek(events: third, now: now, timeZone: tz), 3)
        XCTAssertTrue(GrowthGate.autoRevisionOverBudget(events: third, now: now, timeZone: tz))

        // 跨周一 00:00 重置（下一周周日 23:59 仍计入下一周；本周日为上一周）
        let boundary = [
            growthEvent(10, "2026-12-27T23:59:59.000+08:00", op: "apply", tool: "style_note"),
            growthEvent(11, "2026-12-28T00:00:00.000+08:00", op: "apply", tool: "style_note"),
            growthEvent(12, "2026-12-28T09:00:00.000+08:00", op: "apply", tool: "procedural_learn"),
            growthEvent(13, "2026-12-28T09:30:00.000+08:00", op: "apply", tool: "style_note"),
            growthEvent(14, "2026-12-20T23:59:00.000+08:00", op: "apply", tool: "style_note"),
        ]
        XCTAssertEqual(GrowthGate.autoRevisionUsedThisWeek(events: boundary, now: now, timeZone: tz), 1)
        let nextWeek = date("2026-12-31T12:00:00.000+08:00")
        XCTAssertEqual(GrowthGate.autoRevisionUsedThisWeek(events: boundary, now: nextWeek, timeZone: tz), 3)
        XCTAssertTrue(GrowthGate.autoRevisionOverBudget(events: boundary, now: nextWeek, timeZone: tz))
        // 无法解析 ts 的 growth 行忽略
        let bad = [
            LedgerEvent(seq: 20, ts: "nope", type: .growth, source: .assistant,
                        payload: GrowthPayload(op: "apply", tool: "style_note").json),
        ]
        XCTAssertEqual(GrowthGate.autoRevisionUsedThisWeek(events: bad, now: now, timeZone: tz), 0)
    }

    func testProposalIDRule() {
        XCTAssertEqual(GrowthGate.proposalID(callSeq: 42), "gp_42")
        XCTAssertEqual(GrowthGate.proposalID(callSeq: 7), "gp_7")
        XCTAssertEqual(GrowthGate.autoRevisionWeeklyLimit, 3)
    }

    // MARK: - 6. ISO 周

    func testISOWeekKeyAndWindow() {
        let monday = date("2026-12-21T00:00:00.000+08:00")
        let sundayEnd = date("2026-12-27T23:59:59.000+08:00")
        let nextMonday = date("2026-12-28T00:00:00.000+08:00")

        XCTAssertEqual(ISOWeek.key(for: monday, timeZone: tz), "2026-W52")
        XCTAssertEqual(ISOWeek.key(for: sundayEnd, timeZone: tz), "2026-W52")
        XCTAssertEqual(ISOWeek.key(for: nextMonday, timeZone: tz), "2026-W53")
        XCTAssertEqual(ISOWeek.key(for: date("2026-12-30T12:00:00.000+08:00"), timeZone: tz), "2026-W53")

        let window = ISOWeek.window(containing: date("2026-12-24T15:00:00.000+08:00"), timeZone: tz)
        XCTAssertEqual(window.start, monday)
        XCTAssertEqual(window.end, nextMonday)

        let prev = ISOWeek.previousWeekWindow(containing: date("2026-12-30T12:00:00.000+08:00"), timeZone: tz)
        XCTAssertEqual(prev.start, monday)
        XCTAssertEqual(prev.end, nextMonday)
        XCTAssertEqual(ISOWeek.key(for: prev.start, timeZone: tz), "2026-W52")
    }

    private func date(_ iso: String) -> Date {
        guard let parsed = Timestamp.parse(iso) else { fatalError("bad iso \(iso)") }
        return parsed
    }
}
