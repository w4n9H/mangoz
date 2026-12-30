import Foundation

/// M 面板时间流的一条工具折叠行（P3.7）：由账本 `tool_call` + `tool_result` 折出，只读投影。
///
/// 行文字 `title` 取「动作 + 参数 + 摘要」的固定口径（见 `title(...)`）：
/// `读了 README.md · 120 行`、`找了 *.swift · 找到 3 个文件`、`跑了 ls -la`、`画好一张图 · 1024×1024`。
/// 出卡（`pending_approval` / `pending_answer`）那步用 `summary`（卡标题）当行文字。
/// 失败 / denied / timeout 用 `failed` 标琥珀色并带 `message` 一句话。
public struct ToolFeedRow: Equatable, Sendable {
    /// `tool_result` 事件的 seq（时间流排序 / 视图 id）
    public let seq: Int64
    public let tool: String
    public let title: String
    public let status: ToolResultStatus
    public let content: String
    public let summary: String
    public let message: String?
    public let blob: BlobRef?
    public let approvalID: String?
    public let argsText: String
    /// P3.8：账本里已有 `tool_call`、还没有 `tool_result`（进行中的调用，标题带「· 进行中」）
    public let inFlight: Bool

    public init(
        seq: Int64, tool: String, title: String, status: ToolResultStatus,
        content: String, summary: String, message: String? = nil,
        blob: BlobRef? = nil, approvalID: String? = nil, argsText: String = "",
        inFlight: Bool = false
    ) {
        self.seq = seq
        self.tool = tool
        self.title = title
        self.status = status
        self.content = content
        self.summary = summary
        self.message = message
        self.blob = blob
        self.approvalID = approvalID
        self.argsText = argsText
        self.inFlight = inFlight
    }

    /// 失败 / 拒绝 / 超时 → 琥珀色一句话（`message`）。
    public var failed: Bool {
        status == .error || status == .denied || status == .timeout
    }

    /// 挂起等确认 / 等回答（还没执行）。
    public var isPending: Bool {
        status == .pendingApproval || status == .pendingAnswer
    }

    /// 展开后看到的详情：参数 + 结果内容（长文在视图中折叠）。
    public var detailText: String {
        var parts: [String] = []
        if !argsText.isEmpty, argsText != "{}" {
            parts.append("参数：\(argsText)")
        }
        if !content.isEmpty {
            parts.append("结果：\(content)")
        }
        if let message, !message.isEmpty, !content.contains(message) {
            parts.append("说明：\(message)")
        }
        return parts.joined(separator: "\n")
    }
}

/// M 面板的一张审批 / 问询卡（只读投影 + 两个结论时间）。
public struct ToolFeedCard: Equatable, Sendable {
    public let id: String
    public let approval: ProjectedApproval
    /// 出卡时间 `hh:mm`（取 `approval(requested)` 事件 ts）
    public let requestedAt: String
    /// 结论时间 `hh:mm`（approved / rejected / expired / answered 事件 ts；未决 nil）
    public let decidedAt: String?

    public init(
        id: String, approval: ProjectedApproval, requestedAt: String, decidedAt: String?
    ) {
        self.id = id
        self.approval = approval
        self.requestedAt = requestedAt
        self.decidedAt = decidedAt
    }

    public var isPending: Bool { approval.status == ApprovalStatus.requested.rawValue }
    public var isAsk: Bool { approval.tool == "ask" }
}

/// 一个回合的「工作账单」（P3.8）：M 时间流里每个有工具调用的回合只留一行工作行，点开独立弹窗看这里。
public struct TurnBill: Equatable, Sendable {
    public let turn: String
    /// 思考次数 = 本回合模型请求步数（`assistant_message.thinking_count`；出卡即停 / 取消 / 旧账本为 nil）
    public let thinkingCount: Int?
    /// 工具调用数 = 该回合账本 `tool_call` 条数（含进行中 / 已取消）
    public let toolCount: Int
    /// 失败数 = error / denied / timeout（`cancelled` 计调用不计失败）
    public let failedCount: Int
    public let rows: [ToolFeedRow]
    /// 时间流排序用：本回合最后一个工具事件（tool_call / tool_result）的 seq
    public let seq: Int64
    /// 回合首尾事件时间（ISO 原文）
    public let startedAt: String
    public let endedAt: String

