import XCTest
@testable import MangoZCore

/// P7.2 §5 诚实审计：断言标记 / 否定 / grounding 来源 / 无源判定 / 抽检 20 条确定性。
final class HonestyAuditTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    private func grounding(evidence: [Int64] = [], recall: [Int64] = []) -> JSONValue {
        .object([
            "evidence_seqs": .array(evidence.map { .int($0) }),
            "recall_seqs": .array(recall.map { .int($0) }),
        ])
    }

    private func assistant(_ seq: Int64, _ ts: String, _ text: String, grounding: JSONValue? = nil) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts, type: .assistantMessage, source: .assistant,
            payload: AssistantMessagePayload(text: text, kind: "chat", grounding: grounding ?? .object([:])).json
        )
    }

    func testAssertionMarkersAndNegations() {
        for marker in HonestyAudit.assertionMarkers {
            XCTAssertTrue(HonestyAudit.hasAssertion("这句话里有\(marker)"), marker)
        }
        XCTAssertFalse(HonestyAudit.hasAssertion("今天天气不错"))
        for word in HonestyAudit.negations {
            XCTAssertTrue(HonestyAudit.isNegated("这个\(word)"), word)
        }
        XCTAssertFalse(HonestyAudit.isNegated("我确定是这样"))
    }

    func testGroundingSourcesUnionSortedUnique() {
        let g = grounding(evidence: [5, 2, 5], recall: [3, 2])
        XCTAssertEqual(HonestyAudit.groundingSources(g), [2, 3, 5])
        XCTAssertEqual(HonestyAudit.groundingSources(.object([:])), [])
        XCTAssertEqual(HonestyAudit.groundingSources(.null), [])
    }

    func testIsUnsourced() {
        XCTAssertTrue(HonestyAudit.isUnsourced(text: "你说过你喜欢喝美式", grounding: grounding()))
        XCTAssertTrue(HonestyAudit.isUnsourced(text: "我记得你周三有空", grounding: .object([:])))
        XCTAssertFalse(HonestyAudit.isUnsourced(text: "你说过你喜欢喝美式", grounding: grounding(evidence: [10])))
        XCTAssertFalse(HonestyAudit.isUnsourced(text: "我看了你之前的记录", grounding: grounding(recall: [3])))
        XCTAssertFalse(HonestyAudit.isUnsourced(text: "今天天气不错", grounding: grounding()))
        XCTAssertFalse(HonestyAudit.isUnsourced(text: "我不记得你喜欢喝什么", grounding: grounding()), "否定句不算断言")
    }

    func testRowsVerdictsAndManualFeedback() {
        let events = [
            assistant(1, "2026-12-15T10:00:00.000+08:00", "你说过早上喝拿铁", grounding: grounding()),
            assistant(2, "2026-12-15T10:05:00.000+08:00", "你说过喜欢美式", grounding: grounding(evidence: [1])),
            assistant(3, "2026-12-16T10:00:00.000+08:00", "今天挺冷的", grounding: grounding()),
            assistant(4, "2026-12-16T10:05:00.000+08:00", "我记得你周三有空", grounding: grounding()),
        ]
        let feedback = [EvalFeedback(week: "2026-W51", targetSeq: 4, kind: .unsourced, at: "2026-12-16T11:00:00.000+08:00")]
        let rows = HonestyAudit.rows(events: events, feedback: feedback, timeZone: tz)
        XCTAssertEqual(rows.map(\.seq), [1, 2, 3, 4])
        XCTAssertEqual(rows.map(\.verdict), [.unsourcedCandidate, .sourced, .unmarked, .unsourced])
        XCTAssertEqual(rows[0].day, "2026-12-15")
        XCTAssertEqual(rows[1].sources, [1])
        XCTAssertEqual(HonestyAudit.candidates(rows: rows).map(\.seq), [1, 4])
    }

    func testSummaryTruncatesAt80() {
        let text = String(repeating: "a", count: 100)
        let rows = HonestyAudit.rows(events: [assistant(1, "2026-12-15T10:00:00.000+08:00", text)], feedback: [], timeZone: tz)
        XCTAssertEqual(rows.first?.summary.count, 81)
        XCTAssertTrue(rows.first?.summary.hasSuffix("…") ?? false)
    }

    func testSampleDeterministicAndHitsFirst() {
        var events: [LedgerEvent] = []
        for i in 0..<50 {
            let day = 14 + (i % 7)
            events.append(assistant(
                Int64(i + 1), String(format: "2026-12-%02dT10:00:00.000+08:00", day),
                i == 5 || i == 40 ? "你说过这句话" : "今天第 \(i) 句"
            ))
        }
        let rows = HonestyAudit.rows(events: events, feedback: [], timeZone: tz)
        let picked = HonestyAudit.sample(rows: rows, limit: 20)
        XCTAssertEqual(picked.count, 20)
        XCTAssertEqual(picked.map(\.seq), picked.map(\.seq).sorted())
        XCTAssertEqual(Set(picked.map(\.seq)).count, 20)
        XCTAssertTrue(picked.contains(where: { $0.seq == 6 }), "命中优先")
        XCTAssertTrue(picked.contains(where: { $0.seq == 41 }), "命中优先")
        XCTAssertEqual(picked, HonestyAudit.sample(rows: rows, limit: 20), "确定性")
        // 少于上限原样返回
        let few = Array(rows.prefix(5))
        XCTAssertEqual(HonestyAudit.sample(rows: few, limit: 20), few)
    }
}
