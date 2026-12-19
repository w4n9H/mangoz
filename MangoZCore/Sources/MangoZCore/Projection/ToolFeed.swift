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

    public init(
        seq: Int64, tool: String, title: String, status: ToolResultStatus,
        content: String, summary: String, message: String? = nil,
        blob: BlobRef? = nil, approvalID: String? = nil, argsText: String = ""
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

/// 时间流一项：消息 / 工具折叠行 / 卡（按事件 seq 交错）。
public enum ToolFeedItem: Equatable, Sendable {
    case message(ProjectedMessage)
    case tool(ToolFeedRow)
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
        let summary = payload.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = payload.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // 出卡 / 拒绝 / 失败时没有正常摘要：优先用 summary（卡标题）或 message 一句话
        if payload.status == .pendingApproval || payload.status == .pendingAnswer {
            if !summary.isEmpty { return summary }
            return tool
        }
        switch tool {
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
        case "shell.run":
            let command = args.string("command")
            let stamp = summary == "exit 0" ? "" : summary
            return joined("跑了 \(command)", stamp.isEmpty ? nil : stamp)
        case "job.start":
            if !summary.isEmpty { return summary }
            let command = args.string("command")
            return command.isEmpty ? "起了后台任务" : "起了后台任务 · \(command)"
        case "job.status", "job.cancel", "web.fetch", "ask",
             "ledger.read", "narrative.recall", "narrative.project", "pointer":
            if !summary.isEmpty { return summary }
            return message.isEmpty ? tool : message
        case "web.search":
            let query = args.string("query")
            return joined("搜了 \(query)", summary.isEmpty ? nil : summary)
        case "generate_image":
            if !summary.isEmpty { return summary }
            let meta = payload.meta
            let width = meta?["width"]?.intValue.map(String.init) ?? ""
            let height = meta?["height"]?.intValue.map(String.init) ?? ""
            if !width.isEmpty, !height.isEmpty { return "画好一张图 · \(width)×\(height)" }
            return "画好一张图"
        default:
            if !summary.isEmpty { return summary }
            return message.isEmpty ? tool : message
        }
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
        for row in rows(events: events) {
            add(row.seq, 1, .tool(row))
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
