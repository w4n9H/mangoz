import XCTest
import MangoZKit
@testable import MangoZCore

final class NarrativePayloadTests: XCTestCase {
    private func roundTrip<T: Equatable>(_ payload: T, make: (JSONValue) -> T, value: (T) -> JSONValue) throws -> T {
        let text = try LedgerCodec.encodePayloadText(value(payload))
        let decoded = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        return make(decoded)
    }

    func testEpisodePayloadRoundTripAndDefaults() throws {
        let payload = EpisodePayload(
            id: "ep_0001", day: "2026-12-18", title: "聊拿铁",
            body: "她说爱喝拿铁。", fromSeq: 2, toSeq: 9
        )
        let back = try roundTrip(payload, make: EpisodePayload.init(json:), value: \.json)
        XCTAssertEqual(back, payload)
        XCTAssertEqual(EpisodePayload(json: .object(["id": .string("ep_1")])),
                       EpisodePayload(id: "ep_1", day: "", title: "", body: "", fromSeq: 0, toSeq: 0))
        let noisy = EpisodePayload(json: .object([
            "id": .string("ep_2"), "unknown": .string("忽略"),
        ]))
        XCTAssertEqual(noisy.id, "ep_2")
    }

    func testNightlyPayloadRoundTripAndDefaults() throws {
        let ok = NightlyPayload(
            day: "2026-12-18", status: "ok", proposals: 2, episodes: 1,
            usage: NightlyUsage(prompt: 300, completion: 80, calls: 3),
            audit: NightlyAudit(checked: 2, unsupported: 0, citationsWrong: 1, snapshotMissing: 0),
            due: ["p_1", "p_2"]
        )
        XCTAssertEqual(try roundTrip(ok, make: NightlyPayload.init(json:), value: \.json), ok)
        let failed = NightlyPayload(day: "2026-12-18", status: "failed", error: "网络不通")
        let backFailed = try roundTrip(failed, make: NightlyPayload.init(json:), value: \.json)
        XCTAssertEqual(backFailed, failed)
        XCTAssertEqual(backFailed.error, "网络不通")

        let empty = NightlyPayload(json: .object(["day": .string("2026-12-18"), "extra": .int(9)]))
        XCTAssertEqual(empty.status, "")
        XCTAssertEqual(empty.usage, NightlyUsage())
        XCTAssertEqual(empty.audit, NightlyAudit())
        XCTAssertEqual(empty.due, [])
        XCTAssertNil(empty.error)
    }

    func testGrowthPayloadRoundTripAndDefaults() throws {
        let payload = GrowthPayload(
            op: "propose", tool: "style_note", proposalID: "gp_0001",
            args: .object(["trait": .string("说话"), "note": .string("先结论")]),
            evidence: [12, 14]
        )
        XCTAssertEqual(try roundTrip(payload, make: GrowthPayload.init(json:), value: \.json), payload)

        let reject = GrowthPayload(op: "reject", proposalID: "gp_0001", reason: "expired")
        XCTAssertEqual(try roundTrip(reject, make: GrowthPayload.init(json:), value: \.json), reject)

        let loose = GrowthPayload(json: .object(["op": .string("freeze"), "whatever": .bool(true)]))
        XCTAssertEqual(loose.args, .object([:]))
        XCTAssertEqual(loose.evidence, [])
        XCTAssertEqual(loose.tool, "")
        XCTAssertEqual(loose.proposalID, "")
        XCTAssertNil(loose.reason)
    }

    func testProspectPayloadRoundTripAndDefaults() throws {
        let add = ProspectPayload(
            op: "add", id: "p_0001", kind: "promise", title: "给妈妈回电话",
            dueAt: "2026-12-20T10:00:00.000+08:00", expireAt: "2026-12-25T00:00:00.000+08:00",
            note: "别忘了"
        )
        XCTAssertEqual(try roundTrip(add, make: ProspectPayload.init(json:), value: \.json), add)

        let expire = ProspectPayload(op: "expire", id: "p_0001")
        XCTAssertEqual(try roundTrip(expire, make: ProspectPayload.init(json:), value: \.json), expire)

        let loose = ProspectPayload(json: .object(["op": .string("remind"), "id": .string("p_9"), "x": .int(1)]))
        XCTAssertEqual(loose.op, "remind")
        XCTAssertEqual(loose.id, "p_9")
        XCTAssertNil(loose.kind)
        XCTAssertNil(loose.title)
        XCTAssertNil(loose.dueAt)
        XCTAssertNil(loose.expireAt)
        XCTAssertNil(loose.note)
    }

    func testForgetPayloadRoundTripAndDefaults() throws {
        let payload = ForgetPayload(op: "delete", ids: ["f_3", "f_5"])
        XCTAssertEqual(try roundTrip(payload, make: ForgetPayload.init(json:), value: \.json), payload)
        XCTAssertEqual(ForgetPayload(json: .object(["op": .string("demote")])).ids, [])
        XCTAssertEqual(ForgetPayload(json: .object(["ids": .array([.string("a"), .int(2)])])).ids, ["a"])
    }

    func testCorrectionPayloadRoundTripAndDefaults() throws {
        let payload = CorrectionPayload(
            targetID: "f_7", about: "p_person", topic: "咖啡", statement: "其实爱喝美式",
            sourceSeq: 12, origin: "user_said"
        )
        XCTAssertEqual(try roundTrip(payload, make: CorrectionPayload.init(json:), value: \.json), payload)

        let loose = CorrectionPayload(json: .object(["statement": .string("改一下")]))
        XCTAssertNil(loose.targetID)
        XCTAssertNil(loose.about)
        XCTAssertNil(loose.topic)
        XCTAssertNil(loose.origin)
        XCTAssertEqual(loose.sourceSeq, 0)
        XCTAssertEqual(loose.statement, "改一下")
    }

    func testRevisionStateLastFreezeOrUnfreezeWins() {
        func growth(_ seq: Int64, _ op: String) -> LedgerEvent {
            LedgerEvent(seq: seq, ts: "2026-12-18T10:00:00.000+08:00", type: .growth, source: .nightly,
                        payload: GrowthPayload(op: op).json)
        }
        XCTAssertFalse(RevisionState.isFrozen(events: []))
        XCTAssertTrue(RevisionState.isFrozen(events: [growth(1, "freeze")]))
        XCTAssertFalse(RevisionState.isFrozen(events: [growth(1, "freeze"), growth(2, "unfreeze"), growth(3, "propose")]))
        XCTAssertFalse(RevisionState.isFrozen(events: [growth(1, "freeze"), growth(2, "unfreeze")]))
        XCTAssertFalse(RevisionState.isFrozen(events: [growth(2, "unfreeze"), growth(1, "freeze")]))
        XCTAssertTrue(RevisionState.isFrozen(events: [growth(1, "unfreeze"), growth(2, "freeze")]))
    }
}
