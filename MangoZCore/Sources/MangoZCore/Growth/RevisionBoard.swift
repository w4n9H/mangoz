import Foundation

/// 投影行 `growth_proposals` 的读模型（P6 §8.2；P6.2 `Projector.growthProposals()` 返回）。
public struct ProjectedGrowthProposal: Equatable, Sendable {
    public var id: String
    public var tool: String
    public var args: JSONValue
    public var evidence: [Int64]
    /// `proposed | accepted | rejected | expired`
    public var status: String
    public var createdSeq: Int64
    public var decidedSeq: Int64?

    public init(
        id: String, tool: String, args: JSONValue = .object([:]), evidence: [Int64] = [],
        status: String = "proposed", createdSeq: Int64, decidedSeq: Int64? = nil
    ) {
        self.id = id
        self.tool = tool
        self.args = args
        self.evidence = evidence
        self.status = status
        self.createdSeq = createdSeq
        self.decidedSeq = decidedSeq
    }
}

/// 待审 / 修订历史卡片行。
public struct RevisionProposalRow: Equatable, Sendable {
    public var id: String
    public var tool: String
    /// 风格 / 程序 / 承诺 / 关系 / 用户模型
    public var label: String
    public var summary: String
    public var args: JSONValue
    public var evidence: [Int64]
    public var status: String
    public var createdSeq: Int64
    public var createdAt: String?
    public var decidedSeq: Int64?
    /// 拒绝 / 过期的原因（`user_rejected` / `expired` / `budget` / …）；接受为 nil。
    public var decidedReason: String?
    public var ageDays: Int
    /// 工具路径挂着的确认卡仍在 `requested`（界面显示「在对话里等你确认」、不重复给按钮）。
    public var hasOpenCard: Bool

    public init(
        id: String, tool: String, label: String, summary: String,
        args: JSONValue, evidence: [Int64], status: String,
        createdSeq: Int64, createdAt: String? = nil, decidedSeq: Int64? = nil,
        decidedReason: String? = nil, ageDays: Int = 0, hasOpenCard: Bool = false
    ) {
        self.id = id
        self.tool = tool
        self.label = label
        self.summary = summary
        self.args = args
        self.evidence = evidence
        self.status = status
        self.createdSeq = createdSeq
        self.createdAt = createdAt
        self.decidedSeq = decidedSeq
        self.decidedReason = decidedReason
        self.ageDays = ageDays
        self.hasOpenCard = hasOpenCard
    }
}

/// 叙事层「用户模型」页的待审 / 修订历史读模型（纯函数，从投影与账本现读现拼，不缓存不写库）。
public struct RevisionBoard: Equatable, Sendable {
    public static let historyLimit = 20

    public var isFrozen: Bool
    /// `status == proposed`，按 `createdSeq ASC`（同 seq 按 id）。
    public var pending: [RevisionProposalRow]
    /// `accepted / rejected / expired`，按 `decidedSeq DESC`（同 seq 按 id），最近 20 条。
    public var history: [RevisionProposalRow]
    /// 接受率 = accepted / 已决（accepted + rejected + expired；无已决提案时 nil，待审不计入）。仅 Core 有数，不上界面。
    public var acceptanceRate: Double?

    public var pendingCount: Int { pending.count }

    public init(
        isFrozen: Bool = false, pending: [RevisionProposalRow] = [],
        history: [RevisionProposalRow] = [], acceptanceRate: Double? = nil
    ) {
        self.isFrozen = isFrozen
        self.pending = pending
        self.history = history
        self.acceptanceRate = acceptanceRate
    }

    public static func label(for rawTool: String) -> String {
        let tool = ToolNames.canonical(rawTool)
        return switch tool {
        case "style_note": "风格"
        case "procedural_learn": "程序"
        case "prospective_add": "承诺"
        case "relationship_propose": "关系"
        case "user_model_propose": "用户模型"
        default: tool
        }
    }

    public static func summary(tool rawTool: String, args: JSONValue) -> String {
        let tool = ToolNames.canonical(rawTool)
        switch tool {
        case "style_note":
            let trait = args.string("trait", default: args.string("note"))
            return "记下一条默契：\(trait)"
        case "procedural_learn":
            return "学到一个做法：\(args.string("name"))"
        case "prospective_add":
            return "记住承诺：\(args.string("title"))"
        case "relationship_propose":
            return "记住关系：\(args.string("name"))"
        case "user_model_propose":
            return "记下关于你：\(args.string("topic"))"
        default:
            return tool
        }
    }

