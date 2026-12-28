import XCTest
@testable import MangoZCore

/// P9.3：今日一页读模型（`TrustPage.build`）——纯函数、只读账本、空态不造假数。
final class TrustFeedTests: XCTestCase {
    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!

    // MARK: - 构造助手

    private func date(_ iso: String) -> Date {
        guard let parsed = Timestamp.parse(iso) else {
            fatalError("bad iso \(iso)")
        }
        return parsed
    }

    private func event(
        _ seq: Int64,
        _ ts: String,
        _ type: EventType,
        source: EventSource = .assistant,
        turn: String? = nil,
        payload: JSONValue = .object([:])
    ) -> LedgerEvent {
        LedgerEvent(seq: seq, ts: ts, turn: turn, type: type, source: source, payload: payload)
    }

    private func assistant(
        _ seq: Int64, _ ts: String, turn: String, _ text: String,
        kind: String = "chat", usage: TokenUsage? = nil
    ) -> LedgerEvent {
        event(
            seq, ts, .assistantMessage, source: .assistant, turn: turn,
            payload: AssistantMessagePayload(
                text: text, kind: kind, ctxHash: "h", usage: usage
            ).json
        )
    }

    private func wakeFire(
        _ seq: Int64, _ ts: String, turn: String, source: String
    ) -> LedgerEvent {
        event(
            seq, ts, .wake, source: .heartbeat, turn: turn,
            payload: WakePayload(op: "fire", id: "wk_\(seq)", source: source).json
        )
    }

    private func toolPair(
        callSeq: Int64, resultSeq: Int64, ts: String, turn: String,
        callID: String, tool: String, effect: Effect,
        status: ToolResultStatus = .ok, summary: String = "",
        receiptID: String? = nil, approvalID: String? = nil,
        pointer: JSONValue? = nil, meta: JSONValue? = nil
    ) -> [LedgerEvent] {
        [
            event(
                callSeq, ts, .toolCall, source: .tool, turn: turn,
                payload: ToolCallPayload(
                    callID: callID, tool: tool, args: .object([:]),
                    effect: effect, gate: .auto
                ).json
            ),
            event(
                resultSeq, ts, .toolResult, source: .tool, turn: turn,
                payload: ToolResultPayload(
                    callID: callID, tool: tool, status: status, content: "ok",
                    summary: summary, approval: approvalID, receiptID: receiptID,
                    pointer: pointer, meta: meta
                ).json
            )
        ]
    }

    private func approval(
        _ id: String, _ tool: String, requestedSeq: Int64,
        status: ApprovalStatus = .requested, expiresAt: String,
        title: String = "写文件 · 确认"
    ) -> ProjectedApproval {
        ProjectedApproval(
            id: id, tool: tool, callSeq: requestedSeq, status: status.rawValue,
            preview: ApprovalPreview(title: title, lines: ["…"], effect: "写文件", note: "30 分钟内有效"),
            expiresAt: expiresAt, requestedSeq: requestedSeq
        )
    }

    // MARK: - 1. 计数口径与「为什么」来源映射

