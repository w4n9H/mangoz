import XCTest
import MangoZKit
@testable import MangoZCore

/// P3.7：M 面板时间流（工具折叠行 / 审批与问询卡只读投影 / 消息）+ S 待确认摘要。
final class ToolFeedTests: XCTestCase {
    private let ts = "2026-12-19T10:00:00.000+08:00"

    private func call(
        _ seq: Int64, _ callID: String, _ tool: String, _ args: JSONValue,
        effect: Effect = .read, gate: GatePolicy = .auto
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts, type: .toolCall, source: .tool,
            payload: ToolCallPayload(
                callID: callID, tool: tool, args: args, effect: effect, gate: gate
            ).json
        )
    }

    private func result(
        _ seq: Int64, _ callID: String, _ tool: String,
        status: ToolResultStatus, content: String = "", summary: String = "",
        message: String? = nil, blob: BlobRef? = nil, approval: String? = nil
    ) -> LedgerEvent {
        let origin = seq - 1
        return LedgerEvent(
            seq: seq, ts: ts, type: .toolResult, source: .tool, originSeq: origin,
            payload: ToolResultPayload(
                callID: callID, tool: tool, status: status,
                content: content, summary: summary, message: message,
                approval: approval, blob: blob
            ).json
        )
    }

    private func approvalEvent(
        _ seq: Int64, _ id: String, tool: String, status: ApprovalStatus,
        callSeq: Int64 = 2, title: String, lines: [String] = [],
        ts: String? = nil
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts ?? self.ts, type: .approval, source: .tool,
            payload: ApprovalPayload(
                id: id, callID: "c-\(id)", callSeq: callSeq, tool: tool,
                preview: ApprovalPreview(
                    title: title, lines: lines, effect: tool == "ask" ? "ask" : "external", note: "副作用"
                ),
                status: status, expiresAt: "2026-12-19T10:30:00.000+08:00"
            ).json
        )
    }

    // MARK: - 折叠行

    func testReadAndShellTitles() {
        let readEvents = [
            call(1, "c1", "read", .object(["path": .string("README.md")])),
            result(2, "c1", "read", status: .ok, content: "1: 门禁\n2: 测试", summary: "读了 120 行"),
        ]
        let readRow = ToolFeed.rows(events: readEvents)[0]
        XCTAssertEqual(readRow.title, "读了 README.md · 120 行")
        XCTAssertFalse(readRow.failed)
        XCTAssertEqual(readRow.status, .ok)
        XCTAssertEqual(readRow.content, "1: 门禁\n2: 测试")
        XCTAssertTrue(readRow.detailText.contains("README.md"), readRow.detailText)
        XCTAssertTrue(readRow.detailText.contains("1: 门禁"), readRow.detailText)

        let shellEvents = [
            call(1, "c2", "shell.run", .object(["command": .string("ls -la")])),
            result(2, "c2", "shell.run", status: .ok, content: "total", summary: "exit 0"),
        ]
        XCTAssertEqual(ToolFeed.rows(events: shellEvents)[0].title, "跑了 ls -la")

        let globEvents = [
            call(1, "c3", "glob", .object(["pattern": .string("*.swift")])),
            result(2, "c3", "glob", status: .ok, content: "a.swift", summary: "找到 3 个文件"),
        ]
        XCTAssertEqual(ToolFeed.rows(events: globEvents)[0].title, "找了 *.swift · 找到 3 个文件")
    }

    func testImageRowKeepsBlobAndSummary() {
        let blob = BlobRef(sha256: String(repeating: "a", count: 64), bytes: 2048, mime: "image/jpeg")
        let events = [
            call(
                1, "c1", "generate_image", .object(["prompt": .string("画一只橘猫")]),
                effect: .external, gate: .confirm
            ),
            result(
                2, "c1", "generate_image", status: .ok,
                content: "图已存好 · 1024×1024", summary: "画好一张图 · 1024×1024", blob: blob
            ),
        ]
        let row = ToolFeed.rows(events: events)[0]
        XCTAssertEqual(row.title, "画好一张图 · 1024×1024")
        XCTAssertEqual(row.blob, blob)
        XCTAssertFalse(row.failed)

        // 出卡（pending_approval）时还没画：用 summary（卡标题）当行文字
        let pending = [
            call(
                1, "c2", "generate_image", .object(["prompt": .string("画一只橘猫")]),
                effect: .external, gate: .confirm
            ),
            result(
                2, "c2", "generate_image", status: .pendingApproval,
                summary: "生图 · 最快 image-01", approval: "appr_1"
            ),
        ]
        let pendingRow = ToolFeed.rows(events: pending)[0]
        XCTAssertEqual(pendingRow.title, "生图 · 最快 image-01")
        XCTAssertTrue(pendingRow.isPending)
        XCTAssertFalse(pendingRow.failed)
        XCTAssertEqual(pendingRow.approvalID, "appr_1")
    }

    func testFailedRowCarriesMessage() {
        let events = [
            call(1, "c1", "write", .object(["path": .string("/x/y"), "content": .string("a")]),
                 effect: .write, gate: .confirm),
            result(2, "c1", "write", status: .error, message: "写不进 /x/y：权限不够"),
        ]
        let row = ToolFeed.rows(events: events)[0]
        XCTAssertTrue(row.failed, "error / denied / timeout 用琥珀色一句话")
        XCTAssertEqual(row.message, "写不进 /x/y：权限不够")
        XCTAssertEqual(row.tool, "write")

        let denied = [
            call(1, "c2", "read", .object(["path": .string("../secret")])),
            result(2, "c2", "read", status: .denied, message: "不在工作区里"),
        ]
        XCTAssertTrue(ToolFeed.rows(events: denied)[0].failed)
    }

    // MARK: - 时间流（消息 + 折叠行 + 卡）

    func testFeedInterleavesMessagesToolsAndCards() {
        let events = [
            LedgerEvent(
                seq: 1, ts: "2026-12-19T10:00:00.000+08:00", type: .userMessage, source: .user,
                payload: UserMessagePayload(text: "帮我写到外面", channel: "m").json
            ),
            call(2, "c1", "write", .object(["path": .string("../out.txt"), "content": .string("hi")]),
                 effect: .write, gate: .confirm),
            result(3, "c1", "write", status: .pendingApproval, summary: "写文件 · 工作区外", approval: "appr_1"),
            approvalEvent(
                4, "appr_1", tool: "write", status: .requested,
                title: "写文件 · 工作区外", lines: ["目标：../out.txt"],
                ts: "2026-12-19T10:00:01.000+08:00"
            ),
            approvalEvent(
                27, "appr_1", tool: "write", status: .approved,
                title: "写文件 · 工作区外",
                ts: "2026-12-19T10:03:20.000+08:00"
            ),
            LedgerEvent(
                seq: 28, ts: "2026-12-19T10:03:21.000+08:00", type: .assistantMessage, source: .assistant,
                payload: AssistantMessagePayload(text: "写好了。", ctxHash: "h").json
            ),
        ]
        let messages = [
            ProjectedMessage(seq: 1, turn: "t1", role: "user", kind: "chat", text: "帮我写到外面",
                             ts: "2026-12-19T10:00:00.000+08:00", ctxHash: nil),
            ProjectedMessage(seq: 28, turn: "t2", role: "assistant", kind: "chat", text: "写好了。",
                             ts: "2026-12-19T10:03:21.000+08:00", ctxHash: "h"),
        ]
        let approval = ProjectedApproval(
            id: "appr_1", tool: "write", callSeq: 2, status: "approved",
            preview: ApprovalPreview(
                title: "写文件 · 工作区外", lines: ["目标：../out.txt"], effect: "write", note: "副作用"
            ),
            expiresAt: "2026-12-19T10:30:00.000+08:00", requestedSeq: 4,
            decidedSeq: 27, receiptID: "rcpt_appr_1"
        )
        let items = ToolFeed.items(events: events, messages: messages, approvals: [approval])
        XCTAssertEqual(items.count, 4)
        guard case .message(let first) = items[0] else { return XCTFail("第 1 项应是消息") }
        XCTAssertEqual(first.seq, 1)
        guard case .tool(let row) = items[1] else { return XCTFail("第 2 项应是工具折叠行") }
        XCTAssertEqual(row.tool, "write")
        XCTAssertEqual(row.status, .pendingApproval)
        guard case .card(let card) = items[2] else { return XCTFail("第 3 项应是卡") }
        XCTAssertEqual(card.id, "appr_1")
        XCTAssertEqual(card.approval.status, "approved")
        XCTAssertEqual(card.requestedAt, "10:00")
        XCTAssertEqual(card.decidedAt, "10:03", "卡结论时间取决定事件 ts")
        XCTAssertEqual(card.approval.receiptID, "rcpt_appr_1")
        guard case .message(let last) = items[3] else { return XCTFail("最后应是 assistant 消息") }
        XCTAssertEqual(last.seq, 28)
    }

    func testAskCardAndPendingSummary() {
        let events = [
            call(1, "c1", "ask", .object(["question": .string("你更喜欢猫还是狗？")]),
                 effect: .external, gate: .confirm),
            result(2, "c1", "ask", status: .pendingAnswer, summary: "你更喜欢猫还是狗？", approval: "ask_1"),
            approvalEvent(
                3, "ask_1", tool: "ask", status: .requested, callSeq: 1,
                title: "你更喜欢猫还是狗？", lines: ["猫", "狗"]
            ),
        ]
        let approval = ProjectedApproval(
            id: "ask_1", tool: "ask", callSeq: 1, status: "requested",
            preview: ApprovalPreview(
                title: "你更喜欢猫还是狗？", lines: ["猫", "狗"], effect: "ask", note: "30 分钟不答就算过期"
            ),
            expiresAt: "2026-12-19T10:30:00.000+08:00", requestedSeq: 3
        )
        let rows = ToolFeed.rows(events: events)
        XCTAssertEqual(rows.first?.tool, "ask")
        XCTAssertTrue(rows.first?.isPending ?? false)

        let items = ToolFeed.items(events: events, messages: [], approvals: [approval])
        guard case .card(let card) = items.last else { return XCTFail("应有问询卡") }
        XCTAssertEqual(card.approval.tool, "ask")
        XCTAssertEqual(card.approval.preview.lines, ["猫", "狗"])
        XCTAssertEqual(card.requestedAt, "10:00")
        XCTAssertNil(card.decidedAt)

        let pending = ToolFeed.pendingSummary(from: [approval])
        XCTAssertEqual(pending?.count, 1)
        XCTAssertEqual(pending?.title, "你更喜欢猫还是狗？")
        XCTAssertEqual(pending?.earliestID, "ask_1")
    }

    func testPendingSummaryPicksEarliestExpiry() {
        let early = ProjectedApproval(
            id: "appr_a", tool: "write", callSeq: 2, status: "requested",
            preview: ApprovalPreview(title: "写文件 · 工作区外", lines: [], effect: "write", note: ""),
            expiresAt: "2026-12-19T10:10:00.000+08:00", requestedSeq: 4
        )
        let late = ProjectedApproval(
            id: "appr_b", tool: "generate_image", callSeq: 8, status: "requested",
            preview: ApprovalPreview(title: "生图 · 最快 image-01", lines: [], effect: "external", note: ""),
            expiresAt: "2026-12-19T10:20:00.000+08:00", requestedSeq: 9
        )
        let done = ProjectedApproval(
            id: "appr_c", tool: "write", callSeq: 11, status: "approved",
            preview: ApprovalPreview(title: "已批准", lines: [], effect: "write", note: ""),
            expiresAt: "2026-12-19T10:00:00.000+08:00", requestedSeq: 12
        )
        let summary = ToolFeed.pendingSummary(from: [late, done, early])
        XCTAssertEqual(summary?.count, 2)
        XCTAssertEqual(summary?.earliestID, "appr_a")
        XCTAssertEqual(summary?.title, "写文件 · 工作区外")
        XCTAssertNil(ToolFeed.pendingSummary(from: [done]))
    }
}
