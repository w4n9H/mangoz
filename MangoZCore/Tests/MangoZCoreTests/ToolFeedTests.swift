import XCTest
import MangoZKit
@testable import MangoZCore

/// P3.7：M 面板时间流（工具折叠行 / 审批与问询卡只读投影 / 消息）+ S 待确认摘要。
final class ToolFeedTests: XCTestCase {
    private let ts = "2026-12-19T10:00:00.000+08:00"

    private func call(
        _ seq: Int64, _ callID: String, _ tool: String, _ args: JSONValue,
        effect: Effect = .read, gate: GatePolicy = .auto, turn: String? = nil
    ) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts, turn: turn, type: .toolCall, source: .tool,
            payload: ToolCallPayload(
                callID: callID, tool: tool, args: args, effect: effect, gate: gate
            ).json
        )
    }

    private func result(
        _ seq: Int64, _ callID: String, _ tool: String,
        status: ToolResultStatus, content: String = "", summary: String = "",
        message: String? = nil, blob: BlobRef? = nil, approval: String? = nil,
        receiptID: String? = nil, turn: String? = nil
    ) -> LedgerEvent {
        let origin = seq - 1
        return LedgerEvent(
            seq: seq, ts: ts, turn: turn, type: .toolResult, source: .tool, originSeq: origin,
            payload: ToolResultPayload(
                callID: callID, tool: tool, status: status,
                content: content, summary: summary, message: message,
                approval: approval, receiptID: receiptID, blob: blob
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

    func testGeneratedImagesGroupByTurn() {
        let blob1 = BlobRef(sha256: String(repeating: "a", count: 64), bytes: 2048, mime: "image/jpeg")
        let blob2 = BlobRef(sha256: String(repeating: "b", count: 64), bytes: 4096, mime: "image/png")
        let events = [
            result(2, "c1", "generate_image", status: .ok, blob: blob1, turn: "t_0001"),
            result(4, "c2", "generate_image", status: .error, turn: "t_0001"),
            result(6, "c3", "generate_image", status: .ok, blob: blob2, turn: "t_0002"),
            result(8, "c4", "read", status: .ok, turn: "t_0002"),
        ]
        let images = ToolFeed.generatedImages(events: events)
        XCTAssertEqual(images["t_0001"], [blob1])
        XCTAssertEqual(images["t_0002"], [blob2])
        XCTAssertNil(images["t_0003"])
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
                seq: 1, ts: "2026-12-19T10:00:00.000+08:00", turn: "t1", type: .userMessage, source: .user,
                payload: UserMessagePayload(text: "帮我写到外面", channel: "m").json
            ),
            call(2, "c1", "write", .object(["path": .string("../out.txt"), "content": .string("hi")]),
                 effect: .write, gate: .confirm, turn: "t1"),
            result(3, "c1", "write", status: .pendingApproval, summary: "写文件 · 工作区外", approval: "appr_1", turn: "t1"),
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
                seq: 28, ts: "2026-12-19T10:03:21.000+08:00", turn: "t2", type: .assistantMessage, source: .assistant,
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
        guard case .bill(let bill) = items[1] else { return XCTFail("第 2 项应是该回合的工作账单") }
        XCTAssertEqual(bill.turn, "t1")
        XCTAssertEqual(bill.toolCount, 1)
        XCTAssertEqual(bill.rows.first?.tool, "write")
        XCTAssertEqual(bill.rows.first?.status, .pendingApproval)
        XCTAssertEqual(bill.seq, 3, "账单排在最后一个工具事件处")
        guard case .card(let card) = items[2] else { return XCTFail("第 3 项应是卡") }
        XCTAssertEqual(card.id, "appr_1")
        XCTAssertEqual(card.approval.status, "approved")
        XCTAssertEqual(card.requestedAt, "10:00")
        XCTAssertEqual(card.decidedAt, "10:03", "卡结论时间取决定事件 ts")
        XCTAssertEqual(card.approval.receiptID, "rcpt_appr_1")
        guard case .message(let last) = items[3] else { return XCTFail("最后应是 assistant 消息") }
        XCTAssertEqual(last.seq, 28)
    }

    // MARK: - 工作账单（P3.8）

    func testBillAggregatesTurnCountsAndInFlightRows() {
        let events = [
            LedgerEvent(
                seq: 1, ts: ts, turn: "t1", type: .userMessage, source: .user,
                payload: UserMessagePayload(text: "跑一下测试，挂了就修", channel: "m").json
            ),
            call(2, "c1", "read", .object(["path": .string("package.json")]), turn: "t1"),
            result(3, "c1", "read", status: .ok, content: "{}", summary: "读了 42 行", turn: "t1"),
            call(4, "c2", "shell.run", .object(["command": .string("npm test")]), turn: "t1"),
            result(5, "c2", "shell.run", status: .error, content: "3 failing",
                   summary: "exit 1", message: "3 个测试失败", turn: "t1"),
            call(6, "c3", "read", .object(["path": .string("src/auth/session.ts")]), turn: "t1"),
            call(7, "c4", "shell.run", .object(["command": .string("npm test")]), turn: "t1"),
            result(8, "c4", "shell.run", status: .cancelled, content: "已停止", summary: "cancelled", turn: "t1"),
            LedgerEvent(
                seq: 9, ts: ts, turn: "t1", type: .assistantMessage, source: .assistant,
                payload: AssistantMessagePayload(text: "修好了。", ctxHash: "h", thinkingCount: 4).json
            ),
            // 另一个回合：没有工具调用 → 不出账单
            LedgerEvent(
                seq: 10, ts: ts, turn: "t2", type: .assistantMessage, source: .assistant,
                payload: AssistantMessagePayload(text: "嗯。", ctxHash: "h", thinkingCount: 1).json
            ),
        ]
        let bill = ToolFeed.bill(turn: "t1", events: events)
        XCTAssertEqual(bill?.turn, "t1")
        XCTAssertEqual(bill?.toolCount, 4, "账本 tool_call 条数（含进行中 / 已取消）")
        XCTAssertEqual(bill?.failedCount, 1, "cancelled 计调用不计失败")
        XCTAssertEqual(bill?.thinkingCount, 4, "思考次数取 assistant_message.thinking_count")
        XCTAssertEqual(bill?.seq, 8, "时间流排序 = 本回合最后一个工具事件 seq")
        XCTAssertEqual(bill?.rows.count, 4)
        XCTAssertEqual(bill?.rows[0].title, "读了 package.json · 42 行")
        XCTAssertEqual(bill?.rows[1].failed, true)
        XCTAssertEqual(bill?.rows[1].message, "3 个测试失败")
        XCTAssertEqual(bill?.rows[2].title, "读了 src/auth/session.ts · 进行中")
        XCTAssertEqual(bill?.rows[2].inFlight, true)
        XCTAssertFalse(bill?.rows[2].failed ?? true)
        XCTAssertTrue(bill?.rows[2].detailText.contains("src/auth/session.ts") ?? false, "进行中的行也能看参数")
        XCTAssertEqual(bill?.rows[3].status, .cancelled)

        XCTAssertNil(ToolFeed.bill(turn: "t2", events: events), "无工具调用回合不出工作行")
        XCTAssertEqual(ToolFeed.bills(events: events).map(\.turn), ["t1"])
    }

    func testBillWithoutAssistantOrThinkingCountFallsBackToToolCountOnly() {
        let events = [
            call(1, "c1", "shell.run", .object(["command": .string("ls")]), turn: "t1"),
            result(2, "c1", "shell.run", status: .ok, summary: "exit 0", turn: "t1"),
        ]
        let bill = ToolFeed.bill(turn: "t1", events: events)
        XCTAssertEqual(bill?.toolCount, 1)
        XCTAssertNil(bill?.thinkingCount, "出卡 / 取消 / 旧账本无 assistant_message → 无思考次数")
        XCTAssertEqual(bill?.failedCount, 0)
        XCTAssertEqual(bill?.rows.first?.inFlight, false)
    }

    func testAssistantMessageThinkingCountIsOptionalKey() {
        let with = AssistantMessagePayload(text: "好", ctxHash: "h", thinkingCount: 2)
        XCTAssertEqual(with.json["thinking_count"]?.intValue, 2)
        XCTAssertEqual(AssistantMessagePayload(json: with.json).thinkingCount, 2)

        let old = AssistantMessagePayload(text: "好", ctxHash: "h")
        XCTAssertNil(old.json["thinking_count"], "不传则不写键（旧行字节不变）")
        XCTAssertNil(AssistantMessagePayload(json: old.json).thinkingCount)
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

    // MARK: - P6.6 修订 / 技能工具行文案

    func testRevisionToolTitles() {
        let events = [
            call(1, "c1", "style.note", .object(["trait": .string("说话直接")])),
            result(2, "c1", "style.note", status: .ok, summary: "记下一条默契：说话直接"),
            call(3, "c2", "procedural.learn", .object(["name": .string("周报先列结论")])),
            result(4, "c2", "procedural.learn", status: .ok, summary: "学到一个做法：周报先列结论"),
            call(5, "c3", "prospective.add", .object(["title": .string("周五交房租")])),
            result(6, "c3", "prospective.add", status: .ok, summary: "记住承诺：周五交房租"),
            call(7, "c4", "relationship.propose", .object(["name": .string("小王")])),
            result(8, "c4", "relationship.propose", status: .ok, summary: "记住关系：小王"),
            call(9, "c5", "user_model.propose", .object(["topic": .string("猫")])),
            result(10, "c5", "user_model.propose", status: .ok, summary: "记下关于你：猫"),
            call(11, "c6", "growth.freeze", .object(["frozen": .bool(true)])),
            result(12, "c6", "growth.freeze", status: .ok, summary: "冻结成长"),
            call(13, "c7", "growth.freeze", .object(["frozen": .bool(false)])),
            result(14, "c7", "growth.freeze", status: .ok, summary: "解冻成长"),
            call(15, "c8", "skill.load", .object(["name": .string("weekly")])),
            result(16, "c8", "skill.load", status: .ok, summary: "读了技能 weekly"),
            call(17, "c9", "growth.freeze", .object(["frozen": .bool(true)])),
            result(18, "c9", "growth.freeze", status: .ok, summary: "成长已冻结"),
            call(19, "c10", "style.note", .object(["trait": .string("说话直接")])),
            result(
                20, "c10", "style.note", status: .error,
                message: "成长已冻结：先解冻才能修订（growth.freeze false）"
            ),
            call(21, "c11", "question.ask", .object(["question": .string("周末一般几点起？")])),
            result(
                22, "c11", "question.ask", status: .pendingAnswer,
                summary: "周末一般几点起？", approval: "ask_1"
            ),
        ]
        let rows = ToolFeed.rows(events: events)
        XCTAssertEqual(rows.map(\.title), [
            "记下默契：说话直接",
            "学到一个做法：周报先列结论",
            "记住承诺：周五交房租",
            "记住关系：小王",
            "记下关于你：猫",
            "冻结成长",
            "解冻成长",
            "读了技能 weekly",
            "成长已冻结",
            "成长已冻结：先解冻才能修订（growth.freeze false）",
            "周末一般几点起？",
        ])
        XCTAssertTrue(rows[9].failed)
        XCTAssertTrue(rows[10].isPending)

        let askError = [
            call(1, "q1", "question.ask", .object(["question": .string("周末一般几点起？")])),
            result(2, "q1", "question.ask", status: .error, message: "这个问题已经问过了，不重问"),
        ]
        XCTAssertEqual(ToolFeed.rows(events: askError).first?.title, "这个问题已经问过了，不重问")
    }

    // MARK: - 连接器（P7.4 §9.6 固定行文案）

    func testConnectorToolTitles() {
        let calRead: JSONValue = .object([
            "connector": .string("calendar"), "tool": .string("calendar.list_events"),
        ])
        let mailRead: JSONValue = .object([
            "connector": .string("mail"), "tool": .string("mail.list_unread"),
        ])
        let createArgs: JSONValue = .object([
            "connector": .string("calendar"), "tool": .string("calendar.create_event"),
            "args": .object(["title": .string("评审")]),
        ])
        let sendArgs: JSONValue = .object([
            "connector": .string("mail"), "tool": .string("mail.send"),
        ])
        XCTAssertEqual(
            ToolFeed.title(tool: "connector.list", args: .object([:]), summary: "已连接 1 个连接器", message: nil, status: .ok, meta: nil),
            "看了连接器"
        )
        XCTAssertEqual(
            ToolFeed.title(tool: "connector.call", args: calRead, summary: "查了日历 · 2 条日程", message: nil, status: .ok, meta: nil),
            "查了日历"
        )
        XCTAssertEqual(
            ToolFeed.title(tool: "connector.call", args: mailRead, summary: "未读 2 封", message: nil, status: .ok, meta: nil),
            "查了邮件"
        )
        XCTAssertEqual(
            ToolFeed.title(tool: "connector.call", args: createArgs, summary: "改日历：新建日程 评审", message: nil, status: .ok, meta: nil, receiptID: "rcpt_appr_1"),
            "改了日历（回执 rcpt_appr_1）"
        )
        XCTAssertEqual(
            ToolFeed.title(tool: "connector.call", args: sendArgs, summary: "发了邮件：周报", message: nil, status: .ok, meta: nil, receiptID: "rcpt_appr_2"),
            "发了邮件（回执 rcpt_appr_2）"
        )
        XCTAssertEqual(
            ToolFeed.title(tool: "connector.call", args: calRead, summary: "", message: "连接器写失败，没有留下副作用。", status: .error, meta: nil),
            "连接器：连接器写失败，没有留下副作用。"
        )
        XCTAssertEqual(
            ToolFeed.title(tool: "connector.subscribe", args: .object(["connector": .string("calendar"), "event": .string("calendar.event_near")]), summary: "订阅了日历事件", message: nil, status: .ok, meta: nil),
            "订阅了日历事件"
        )
        XCTAssertEqual(
            ToolFeed.title(tool: "connector.subscribe", args: .object(["connector": .string("mail"), "event": .string("mail.new_message")]), summary: "订阅了新邮件", message: nil, status: .ok, meta: nil),
            "订阅了新邮件"
        )

        // rows 走同一口径（写回执从 payload.receipt_id 取）
        let events = [
            call(1, "c1", "connector.call", createArgs, effect: .external, gate: .confirm),
            result(2, "c1", "connector.call", status: .ok, content: "{}", summary: "改日历：新建日程 评审", receiptID: "rcpt_a1"),
        ]
        let row = ToolFeed.rows(events: events)[0]
        XCTAssertEqual(row.title, "改了日历（回执 rcpt_a1）")
        XCTAssertEqual(row.status, .ok)
    }
}
