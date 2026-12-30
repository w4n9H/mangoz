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
        case "procedural_learn": "习惯"
        case "procedural_edit": "习惯"
        case "prospective_add": "承诺"
        case "relationship_propose": "关系"
        case "user_model_propose": "用户模型"
        case "memory_merge": "用户模型"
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
        case "procedural_edit":
            return "改了一个习惯：\(args.string("name"))"
        case "prospective_add":
            return "记住承诺：\(args.string("title"))"
        case "relationship_propose":
            return "记住关系：\(args.string("name"))"
        case "user_model_propose":
            return "记下关于你：\(args.string("topic"))"
        case "memory_merge":
            let count = (args["ids"]?.arrayValue ?? []).count
            return "合并 \(count) 条关于你的记忆：\(args.string("topic"))"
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
        eventBySeq.reserveCapacity(events.count)
        for event in events { eventBySeq[event.seq] = event }
        return buildCore(
            proposals: proposals,
            approvals: approvals,
            createdEvent: { eventBySeq[$0] },
            decidedEvent: { proposal in
                guard let decidedSeq = proposal.decidedSeq else { return nil }
                if let match = events.first(where: {
                    $0.seq == decidedSeq && $0.type == .growth
                        && GrowthPayload(json: $0.payload).proposalID == proposal.id
                }) {
                    return match
                }
                return eventBySeq[decidedSeq]
            },
            isFrozen: RevisionState.isFrozen(events: events),
            now: now,
            timeZone: timeZone
        )
    }

    /// 投影直查版（P10.5）：只按提案的 `createdSeq` / `decidedSeq` 取事件，冻结状态走投影查询，不扫全量账本。
    public static func build(
        proposals: [ProjectedGrowthProposal],
        approvals: [ProjectedApproval],
        projector: Projector,
        now: Date,
        timeZone: TimeZone = .current
    ) -> RevisionBoard {
        var seqs: [Int64] = []
        seqs.reserveCapacity(proposals.count * 2)
        for proposal in proposals {
            seqs.append(proposal.createdSeq)
            if let decidedSeq = proposal.decidedSeq { seqs.append(decidedSeq) }
        }
        let projected = (try? projector.events(seqs: seqs)) ?? [:]
        var eventBySeq: [Int64: LedgerEvent] = [:]
        for (seq, event) in projected {
            if let ledgerEvent = event.ledgerEvent() { eventBySeq[seq] = ledgerEvent }
        }
        let frozen = (try? RevisionState.isFrozen(projector: projector)) ?? false
        return buildCore(
            proposals: proposals,
            approvals: approvals,
            createdEvent: { eventBySeq[$0] },
            decidedEvent: { proposal in
                proposal.decidedSeq.flatMap { eventBySeq[$0] }
            },
            isFrozen: frozen,
            now: now,
            timeZone: timeZone
        )
    }

    private static func buildCore(
        proposals: [ProjectedGrowthProposal],
        approvals: [ProjectedApproval],
        createdEvent: (Int64) -> LedgerEvent?,
        decidedEvent: (ProjectedGrowthProposal) -> LedgerEvent?,
        isFrozen: Bool,
        now: Date,
        timeZone: TimeZone
    ) -> RevisionBoard {
        let openCardKeys = Set(
            approvals
                .filter { $0.status == "requested" }
                .map { "\($0.tool)|gp_\($0.callSeq)" }
        )

        func row(for proposal: ProjectedGrowthProposal) -> RevisionProposalRow {
            let created = createdEvent(proposal.createdSeq)
            let createdDate = created.flatMap { Timestamp.parse($0.ts) }
            let ageDays: Int
            if let createdDate {
                ageDays = max(0, Int(now.timeIntervalSince(createdDate) / 86_400))
            } else {
                ageDays = 0
            }
            var decidedReason: String?
            if let decided = decidedEvent(proposal), decided.type == .growth {
                let payload = GrowthPayload(json: decided.payload)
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
                createdAt: created?.ts,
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
            isFrozen: isFrozen,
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