    public init(
        turn: String, thinkingCount: Int?, toolCount: Int, failedCount: Int,
        rows: [ToolFeedRow], seq: Int64, startedAt: String, endedAt: String
    ) {
        self.turn = turn
        self.thinkingCount = thinkingCount
        self.toolCount = toolCount
        self.failedCount = failedCount
        self.rows = rows
        self.seq = seq
        self.startedAt = startedAt
        self.endedAt = endedAt
    }

    public var hasFailure: Bool { failedCount > 0 }
}

/// 时间流一项：消息 / 工作行（账单）/ 卡（按事件 seq 交错）。
public enum ToolFeedItem: Equatable, Sendable {
    case message(ProjectedMessage)
    case bill(TurnBill)
    case card(ToolFeedCard)
}

/// S 小窗「等你确认」摘要：未决卡张数 + 最早到期那张的标题与 id。
public struct PendingSummary: Equatable, Sendable {
    public let count: Int
    public let title: String
    public let earliestID: String

    public init(count: Int, title: String, earliestID: String) {
        self.count = count
        self.title = title
        self.earliestID = earliestID
    }
}

/// 账本事件 → M 时间流 / S 待确认（P3.7 纯函数，无 SwiftUI / AppKit 依赖）。
public enum ToolFeed {
    // MARK: - 折叠行

    /// 扫 `tool_result` 事件（按 seq 升序），每行回查对应 `tool_call` 的 `args` 生成标题。
    public static func rows(events: [LedgerEvent]) -> [ToolFeedRow] {
        var calls: [Int64: ToolCallPayload] = [:]
        var callsByID: [String: ToolCallPayload] = [:]
        for event in events where event.type == .toolCall {
            let payload = ToolCallPayload(json: event.payload)
            calls[event.seq] = payload
            if !payload.callID.isEmpty { callsByID[payload.callID] = payload }
        }
        var rows: [ToolFeedRow] = []
        for event in events.sorted(by: { $0.seq < $1.seq }) where event.type == .toolResult {
            let payload = ToolResultPayload(json: event.payload)
            var call = event.originSeq.flatMap { calls[$0] }
            if call == nil, !payload.callID.isEmpty { call = callsByID[payload.callID] }
            let args = call?.args ?? .object([:])
            let argsText = jsonText(args)
            let title = title(
                tool: payload.tool, args: args, payload: payload
            )
            rows.append(ToolFeedRow(
                seq: event.seq, tool: payload.tool, title: title, status: payload.status,
                content: payload.content, summary: payload.summary,
                message: payload.message, blob: payload.blob,
                approvalID: payload.approval, argsText: argsText
            ))
        }
        return rows
    }

    /// 折叠行文字（固定口径；未知工具回退 summary / 工具名）。
    static func title(tool: String, args: JSONValue, payload: ToolResultPayload) -> String {
        title(
            tool: tool, args: args, summary: payload.summary, message: payload.message,
            status: payload.status, meta: payload.meta, receiptID: payload.receiptID
        )
    }