    public static func build(
        proposals: [ProjectedGrowthProposal],
        approvals: [ProjectedApproval],
        events: [LedgerEvent],
        now: Date,
        timeZone: TimeZone = .current
    ) -> RevisionBoard {
        var eventBySeq: [Int64: LedgerEvent] = [:]
        for event in events { eventBySeq[event.seq] = event }

        let openCardKeys = Set(
            approvals
                .filter { $0.status == "requested" }
                .map { "\($0.tool)|gp_\($0.callSeq)" }
        )

        func row(for proposal: ProjectedGrowthProposal) -> RevisionProposalRow {
            let createdEvent = eventBySeq[proposal.createdSeq]
            let createdDate = createdEvent.flatMap { Timestamp.parse($0.ts) }
            let ageDays: Int
            if let createdDate {
                ageDays = max(0, Int(now.timeIntervalSince(createdDate) / 86_400))
            } else {
                ageDays = 0
            }
            var decidedReason: String?
            if let decidedSeq = proposal.decidedSeq,
               let decidedEvent = events.first(where: {
                   $0.seq == decidedSeq && $0.type == .growth
                       && GrowthPayload(json: $0.payload).proposalID == proposal.id
               }) ?? eventBySeq[decidedSeq],
               decidedEvent.type == .growth {
                let payload = GrowthPayload(json: decidedEvent.payload)
                if payload.op == "reject" { decidedReason = payload.reason }
            }
            let hasOpenCard = proposal.status == "proposed"
                && openCardKeys.contains("\(proposal.tool)|\(proposal.id)")
            return RevisionProposalRow(
                id: proposal.id,
                tool: proposal.tool,
                label: label(for: proposal.tool),
                summary: summary(tool: proposal.tool, args: proposal.args),
                args: proposal.args,
                evidence: proposal.evidence,
                status: proposal.status,
                createdSeq: proposal.createdSeq,
                createdAt: createdEvent?.ts,
                decidedSeq: proposal.decidedSeq,
                decidedReason: decidedReason,
                ageDays: ageDays,
                hasOpenCard: hasOpenCard
            )
        }

        let pending = proposals
            .filter { $0.status == "proposed" }
            .sorted { lhs, rhs in
                if lhs.createdSeq != rhs.createdSeq { return lhs.createdSeq < rhs.createdSeq }
                return lhs.id < rhs.id
            }
            .map(row)
        let history = proposals
            .filter { ["accepted", "rejected", "expired"].contains($0.status) }
            .sorted { lhs, rhs in
                let ld = lhs.decidedSeq ?? -1
                let rd = rhs.decidedSeq ?? -1
                if ld != rd { return ld > rd }
                return lhs.id < rhs.id
            }
            .prefix(historyLimit)
            .map(row)
        let decided = proposals.filter { ["accepted", "rejected", "expired"].contains($0.status) }
        let accepted = decided.filter { $0.status == "accepted" }.count
        let rate = decided.isEmpty ? nil : Double(accepted) / Double(decided.count)
        return RevisionBoard(
            isFrozen: RevisionState.isFrozen(events: events),
            pending: pending,
            history: Array(history),
            acceptanceRate: rate
        )
    }
}

/// 7 天提案过期判定（纯函数；P6.4 的 `GrowthActions.sweepExpired` 按结果写 `growth(reject, reason:"expired")`）。
public enum RevisionSweep {
    public static let expiredProposalDays = 7

    /// `status == proposed` 且 `created_seq` 对应事件 ts + 7×24h ≤ now → 过期；
    /// 返回按 `createdSeq ASC`（同 seq 按 id）的 proposal id。created_seq 缺事件 → 跳过。
    public static func expiredIDs(
        proposals: [ProjectedGrowthProposal],
        createdEventTs: [Int64: Date],
        now: Date
    ) -> [String] {
        proposals
            .filter { $0.status == "proposed" }
            .sorted { lhs, rhs in
                if lhs.createdSeq != rhs.createdSeq { return lhs.createdSeq < rhs.createdSeq }
                return lhs.id < rhs.id
            }
            .compactMap { proposal in
                guard let created = createdEventTs[proposal.createdSeq] else { return nil }
                let deadline = created.addingTimeInterval(Double(expiredProposalDays) * 86_400)
                return deadline <= now ? proposal.id : nil
            }
    }
}