    func testProactiveCountAndReasonMapping() {
        let now = date("2026-12-28T15:00:00+08:00")
        var events: [LedgerEvent] = []
        // t3：清晨简报 → brief（08:00，seq 1-2）
        events.append(wakeFire(1, "2026-12-28T08:00:00+08:00", turn: "t3", source: "day_rhythm_morning"))
        events.append(assistant(
            2, "2026-12-28T08:00:10+08:00", turn: "t3", "今天有两件事：评审、取快递。",
            kind: "brief"
        ))
        // t1：自定唤醒 → proactive（09:00，seq 3-4）
        events.append(wakeFire(3, "2026-12-28T09:00:00+08:00", turn: "t1", source: "self_scheduled"))
        events.append(assistant(
            4, "2026-12-28T09:00:05+08:00", turn: "t1", "下午三点评审，记得提前十分钟。",
            kind: "proactive", usage: TokenUsage(prompt: 1_000, completion: 100)
        ))
        // t2：心跳 → proactive（10:00，seq 5-6）
        events.append(wakeFire(5, "2026-12-28T10:00:00+08:00", turn: "t2", source: "heartbeat"))
        events.append(assistant(
            6, "2026-12-28T10:00:03+08:00", turn: "t2", "你之前说想读的那篇文章有更新了。",
            kind: "proactive"
        ))
        // t4：连接器事件 → proactive（11:00，seq 7-8）
        events.append(wakeFire(7, "2026-12-28T11:00:00+08:00", turn: "t4", source: "connector_event"))
        events.append(assistant(
            8, "2026-12-28T11:00:04+08:00", turn: "t4", "你有一封新邮件，发件人是房东。",
            kind: "proactive"
        ))
        // t5：回答提问卡后的主动消息（无 wake，seq 9-10）→ ask 来源兜底
        events.append(event(
            9, "2026-12-28T12:00:00+08:00", .userMessage, source: .user, turn: "t5",
            payload: UserMessagePayload(text: "最喜欢乌龙", channel: "m", askId: "ask_1").json
        ))
        events.append(assistant(
            10, "2026-12-28T12:00:02+08:00", turn: "t5", "记下了，你喜欢乌龙。",
            kind: "proactive"
        ))
        // t6：用户对话（chat）——不计入主动
        events.append(assistant(
            11, "2026-12-28T13:00:00+08:00", turn: "t6", "好的，我来帮你看看。",
            kind: "chat"
        ))
        // t7：周记（weekly）——不计入主动
        events.append(assistant(
            12, "2026-12-28T14:00:00+08:00", turn: "t7", "本周小结", kind: "weekly"
        ))

        let page = TrustPage.build(
            events: events, approvals: [], usage: .empty, now: now, timeZone: tz
        )
        XCTAssertEqual(page.proactiveCount, 5)
        XCTAssertEqual(page.proactive.map(\.reason), [
            "清晨简报",
            "你自己约的定时唤醒",
            "心跳：发现有待处理的事",
            "连接器来了新消息",
            "你在回答之前的问题",
        ])
        XCTAssertEqual(page.proactive.first?.id, 2)
        XCTAssertEqual(page.proactive.first?.kindLabel, "清晨简报")
        XCTAssertEqual(page.proactive.first?.timeLabel, "08:00")
        XCTAssertEqual(page.proactive[1].kindLabel, "主动开口")
        XCTAssertEqual(page.proactive[1].summary, "下午三点评审，记得提前十分钟。")
        // 不是今天的主动不计数
        let nextDay = TrustPage.build(
            events: events, approvals: [], usage: .empty,
            now: date("2026-12-29T09:00:00+08:00"), timeZone: tz
        )
        XCTAssertEqual(nextDay.proactiveCount, 0)
    }

    // MARK: - 2. 费用估算舍入 / 无 usage 行 / 跟随当前路由

    func testSpendEstimateRoundingAndMissingUsage() {
        let now = date("2026-12-28T15:00:00+08:00")
        var events = [
            assistant(
                1, "2026-12-28T09:00:00+08:00", turn: "t1", "回复",
                kind: "chat", usage: TokenUsage(prompt: 100_000, completion: 10_000)
            ),
        ]
        // 生图一张 best 档：¥0.143 → 0.14
        events += toolPair(
            callSeq: 2, resultSeq: 3, ts: "2026-12-28T09:10:00+08:00", turn: "t1",
            callID: "c_img", tool: "generate_image", effect: .external,
            summary: "画好一张图", meta: .object(["price_cny": .double(0.143)])
        )
        let page = TrustPage.build(
            events: events, approvals: [],
            usage: TrustUsage(spendCNY: ["generate_image": 0.143, "other": 1.0]),
            now: now, timeZone: tz
        )
        let spend = page.spend
        XCTAssertNotNil(spend)
        // M4 快照：100k×5.76/1M + 10k×23.04/1M = 0.576 + 0.2304 = 0.8064 → 0.81
        XCTAssertEqual(spend?.promptTokens, 100_000)
        XCTAssertEqual(spend?.completionTokens, 10_000)
        XCTAssertEqual(spend?.tokenCNY, 0.81)
        XCTAssertEqual(spend?.imageCount, 1)
        XCTAssertEqual(spend?.imageCNY, 0.14)
        // generate_image 不重复计；其它按次记录照加
        XCTAssertEqual(spend?.otherCNY, 1.0)
        XCTAssertEqual(spend?.totalCNY, 1.95)

        // 只有生图、没有 token 行也应有花费（非 nil）
        let imageOnly = TrustPage.build(
            events: Array(events.dropFirst()), approvals: [], usage: .empty,
            now: now, timeZone: tz
        )
        XCTAssertEqual(imageOnly.spend?.totalCNY, 0.14)
        XCTAssertEqual(imageOnly.spend?.promptTokens, 0)

        // 没有任何 usage 行 → spend 为 nil，不给 ¥0.00 假数
        let noUsage = TrustPage.build(
            events: [assistant(1, "2026-12-28T09:00:00+08:00", turn: "t1", "纯聊天", kind: "chat")],
            approvals: [], usage: .empty, now: now, timeZone: tz
        )
        XCTAssertNil(noUsage.spend)
        XCTAssertTrue(noUsage.isEmpty)
    }

