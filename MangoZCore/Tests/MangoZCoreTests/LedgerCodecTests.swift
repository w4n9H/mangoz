import XCTest
@testable import MangoZCore

final class LedgerCodecTests: XCTestCase {
    private let sampleTS = "2026-12-18T09:31:22.418+08:00"

    func testEnvelopeIsExactlyEightFields() throws {
        let event = LedgerEvent(
            seq: 7,
            ts: sampleTS,
            turn: "t_7f3a",
            type: .userMessage,
            source: .user,
            payload: UserMessagePayload(text: "早", channel: "s").json
        )
        let line = try LedgerCodec.encodeLine(event)
        XCTAssertFalse(line.contains(0x0A))
        let raw = try JSONSerialization.jsonObject(with: line) as? [String: Any]
        XCTAssertEqual(raw?.count, 8)
        XCTAssertEqual(Set(raw?.keys.map { $0 } ?? []), [
            "v", "seq", "ts", "turn", "type", "source", "origin_seq", "payload",
        ])
        XCTAssertEqual(raw?["v"] as? Int, 1)
        XCTAssertEqual(raw?["seq"] as? Int, 7)
        XCTAssertEqual(raw?["type"] as? String, "user_message")
        XCTAssertEqual(raw?["source"] as? String, "user")
        XCTAssertTrue(raw?["origin_seq"] is NSNull)
        XCTAssertEqual(try LedgerCodec.decodeLine(line), event)
    }

    func testNullableFieldsRoundTrip() throws {
        let event = LedgerEvent(
            seq: 1, ts: sampleTS, turn: nil, type: .system, source: .system,
            originSeq: 3, payload: SystemPayload(op: "start", detail: "boot").json
        )
        let decoded = try LedgerCodec.decodeLine(try LedgerCodec.encodeLine(event))
        XCTAssertEqual(decoded, event)
        XCTAssertNil(decoded.turn)
        XCTAssertEqual(decoded.originSeq, 3)
    }

    func testAllSixteenEventTypesRoundTrip() throws {
        XCTAssertEqual(EventType.allCases.count, 16)
        XCTAssertEqual(Set(EventType.allCases.map(\.rawValue)), [
            "user_message", "assistant_message", "context_snapshot", "wake", "decision",
            "tool_call", "tool_result", "approval", "prospect", "growth", "correction",
            "forget", "episode", "nightly", "system", "self_note",
        ])
        XCTAssertEqual(EventSource.allCases.count, 12)
        XCTAssertEqual(Set(EventSource.allCases.map(\.rawValue)), [
            "user", "assistant", "tool", "timer", "connector", "heartbeat",
            "rhythm", "nightly", "system", "prospective_due", "self_scheduled",
            "onboarding",
        ])
        for (offset, type) in EventType.allCases.enumerated() {
            let event = LedgerEvent(
                seq: Int64(offset + 1), ts: sampleTS, turn: "t_0001", type: type, source: .system,
                payload: .object(["opaque": .int(Int64(offset))])
            )
            let decoded = try LedgerCodec.decodeLine(try LedgerCodec.encodeLine(event))
            XCTAssertEqual(decoded, event, "\(type.rawValue)")
        }
    }

    func testInvalidLinesThrow() {
        let invalid: [String] = [
            "not json",
            "{}",
            #"{"v":1,"ts":"2026-12-18T09:31:22.418+08:00","type":"system","source":"system","payload":{}}"#,
            #"{"v":1,"seq":1,"ts":"x","type":"nope","source":"system","payload":{}}"#,
            #"{"v":1,"seq":1,"ts":"x","type":"system","source":"nope","payload":{}}"#,
            #"{"v":1,"seq":1,"ts":"x","type":"system","source":"system"}"#,
        ]
        for line in invalid {
            XCTAssertThrowsError(try LedgerCodec.decodeLine(Data(line.utf8)), line)
            XCTAssertFalse(LedgerCodec.isValidLine(Data(line.utf8)), line)
        }
    }

    func testOnboardingSourceEventRoundTrip() throws {
        let answers = OnboardingAnswers(
            name: "小满", focus: "写代码", quietStart: "23:30", quietEnd: "08:00",
            proactive: .balanced
        )
        let event = LedgerEvent(
            seq: 2, ts: sampleTS, turn: nil, type: .system, source: .onboarding,
            payload: SystemPayload(op: "onboarding", detail: "", key: "answers", value: answers.json).json
        )
        let line = try LedgerCodec.encodeLine(event)
        let raw = try JSONSerialization.jsonObject(with: line) as? [String: Any]
        XCTAssertEqual(raw?["source"] as? String, "onboarding")
        XCTAssertEqual(raw?["type"] as? String, "system")
        XCTAssertEqual(try LedgerCodec.decodeLine(line), event)
        let decodedPayload = SystemPayload(json: try LedgerCodec.decodeLine(line).payload)
        XCTAssertEqual(decodedPayload.op, "onboarding")
        XCTAssertEqual(decodedPayload.detail, "")
        XCTAssertEqual(decodedPayload.key, "answers")
        XCTAssertEqual(decodedPayload.value.flatMap { OnboardingAnswers(json: $0) }, answers)
    }