    static func title(
        tool rawTool: String, args: JSONValue, summary rawSummary: String, message rawMessage: String?,
        status: ToolResultStatus, meta: JSONValue?, receiptID: String? = nil
    ) -> String {
        let tool = ToolNames.canonical(rawTool)
        let summary = rawSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = rawMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // 出卡 / 拒绝 / 失败时没有正常摘要：优先用 summary（卡标题）或 message 一句话
        if status == .pendingApproval || status == .pendingAnswer {
            if !summary.isEmpty { return summary }
            return tool
        }
        // P6 §9.6：修订 / 技能工具的失败 / 冻结拦截行用 message（琥珀）
        if status == .error || status == .denied || status == .timeout, !message.isEmpty {
            switch tool {
            case "style_note", "procedural_learn", "question_ask", "prospective_add",
                 "relationship_propose", "user_model_propose", "memory_merge",
                 "growth_freeze", "skill_load":
                return message
            default:
                break
            }
        }
        switch tool {
        case "style_note":
            let trait = args.string("trait", default: args.string("note"))
            if !trait.isEmpty { return "记下默契：\(trait)" }
            return summary.isEmpty ? "记下默契" : summary
        case "procedural_learn":
            let name = args.string("name")
            if !name.isEmpty { return "学到一个做法：\(name)" }
            return summary.isEmpty ? "学到一个做法" : summary
        case "question_ask":
            if !summary.isEmpty { return summary }
            let question = args.string("question")
            return question.isEmpty ? tool : question
        case "prospective_add":
            let title = args.string("title")
            if !title.isEmpty { return "记住承诺：\(title)" }
            return summary.isEmpty ? "记住承诺" : summary
        case "relationship_propose":
            let name = args.string("name")
            if !name.isEmpty { return "记住关系：\(name)" }
            return summary.isEmpty ? "记住关系" : summary
        case "user_model_propose":
            let topic = args.string("topic")
            if !topic.isEmpty { return "记下关于你：\(topic)" }
            return summary.isEmpty ? "记下关于你" : summary
        case "memory_merge":
            let topic = args.string("topic")
            if !topic.isEmpty { return "合并记忆：\(topic)" }
            return summary.isEmpty ? "合并记忆" : summary
        case "growth_freeze":
            if !summary.isEmpty { return summary }
            return args.bool("frozen") ? "冻结成长" : "解冻成长"
        case "skill_load":
            let name = args.string("name")
            if !name.isEmpty { return "读了技能 \(name)" }
            return summary.isEmpty ? "读了技能" : summary
        case "read":
            let path = args.string("path")
            let stamp = stripPrefix(summary, "读了 ")
            return joined("读了 \(path)", stamp.isEmpty ? nil : stamp)
        case "glob":
            let pattern = args.string("pattern").isEmpty ? args.string("path") : args.string("pattern")
            return joined("找了 \(pattern)", summary.isEmpty ? nil : summary)
        case "grep":
            let pattern = args.string("pattern")
            return joined("搜了 \(pattern)", summary.isEmpty ? nil : summary)
        case "write":
            let path = args.string("path")
            return joined("写了 \(path)", summary.isEmpty ? nil : summary)
        case "edit":
            let path = args.string("path")
            return joined("改了 \(path)", summary.isEmpty ? nil : summary)
        case "trash":
            let path = args.string("path")
            return joined("扔了 \(path)", summary.isEmpty ? nil : summary)
        case "shell_run":
            let command = args.string("command")
            let stamp = summary == "exit 0" ? "" : summary
            return joined("跑了 \(command)", stamp.isEmpty ? nil : stamp)
        case "job":
            // P7.6 合并后的后台任务工具（旧账本里的 job_start / job_status / job_cancel 仍走下面的分支）
            switch args.string("action") {
            case "start":
                if !summary.isEmpty { return summary }
                let command = args.string("command")
                return command.isEmpty ? "起了后台任务" : "起了后台任务 · \(command)"
            case "cancel":
                if !summary.isEmpty { return summary }
                return message.isEmpty ? "终止了后台任务" : message
            default:
                if !summary.isEmpty { return summary }
                return message.isEmpty ? "查了后台任务" : message
            }
        case "job_start":
            if !summary.isEmpty { return summary }
            let command = args.string("command")
            return command.isEmpty ? "起了后台任务" : "起了后台任务 · \(command)"
        case "job_status", "job_cancel", "web_fetch", "ask",
             "ledger_read", "narrative_recall", "narrative_project", "narrative_read", "pointer":
            if !summary.isEmpty { return summary }
            return message.isEmpty ? tool : message
        case "web_search":
            let query = args.string("query")
            return joined("搜了 \(query)", summary.isEmpty ? nil : summary)
        case "generate_image":
            if !summary.isEmpty { return summary }
            let width = meta?["width"]?.intValue.map(String.init) ?? ""
            let height = meta?["height"]?.intValue.map(String.init) ?? ""
            if !width.isEmpty, !height.isEmpty { return "画好一张图 · \(width)×\(height)" }
            return "画好一张图"
        case "connector_list":
            return "看了连接器"
        case "connector_call":
            if status == .error || status == .denied || status == .timeout {
                return message.isEmpty ? "连接器：调用失败" : "连接器：\(message)"
            }
            let connector = args.string("connector")
            let action = args.string("tool")
            if connector == "mail", action == "mail.send" {
                if let receiptID, !receiptID.isEmpty { return "发了邮件（回执 \(receiptID)）" }
                return "发了邮件"
            }
            if connector == "calendar", action == "calendar.create_event" || action == "calendar.delete_event" {
                if let receiptID, !receiptID.isEmpty { return "改了日历（回执 \(receiptID)）" }
                return "改了日历"
            }
            switch connector {
            case "calendar": return "查了日历"
            case "mail": return "查了邮件"
            default: return summary.isEmpty ? "用了连接器" : summary
            }
        case "connector_subscribe":
            let connector = args.string("connector")
            let eventID = args.string("event")
            if let manifest = ConnectorManifests.manifest(id: connector),
               let event = manifest.events.first(where: { $0.id == eventID }) {
                return event.subscribeSummary ?? "订阅了\(event.title)"
            }
            return "订阅了事件"
        default:
            if !summary.isEmpty { return summary }
            return message.isEmpty ? tool : message
        }
    }