    func testSpendFollowsCurrentChatRoute() {
        let now = date("2026-12-28T15:00:00+08:00")
        let routes = ModelRoutes(
            chat: ModelRoute(model: ModelCatalog.deepSeekFlash.requestID, thinking: .low),
            nightly: ModelRoutes.defaults.nightly,
            heartbeat: ModelRoutes.defaults.heartbeat
        )
        let config = event(
            1, "2026-12-28T08:00:00+08:00", .system, source: .user,
            payload: SystemPayload(op: "config", key: "models", value: routes.json).json
        )
        let message = assistant(
            2, "2026-12-28T09:00:00+08:00", turn: "t1", "回复",
            kind: "chat", usage: TokenUsage(prompt: 100_000, completion: 10_000)
        )
        let page = TrustPage.build(
            events: [config, message], approvals: [], usage: .empty, now: now, timeZone: tz
        )
        // DeepSeek-Flash 快照：100k×0.50/1M + 10k×2.00/1M = 0.05 + 0.02 = 0.07
        XCTAssertEqual(page.spend?.tokenCNY, 0.07)
    }

    // MARK: - 3. 动作清单只含有副作用结果、不含只读

    func testActionsListOnlySideEffectResults() {
        let now = date("2026-12-28T15:00:00+08:00")
        var events: [LedgerEvent] = []
        // 只读 glob → 不进动作清单
        events += toolPair(
            callSeq: 1, resultSeq: 2, ts: "2026-12-28T09:00:00+08:00", turn: "t1",
            callID: "c_read", tool: "grep", effect: .read, summary: "找到 3 处"
        )
        // 写文件（带收据）
        events += toolPair(
            callSeq: 3, resultSeq: 4, ts: "2026-12-28T09:01:00+08:00", turn: "t1",
            callID: "c_write", tool: "write", effect: .write,
            summary: "已写入 ~/Desktop/note.md", receiptID: "rcpt_appr_1", approvalID: "appr_1"
        )
        // 连接器写：待批准
        events += toolPair(
            callSeq: 5, resultSeq: 6, ts: "2026-12-28T09:02:00+08:00", turn: "t1",
            callID: "c_mail", tool: "connector_call", effect: .external,
            status: .pendingApproval, summary: "发邮件给房东", approvalID: "appr_2"
        )
        // 生图（external + blob）
        events += toolPair(
            callSeq: 7, resultSeq: 8, ts: "2026-12-28T09:03:00+08:00", turn: "t1",
            callID: "c_img", tool: "generate_image", effect: .external,
            summary: "画好一张图"
        )
        // 失败的写 → 不进
        events += toolPair(
            callSeq: 9, resultSeq: 10, ts: "2026-12-28T09:04:00+08:00", turn: "t1",
            callID: "c_fail", tool: "edit", effect: .write,
            status: .error, summary: "没改成"
        )
        // pointer pin（工具标 read，但带 pointer 产物）→ 进
        events += toolPair(
            callSeq: 11, resultSeq: 12, ts: "2026-12-28T09:05:00+08:00", turn: "t1",
            callID: "c_ptr", tool: "pointer", effect: .read,
            summary: "记下出处", pointer: .object(["id": .string("p_1")])
        )

        let page = TrustPage.build(
            events: events, approvals: [], usage: .empty, now: now, timeZone: tz
        )
        XCTAssertEqual(page.actions.map(\.id), [4, 6, 8, 12])
        XCTAssertEqual(page.actions.map(\.toolLabel), ["写文件", "连接器操作", "画图", "做了件事"])
        XCTAssertEqual(page.actions[0].receiptID, "rcpt_appr_1")
        XCTAssertEqual(page.actions[0].approvalID, "appr_1")
        XCTAssertFalse(page.actions[0].pending)
        XCTAssertEqual(page.actions[1].approvalID, "appr_2")
        XCTAssertTrue(page.actions[1].pending)
        XCTAssertEqual(page.actions[0].summary, "已写入 ~/Desktop/note.md")
    }

    // MARK: - 4. 可撤清单只含待执行审批 / 生效时间盒 / 连接器写 scope