    func testSystemPayloadLenientDecode() {
        let payload = SystemPayload(json: .object(["op": .string("start"), "unknown": .bool(true)]))
        XCTAssertEqual(payload, SystemPayload(op: "start", detail: ""))
        XCTAssertEqual(payload.json["detail"], .string(""))
        XCTAssertEqual(SystemPayload(json: .object([:])), SystemPayload(op: "", detail: ""))
    }

    func testUserMessagePayloadLenientDecode() {
        XCTAssertEqual(UserMessagePayload(json: .object(["text": .string("在吗"), "extra": .int(1)])),
                       UserMessagePayload(text: "在吗", channel: "s"))
        XCTAssertEqual(UserMessagePayload(json: .object([:])), UserMessagePayload(text: "", channel: "s"))
    }

    func testAssistantMessagePayloadLenientDecode() {
        let full = AssistantMessagePayload(
            text: "在。", kind: "chat", ctxHash: "abc123",
            usage: TokenUsage(prompt: 12, completion: 3), grounding: .null
        )
        XCTAssertEqual(AssistantMessagePayload(json: full.json), full)
        XCTAssertEqual(full.json["ctx_hash"], .string("abc123"))
        XCTAssertEqual(full.json["usage"], .object(["prompt": .int(12), "completion": .int(3)]))

        let sparse = AssistantMessagePayload(json: .object(["text": .string("嗯"), "mystery": .string("x")]))
        XCTAssertEqual(sparse.kind, "chat")
        XCTAssertEqual(sparse.ctxHash, "")
        XCTAssertNil(sparse.usage)
        XCTAssertEqual(sparse.grounding, .null)
        XCTAssertEqual(sparse.json["usage"], .null)

        let noUsage = AssistantMessagePayload(json: .object(["text": .string("嗯"), "usage": .null]))
        XCTAssertNil(noUsage.usage)
    }

    func testContextSnapshotPayloadLenientDecode() {
        let full = ContextSnapshotPayload(
            hash: "deadbeef", systemVersion: "p1-draft",
            blocks: [.init(name: "system", tokens: 40), .init(name: "history", tokens: 120)]
        )
        XCTAssertEqual(ContextSnapshotPayload(json: full.json), full)
        let sparse = ContextSnapshotPayload(json: .object(["hash": .string("h")]))
        XCTAssertEqual(sparse.systemVersion, "")
        XCTAssertEqual(sparse.blocks, [])
        XCTAssertEqual(ContextSnapshotPayload(json: .object([:])).hash, "")
    }
    // MARK: - P7.3 新 system 行 / latency_ms

    func testP73ConnectorAndEvalSystemLinesRoundTrip() throws {
        XCTAssertEqual(EventType.allCases.count, 16, "P11 新增第 16 类 self_note")
        XCTAssertEqual(EventSource.allCases.count, 12, "P7 不新增事件来源")

        let connector = SystemPayload(
            op: "connector", detail: "",
            key: "connect",
            value: .object([
                "connector": .string("calendar"),
                "status": .string("connected"),
                "scopes": .array([.string("calendar.read")]),
                "epoch": .int(1),
            ])
        )
        let eval = SystemPayload(
            op: "eval", detail: "", key: "feedback",
            value: .object(["week": .string("2026-W51"), "target_seq": .int(42), "kind": .string("useful"), "at": .string("t")])
        )
        for payload in [connector, eval] {
            let event = LedgerEvent(
                seq: 1, ts: "2026-12-18T09:31:00.000+08:00", type: .system, source: .system,
                payload: payload.json
            )
            let line = try LedgerCodec.encodeLine(event)
            let decoded = try LedgerCodec.decodeLine(line)
            XCTAssertEqual(decoded.type, .system)
            XCTAssertEqual(decoded.source, .system)
            let decodedPayload = SystemPayload(json: decoded.payload)
            XCTAssertEqual(decodedPayload.op, payload.op)
            XCTAssertEqual(decodedPayload.key, payload.key)
            XCTAssertEqual(decodedPayload.value, payload.value)
        }
    }

    func testP73AssistantLatencyMsOptional() throws {
        let without = AssistantMessagePayload(text: "嗯", kind: "chat", ctxHash: "")
        XCTAssertNil(without.latencyMs)
        XCTAssertNil(without.json["latency_ms"], "旧行 / 未记录不写键")
        XCTAssertNil(AssistantMessagePayload(json: without.json).latencyMs)

        let with = AssistantMessagePayload(text: "嗯", kind: "chat", ctxHash: "", latencyMs: 850)
        XCTAssertEqual(with.json["latency_ms"], .int(850))
        XCTAssertEqual(AssistantMessagePayload(json: with.json).latencyMs, 850)
        let event = LedgerEvent(seq: 1, ts: "t", type: .assistantMessage, source: .assistant, payload: with.json)
        let decoded = try LedgerCodec.decodeLine(try LedgerCodec.encodeLine(event))
        XCTAssertEqual(AssistantMessagePayload(json: decoded.payload).latencyMs, 850)
    }

}