    // MARK: - 工作账单（P3.8）

    /// 某回合的工作账单（无工具调用的回合返回 nil）：工具调用明细按 `tool_call` 顺序给出，
    /// 已落 `tool_call` 但还没 `tool_result` 的行 `inFlight = true`（标题带「· 进行中」）。
    public static func bill(turn: String, events: [LedgerEvent]) -> TurnBill? {
        let turnEvents = events.filter { $0.turn == turn }.sorted { $0.seq < $1.seq }
        guard !turnEvents.isEmpty else { return nil }
        let callEvents = turnEvents.filter { $0.type == .toolCall }
        guard !callEvents.isEmpty else { return nil }

        var pendingResults = turnEvents.filter { $0.type == .toolResult }
        var rows: [ToolFeedRow] = []
        var lastToolSeq: Int64 = 0

        for event in callEvents {
            let call = ToolCallPayload(json: event.payload)
            let argsText = jsonText(call.args)
            lastToolSeq = max(lastToolSeq, event.seq)
            if let (resultEvent, payload) = takeResult(
                forCallSeq: event.seq, callID: call.callID, from: &pendingResults
            ) {
                lastToolSeq = max(lastToolSeq, resultEvent.seq)
                let title = title(tool: payload.tool, args: call.args, payload: payload)
                rows.append(ToolFeedRow(
                    seq: resultEvent.seq, tool: payload.tool, title: title, status: payload.status,
                    content: payload.content, summary: payload.summary,
                    message: payload.message, blob: payload.blob,
                    approvalID: payload.approval, argsText: argsText
                ))
            } else {
                let base = title(
                    tool: call.tool, args: call.args, summary: "", message: nil,
                    status: .ok, meta: nil, receiptID: nil
                )
                rows.append(ToolFeedRow(
                    seq: event.seq, tool: call.tool, title: base + " · 进行中",
                    status: .ok, content: "", summary: "", argsText: argsText,
                    inFlight: true
                ))
            }
        }

        let assistant = turnEvents.last { $0.type == .assistantMessage }
        let thinking = assistant.flatMap { event -> Int? in
            let payload = AssistantMessagePayload(json: event.payload)
            guard let value = payload.thinkingCount, value > 0 else { return nil }
            return value
        }
        return TurnBill(
            turn: turn,
            thinkingCount: thinking,
            toolCount: callEvents.count,
            failedCount: rows.filter(\.failed).count,
            rows: rows,
            seq: lastToolSeq,
            startedAt: turnEvents.first?.ts ?? "",
            endedAt: turnEvents.last?.ts ?? ""
        )
    }

    /// 全部有工具调用的回合账单（按时间流位置升序）。
    public static func bills(events: [LedgerEvent]) -> [TurnBill] {
        var seen = Set<String>()
        var turns: [String] = []
        for event in events where event.type == .toolCall {
            guard let turn = event.turn, !turn.isEmpty, !seen.contains(turn) else { continue }
            seen.insert(turn)
            turns.append(turn)
        }
        return turns.compactMap { bill(turn: $0, events: events) }.sorted { $0.seq < $1.seq }
    }

    private static func takeResult(
        forCallSeq callSeq: Int64,
        callID: String,
        from pending: inout [LedgerEvent]
    ) -> (LedgerEvent, ToolResultPayload)? {
        if let index = pending.firstIndex(where: { $0.originSeq == callSeq }) {
            let event = pending.remove(at: index)
            return (event, ToolResultPayload(json: event.payload))
        }
        if !callID.isEmpty,
           let index = pending.firstIndex(where: {
               ToolResultPayload(json: $0.payload).callID == callID
           }) {
            let event = pending.remove(at: index)
            return (event, ToolResultPayload(json: event.payload))
        }
        return nil
    }

    // MARK: - 卡