    func testRevocableListOnlyPendingApprovalsTimeBoxAndConnectorWrites() {
        let now = date("2026-12-28T15:00:00+08:00")
        let accessEvent = event(
            1, "2026-12-28T14:50:00+08:00", .system, source: .user,
            payload: SystemPayload(
                op: "config", key: "access",
                value: AccessConfig.timeBox(now: date("2026-12-28T14:50:00+08:00"), duration: 1_200).json
            ).json
        )
        let mailConnect = event(
            2, "2026-12-28T08:00:00+08:00", .system, source: .system,
            payload: SystemPayload(
                op: "connector", key: "connect",
                value: .object([
                    "connector": .string("mail"),
                    "scopes": .array([.string("mail.read"), .string("mail.write")]),
                ])
            ).json
        )
        let calendarReadOnly = event(
            3, "2026-12-28T08:00:00+08:00", .system, source: .system,
            payload: SystemPayload(
                op: "connector", key: "connect",
                value: .object([
                    "connector": .string("calendar"),
                    "scopes": .array([.string("calendar.read")]),
                ])
            ).json
        )
        let approvals = [
            approval("appr_wait", "write", requestedSeq: 4, expiresAt: "2026-12-28T15:20:00+08:00",
                     title: "写文件 · ~/Desktop/a.txt"),
            approval("appr_expired", "write", requestedSeq: 5, expiresAt: "2026-12-28T14:40:00+08:00"),
            approval("appr_ask", "ask", requestedSeq: 6, expiresAt: "2026-12-28T15:20:00+08:00",
                     title: "你更喜欢哪种茶？"),
            approval("appr_done", "connector_call", requestedSeq: 7,
                     status: .approved, expiresAt: "2026-12-28T15:20:00+08:00"),
        ]
        let events = [
            accessEvent, mailConnect, calendarReadOnly,
            event(4, "2026-12-28T15:00:00+08:00", .approval, source: .tool),
            event(5, "2026-12-28T14:30:00+08:00", .approval, source: .tool),
            event(6, "2026-12-28T15:00:00+08:00", .approval, source: .tool),
            event(7, "2026-12-28T15:00:00+08:00", .approval, source: .tool),
        ]
        let page = TrustPage.build(
            events: events, approvals: approvals, usage: .empty, now: now, timeZone: tz
        )
        XCTAssertEqual(page.pendingApprovals.map(\.id), ["appr_wait"])
        XCTAssertEqual(page.pendingApprovals[0].title, "写文件 · ~/Desktop/a.txt")
        XCTAssertEqual(page.pendingApprovals[0].timeLabel, "15:00")
        XCTAssertEqual(page.timeBox?.remainingMinutes, 10)
        XCTAssertEqual(page.timeBox?.untilLabel, "15:10")
        XCTAssertEqual(page.connectorWrites.map(\.id), ["mail"])
        XCTAssertEqual(page.connectorWrites.first?.name, "邮件")
        XCTAssertEqual(page.connectorWrites.first?.scopeTitles, ["代你发邮件"])
        XCTAssertFalse(page.isEmpty)

        // 时间盒到期后不再列为可撤；连接器写权限收回后也不再列
        let later = TrustPage.build(
            events: events + [
                event(
                    8, "2026-12-28T15:05:00+08:00", .system, source: .user,
                    payload: SystemPayload(
                        op: "connector", key: "revoke_scope",
                        value: .object(["connector": .string("mail"), "scope": .string("mail.write")])
                    ).json
                ),
            ],
            approvals: [], usage: .empty,
            now: date("2026-12-28T15:20:00+08:00"), timeZone: tz
        )
        XCTAssertNil(later.timeBox)
        XCTAssertTrue(later.connectorWrites.isEmpty)
        XCTAssertTrue(later.isEmpty)
    }

    // MARK: - 5. 空数据空态 / 确定性

    func testEmptyDataReturnsEmptyState() {
        let now = date("2026-12-28T15:00:00+08:00")
        let page = TrustPage.build(events: [], approvals: [], now: now, timeZone: tz)
        XCTAssertTrue(page.isEmpty)
        XCTAssertEqual(page.proactiveCount, 0)
        XCTAssertTrue(page.proactive.isEmpty)
        XCTAssertNil(page.spend)
        XCTAssertTrue(page.actions.isEmpty)
        XCTAssertTrue(page.pendingApprovals.isEmpty)
        XCTAssertNil(page.timeBox)
        XCTAssertTrue(page.connectorWrites.isEmpty)
        XCTAssertEqual(page.day, "2026-12-28")
        XCTAssertEqual(
            TrustPage.build(events: [], approvals: [], now: now, timeZone: tz),
            TrustPage.build(events: [], approvals: [], now: now, timeZone: tz)
        )
        // 只有只读工具结果与无 usage 的聊天，也算空
        let quiet = [
            assistant(1, "2026-12-28T09:00:00+08:00", turn: "t1", "嗯", kind: "chat"),
        ] + toolPair(
            callSeq: 2, resultSeq: 3, ts: "2026-12-28T09:01:00+08:00", turn: "t1",
            callID: "c1", tool: "read", effect: .read
        )
        let quietPage = TrustPage.build(events: quiet, approvals: [], now: now, timeZone: tz)
        XCTAssertTrue(quietPage.isEmpty)
        XCTAssertEqual(TrustPage.irreversibleNote, "已发出的邮件 / 已删除的内容不可撤，只留回执")
        XCTAssertEqual(ModelPricing.estimateNote, "估算 · 以账单为准")
    }
}
