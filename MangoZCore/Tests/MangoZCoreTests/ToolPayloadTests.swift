import XCTest
@testable import MangoZCore

/// P3.3：新事件 payload（tool_call / tool_result / approval）+ user_message.ask_id 的编码往返。
final class ToolPayloadTests: XCTestCase {
    func testToolCallPayloadRoundTripAndTruncation() throws {
        let payload = ToolCallPayload(
            callID: "call_1", tool: "read",
            args: .object(["path": .string("README.md")]),
            effect: .read, gate: .auto
        )
        let json = payload.json
        XCTAssertEqual(json["call_id"]?.stringValue, "call_1")
        XCTAssertEqual(json["tool"]?.stringValue, "read")
        XCTAssertEqual(json["effect"]?.stringValue, "read")
        XCTAssertEqual(json["gate"]?.stringValue, "auto")
        XCTAssertEqual(json["args_truncated"]?.boolValue, false)
        XCTAssertEqual(ToolCallPayload(json: json), payload)

        // > 32 KB 的 args 会被截断并标 args_truncated
        let huge = String(repeating: "x", count: 40_000)
        let truncated = ToolCallPayload(
            callID: "call_2", tool: "write",
            args: .object(["path": .string("a.txt"), "content": .string(huge)]),
            effect: .write, gate: .inWorkspace
        )
        XCTAssertTrue(truncated.argsTruncated)
        let encoded = try LedgerCodec.encodePayloadText(truncated.json)
        XCTAssertLessThan(encoded.utf8.count, 8_000, "截断后 payload 不应再带 40 KB 原文")
        XCTAssertEqual(ToolCallPayload(json: truncated.json).argsTruncated, true)
    }

    func testToolResultPayloadRoundTripWithOptionalFields() throws {
        let blob = BlobRef(sha256: "abc", bytes: 123, mime: "image/jpeg")
        let payload = ToolResultPayload(
            callID: "call_3", tool: "generate_image", status: .ok,
            content: "图已存好", summary: "画好一张图", durationMS: 1500,
            errorKind: nil, message: nil, approval: "appr_1", receiptID: "rcpt_appr_1",
            blob: blob, pointer: nil, meta: .object(["quality": .string("fast")])
        )
        let json = payload.json
        XCTAssertEqual(json["status"]?.stringValue, "ok")
        XCTAssertEqual(json["duration_ms"]?.intValue, 1500)
        XCTAssertEqual(json["approval"]?.stringValue, "appr_1")
        XCTAssertEqual(json["receipt_id"]?.stringValue, "rcpt_appr_1")
        XCTAssertEqual(json["blob"]?["sha256"]?.stringValue, "abc")
        XCTAssertNil(json["error_kind"], "nil 字段不写键")
        XCTAssertEqual(ToolResultPayload(json: json), payload)

        let error = ToolResultPayload(
            callID: "call_4", tool: "web.fetch", status: .error,
            content: "读不出正文", summary: "web.fetch 失败", durationMS: 10,
            errorKind: .toolFailed, message: "这个链接读不出正文"
        )
        XCTAssertEqual(error.json["error_kind"]?.stringValue, "tool_failed")
        XCTAssertEqual(ToolResultPayload(json: error.json), error)

        // 宽松解码：缺字段给默认值
        let sparse = ToolResultPayload(json: .object(["call_id": .string("c"), "tool": .string("read")]))
        XCTAssertEqual(sparse.status, .error)
        XCTAssertEqual(sparse.durationMS, 0)
    }

    func testApprovalPayloadRoundTrip() {
        let preview = ApprovalPreview(
            title: "写文件 · write",
            lines: ["目标：/tmp/out.txt", "内容：你好"],
            effect: "write",
            note: "在工作区外写文件"
        )
        let payload = ApprovalPayload(
            id: "appr_7d2c", callID: "call_9", callSeq: 1850, tool: "write",
            preview: preview, status: .requested,
            expiresAt: "2026-12-18T10:03:10.000+08:00"
        )
        let json = payload.json
        XCTAssertEqual(json["id"]?.stringValue, "appr_7d2c")
        XCTAssertEqual(json["call_id"]?.stringValue, "call_9")
        XCTAssertEqual(json["call_seq"]?.intValue, 1850)
        XCTAssertEqual(json["status"]?.stringValue, "requested")
        XCTAssertEqual(json["preview"]?["title"]?.stringValue, "写文件 · write")
        XCTAssertEqual(json["preview"]?["lines"]?.arrayValue?.compactMap(\.stringValue), preview.lines)
        XCTAssertEqual(json["preview"]?["effect"]?.stringValue, "write")
        XCTAssertEqual(json["preview"]?["note"]?.stringValue, "在工作区外写文件")
        XCTAssertEqual(ApprovalPayload(json: json), payload)

        let approved = ApprovalPayload(
            id: "appr_7d2c", callID: "call_9", callSeq: 1850, tool: "write",
            preview: preview, status: .approved,
            expiresAt: "2026-12-18T10:03:10.000+08:00", receiptID: "rcpt_appr_7d2c"
        )
        XCTAssertEqual(ApprovalStatus(rawValue: "approved"), .approved)
        XCTAssertEqual(ApprovalPayload(json: approved.json).status, .approved)
        XCTAssertEqual(ApprovalPayload(json: approved.json).receiptID, "rcpt_appr_7d2c")
    }

    func testUserMessageAskIDEncodesOnlyWhenPresent() {
        let plain = UserMessagePayload(text: "早", channel: "s")
        XCTAssertNil(plain.json["ask_id"], "旧口径不带 ask_id 键")
        XCTAssertNil(UserMessagePayload(json: plain.json).askId)

        let answer = UserMessagePayload(text: "A", channel: "m", askId: "ask_1")
        XCTAssertEqual(answer.json["ask_id"]?.stringValue, "ask_1")
        XCTAssertEqual(UserMessagePayload(json: answer.json).askId, "ask_1")
        XCTAssertEqual(UserMessagePayload(json: answer.json).text, "A")
    }
}