    /// 投影里的卡 + 账本里该卡的出卡 / 结论事件时间（`hh:mm`）。
    public static func card(for approval: ProjectedApproval, events: [LedgerEvent]) -> ToolFeedCard {
        var requestedTS: String?
        var decidedTS: String?
        for event in events where event.type == .approval {
            let payload = ApprovalPayload(json: event.payload)
            guard payload.id == approval.id else { continue }
            if payload.status == .requested {
                if requestedTS == nil { requestedTS = event.ts }
            } else {
                decidedTS = event.ts
            }
        }
        if approval.status != ApprovalStatus.requested.rawValue, decidedTS == nil {
            decidedTS = events.last {
                $0.type == .approval && ApprovalPayload(json: $0.payload).id == approval.id
            }?.ts
        }
        let isPending = approval.status == ApprovalStatus.requested.rawValue
        return ToolFeedCard(
            id: approval.id,
            approval: approval,
            requestedAt: requestedTS.map { TimeText.hhmm(fromISO: $0) } ?? "",
            decidedAt: isPending ? nil : decidedTS.map { TimeText.hhmm(fromISO: $0) }
        )
    }

    // MARK: - 时间流

    /// 消息 + 工具折叠行 + 卡按 seq 合并（消息 → 工具行 → 卡 同 seq 时按此序）。
    public static func items(
        events: [LedgerEvent],
        messages: [ProjectedMessage],
        approvals: [ProjectedApproval]
    ) -> [ToolFeedItem] {
        items(events: events, messages: messages, approvals: approvals, bills: bills(events: events))
    }

    /// 同上，账单由调用方预先折好（窗口化刷新只给一段事件时避免重复扫描）。
    public static func items(
        events: [LedgerEvent],
        messages: [ProjectedMessage],
        approvals: [ProjectedApproval],
        bills: [TurnBill]
    ) -> [ToolFeedItem] {
        struct Entry {
            let seq: Int64
            let priority: Int
            let order: Int
            let item: ToolFeedItem
        }
        var entries: [Entry] = []
        var order = 0
        func add(_ seq: Int64, _ priority: Int, _ item: ToolFeedItem) {
            entries.append(Entry(seq: seq, priority: priority, order: order, item: item))
            order += 1
        }
        for message in messages {
            add(message.seq, 0, .message(message))
        }
        for bill in bills {
            add(bill.seq, 1, .bill(bill))
        }
        for approval in approvals {
            add(approval.requestedSeq, 2, .card(card(for: approval, events: events)))
        }
        entries.sort {
            if $0.seq != $1.seq { return $0.seq < $1.seq }
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.order < $1.order
        }
        return entries.map(\.item)
    }

    // MARK: - 生图缩略图

    /// 每回合成功生成的图片 blob（按 turn 分组，M 对话气泡据此在回复下方显示缩略图）。
    public static func generatedImages(events: [LedgerEvent]) -> [String: [BlobRef]] {
        var out: [String: [BlobRef]] = [:]
        for event in events.sorted(by: { $0.seq < $1.seq }) where event.type == .toolResult {
            let payload = ToolResultPayload(json: event.payload)
            guard payload.tool == "generate_image", payload.status == .ok,
                  let blob = payload.blob, let turn = event.turn, !turn.isEmpty
            else { continue }
            out[turn, default: []].append(blob)
        }
        return out
    }

    // MARK: - S 待确认摘要

    /// 未决卡张数 + 最早到期那张（`expires_at` 最早；全无未决返回 nil）。
    public static func pendingSummary(from approvals: [ProjectedApproval]) -> PendingSummary? {
        let pending = approvals.filter { $0.status == ApprovalStatus.requested.rawValue }
        guard !pending.isEmpty else { return nil }
        let earliest = pending.min {
            let lhs = Timestamp.parse($0.expiresAt) ?? .distantFuture
            let rhs = Timestamp.parse($1.expiresAt) ?? .distantFuture
            if lhs != rhs { return lhs < rhs }
            return $0.requestedSeq < $1.requestedSeq
        } ?? pending[0]
        return PendingSummary(
            count: pending.count,
            title: earliest.preview.title,
            earliestID: earliest.id
        )
    }

    // MARK: - 内部

    private static func stripPrefix(_ text: String, _ prefix: String) -> String {
        guard text.hasPrefix(prefix) else { return text }
        return String(text.dropFirst(prefix.count))
    }

    private static func joined(_ head: String, _ tail: String?) -> String {
        guard let tail, !tail.isEmpty else { return head }
        return "\(head) · \(tail)"
    }

    private static func jsonText(_ value: JSONValue) -> String {
        (try? LedgerCodec.encodePayloadText(value)) ?? ""
    }
}
