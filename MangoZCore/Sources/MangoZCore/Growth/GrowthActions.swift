import Foundation

/// 修订写入的统一封装错误（`ToolExecutor` / 叙事层 / 测试映射成提示）。
public enum GrowthActionError: Error, Equatable, Sendable, CustomStringConvertible {
    case frozen
    case budgetExhausted
    case invalidProposal(GrowthGateError)
    case notProposed(String)
    case alreadyDecided(String)
    case hasOpenCard(String)
    /// P7.5：能力档关修订工具（W1–W3）时面板不接受 / 生效
    case capabilityDisabled(String)

    public var description: String {
        switch self {
        case .frozen:
            return "成长已冻结：先解冻才能修订"
        case .budgetExhausted:
            return "这周的自动修订用完了（最多 3 条 / ISO 周）"
        case .invalidProposal(let error):
            return "提案不合法：\(error)"
        case .notProposed(let id):
            return "找不到待审提案：\(id)"
        case .alreadyDecided(let status):
            return "提案已有结论（\(status)），不重复写"
        case .hasOpenCard(let id):
            return "提案 \(id) 正在对话里等你确认，先在卡上决定"
        case .capabilityDisabled(let stage):
            return "这一周这项还关着（狗粮阶段 \(stage)）：修订工具未开"
        }
    }
}

/// 一次修订动作的结果（`events` = 本次新写入的 growth 事件，按写入顺序）。
public struct GrowthActionResult: Equatable, Sendable {
    public let proposalID: String
    public let status: String
    public let applied: Bool
    public let events: [LedgerEvent]

    public init(proposalID: String, status: String, applied: Bool, events: [LedgerEvent] = []) {
        self.proposalID = proposalID
        self.status = status
        self.applied = applied
        self.events = events
    }
}

/// 所有修订写入的统一封装（P6.4 §5.6）：自动修订 / 确认提案 / 面板决定 / 冻结解冻 / 7 天过期扫描。
/// 预算与冻结一律以 `GrowthGate` 读账本事件为准；`UsageMeter` 可选同步计数。
public actor GrowthActions {
    private let writer: LedgerWriter
    private let reader: LedgerReader
    private let projector: Projector
    private let clock: Clock
    private let idGen: IDGen
    private let timeZone: TimeZone
    private let usageMeter: UsageMeter?

    public init(
        writer: LedgerWriter,
        reader: LedgerReader,
        projector: Projector,
        clock: Clock = SystemClock(),
        idGen: IDGen = IDGen(),
        timeZone: TimeZone = .current,
        usageMeter: UsageMeter? = nil
    ) {
        self.writer = writer
        self.reader = reader
        self.projector = projector
        self.clock = clock
        self.idGen = idGen
        self.timeZone = timeZone
        self.usageMeter = usageMeter
    }

    // MARK: - 自动修订（style_note / procedural_learn）

    /// 自动工具：冻结 / 证据 / 周预算校验 → 成功写 `propose` + `apply`；
    /// 超预算写 `propose` + `reject(reason:"budget")` 并抛 `.budgetExhausted`（零生效）。
    @discardableResult
    public func recordAuto(
        tool: String,
        args: JSONValue,
        evidence: [Int64],
        turn: String? = nil,
        source: EventSource = .assistant
    ) async throws -> GrowthActionResult {
        guard GrowthGate.autoRevisionToolNames.contains(tool) else {
            throw GrowthActionError.invalidProposal(.invalidArgs("不是自动修订工具：\(tool)"))
        }
        if try RevisionState.isFrozen(projector: projector) {
            throw mapGate(.frozen)
        }
        if let error = try proposalError(tool: tool, args: args, evidence: evidence) {
            throw mapGate(error)
        }
        var overBudget = try autoRevisionOverBudget(now: clock.now())
        if !overBudget, let usageMeter {
            overBudget = !(await usageMeter.tryConsume(UsageMeter.autoRevisionKind))
        }
        let proposalID = idGen.entityID(prefix: "gp_")
        let propose = try await writer.appendGrowth(
            op: "propose", tool: tool, proposalID: proposalID,
            args: args, evidence: evidence, source: source
        )
        try projector.apply(propose)
        if overBudget {
            let reject = try await writer.appendGrowth(
                op: "reject", tool: tool, proposalID: proposalID,
                args: args, evidence: evidence, reason: "budget", source: source
            )
            try projector.apply(reject)
            throw GrowthActionError.budgetExhausted
        }
        let apply = try await writer.appendGrowth(
            op: "apply", tool: tool, proposalID: proposalID,
            args: args, evidence: evidence, source: source
        )
        try projector.apply(apply)
        return GrowthActionResult(
            proposalID: proposalID, status: "accepted", applied: true,
            events: [propose, apply]
        )
    }

    // MARK: - 确认型提案（只 propose；出卡 / 批准在 ToolExecutor）

    @discardableResult
    public func recordConfirmedProposal(
        tool: String,
        args: JSONValue,
        evidence: [Int64],
        callSeq: Int64,
        turn: String? = nil
    ) async throws -> GrowthActionResult {
        guard GrowthGate.confirmToolNames.contains(tool) else {
            throw GrowthActionError.invalidProposal(.invalidArgs("不是确认型修订工具：\(tool)"))
        }
        if try RevisionState.isFrozen(projector: projector) {
            throw mapGate(.frozen)
        }
        if let error = try proposalError(tool: tool, args: args, evidence: evidence) {
            throw mapGate(error)
        }
        let proposalID = GrowthGate.proposalID(callSeq: callSeq)
        let propose = try await writer.appendGrowth(
            op: "propose", tool: tool, proposalID: proposalID,
            args: args, evidence: evidence, source: .assistant
        )
        try projector.apply(propose)
        return GrowthActionResult(
            proposalID: proposalID, status: "proposed", applied: false, events: [propose]
        )
    }

    /// 批准回放：只接受 `proposed` → 自动类先查周预算（超则 reject(budget) 并抛）→ `apply`。
    @discardableResult
    public func applyConfirmed(
        proposalID: String,
        callSeq: Int64? = nil,
        source: EventSource = .user
    ) async throws -> GrowthActionResult {
        // P7.5：修订工具只在 W4 / steady 开放；W1–W3 面板决定（接受 / 拒绝）一律拒
        let stage = (try? projector.evalProfile()) ?? .steady
        guard CapabilityProfile(stage: stage).revisionTools else {
            throw GrowthActionError.capabilityDisabled(stage.rawValue.uppercased())
        }
        guard let proposal = try projector.growthProposal(id: proposalID) else {
            throw GrowthActionError.notProposed(proposalID)
        }
        guard proposal.status == "proposed" else {
            throw GrowthActionError.alreadyDecided(proposal.status)
        }
        if try RevisionState.isFrozen(projector: projector) {
            throw mapGate(.frozen)
        }
        if GrowthGate.autoRevisionToolNames.contains(proposal.tool),
           try autoRevisionOverBudget(now: clock.now()) {
            let reject = try await writer.appendGrowth(
                op: "reject", tool: proposal.tool, proposalID: proposalID,
                args: proposal.args, evidence: proposal.evidence,
                reason: "budget", source: source
            )
            try projector.apply(reject)
            throw GrowthActionError.budgetExhausted
        }
        let apply = try await writer.appendGrowth(
            op: "apply", tool: proposal.tool, proposalID: proposalID,
            args: proposal.args, evidence: proposal.evidence, source: source
        )
        try projector.apply(apply)
        return GrowthActionResult(
            proposalID: proposalID, status: "accepted", applied: true, events: [apply]
        )
    }

    /// 拒绝 / 卡过期 / 超预算：幂等，只对 `proposed` 写 `growth(reject)`。
    @discardableResult
    public func rejectProposal(
        proposalID: String,
        reason: String,
        source: EventSource = .user
    ) async throws -> GrowthActionResult {
        // P7.5：修订工具只在 W4 / steady 开放；W1–W3 面板决定（接受 / 拒绝）一律拒
        let stage = (try? projector.evalProfile()) ?? .steady
        guard CapabilityProfile(stage: stage).revisionTools else {
            throw GrowthActionError.capabilityDisabled(stage.rawValue.uppercased())
        }
        guard let proposal = try projector.growthProposal(id: proposalID) else {
            throw GrowthActionError.notProposed(proposalID)
        }
        guard proposal.status == "proposed" else {
            return GrowthActionResult(
                proposalID: proposalID, status: proposal.status, applied: false
            )
        }
        let reject = try await writer.appendGrowth(
            op: "reject", tool: proposal.tool, proposalID: proposalID,
            args: proposal.args, evidence: proposal.evidence,
            reason: reason, source: source
        )
        try projector.apply(reject)
        let status = reason == "expired" ? "expired" : "rejected"
        return GrowthActionResult(
            proposalID: proposalID, status: status, applied: false, events: [reject]
        )
    }

    // MARK: - 叙事层待审面板决定

    /// 面板接受 / 拒绝：只允许 `proposed` 且没有挂起的确认卡；已决定抛 `.alreadyDecided`。
    @discardableResult
    public func decide(
        proposalID: String,
        accept: Bool,
        source: EventSource = .user
    ) async throws -> GrowthActionResult {
        // P7.5：修订工具只在 W4 / steady 开放；W1–W3 面板决定（接受 / 拒绝）一律拒
        let stage = (try? projector.evalProfile()) ?? .steady
        guard CapabilityProfile(stage: stage).revisionTools else {
            throw GrowthActionError.capabilityDisabled(stage.rawValue.uppercased())
        }
        guard let proposal = try projector.growthProposal(id: proposalID) else {
            throw GrowthActionError.notProposed(proposalID)
        }
        guard proposal.status == "proposed" else {
            throw GrowthActionError.alreadyDecided(proposal.status)
        }
        let approvals = try projector.approvals()
        if approvals.contains(where: {
            $0.status == "requested" && $0.tool == proposal.tool
                && GrowthGate.proposalID(callSeq: $0.callSeq) == proposalID
        }) {
            throw GrowthActionError.hasOpenCard(proposalID)
        }
        if !accept {
            let reject = try await writer.appendGrowth(
                op: "reject", tool: proposal.tool, proposalID: proposalID,
                args: proposal.args, evidence: proposal.evidence,
                reason: "user_rejected", source: source
            )
            try projector.apply(reject)
            return GrowthActionResult(
                proposalID: proposalID, status: "rejected", applied: false, events: [reject]
            )
        }
        if try RevisionState.isFrozen(projector: projector) {
            throw mapGate(.frozen)
        }
        if GrowthGate.autoRevisionToolNames.contains(proposal.tool),
           try autoRevisionOverBudget(now: clock.now()) {
            let reject = try await writer.appendGrowth(
                op: "reject", tool: proposal.tool, proposalID: proposalID,
                args: proposal.args, evidence: proposal.evidence,
                reason: "budget", source: source
            )
            try projector.apply(reject)
            throw GrowthActionError.budgetExhausted
        }
        let apply = try await writer.appendGrowth(
            op: "apply", tool: proposal.tool, proposalID: proposalID,
            args: proposal.args, evidence: proposal.evidence, source: source
        )
        try projector.apply(apply)
        return GrowthActionResult(
            proposalID: proposalID, status: "accepted", applied: true, events: [apply]
        )
    }

    // MARK: - 冻结 / 解冻

    /// 状态翻转才写一条 `growth(freeze|unfreeze, tool:"growth_freeze", args:{frozen})`；同状态返回 false。
    @discardableResult
    public func setFrozen(
        _ frozen: Bool,
        reason: String? = nil,
        source: EventSource = .user
    ) async throws -> Bool {
        guard try RevisionState.isFrozen(projector: projector) != frozen else { return false }
        let event = try await writer.appendGrowth(
            op: frozen ? "freeze" : "unfreeze",
            tool: "growth_freeze",
            args: .object(["frozen": .bool(frozen)]),
            reason: reason,
            source: source
        )
        try projector.apply(event)
        return true
    }

    // MARK: - 7 天过期扫描

    /// 把 `proposed` 且超过 7 天的提案标 `growth(reject, reason:"expired", source:.system)`；
    /// 返回新写入事件（重复调用幂等：已 expired / accepted / rejected 不动）。
    @discardableResult
    public func sweepExpired(now: Date? = nil) async throws -> [LedgerEvent] {
        let instant = now ?? clock.now()
        let proposals = try projector.growthProposals()
        let createdEventTs = try createdEventTimestamps(for: proposals)
        let ids = RevisionSweep.expiredIDs(
            proposals: proposals, createdEventTs: createdEventTs, now: instant
        )
        var written: [LedgerEvent] = []
        for id in ids {
            guard let proposal = proposals.first(where: { $0.id == id }) else { continue }
            guard proposal.status == "proposed" else { continue }
            let reject = try await writer.appendGrowth(
                op: "reject", tool: proposal.tool, proposalID: proposal.id,
                args: proposal.args, evidence: proposal.evidence,
                reason: "expired", source: .system
            )
            try projector.apply(reject)
            written.append(reject)
        }
        return written
    }

    // MARK: - 内部

    /// 只按 evidence seq 取事件做证据门 / 参数校验（等价于全量事件的判定）。
    private func proposalError(
        tool: String, args: JSONValue, evidence: [Int64]
    ) throws -> GrowthGateError? {
        let events: [LedgerEvent]
        if evidence.isEmpty {
            events = []
        } else {
            events = try projector.events(seqs: evidence).values.compactMap { $0.ledgerEvent() }
        }
        return GrowthGate.validateProposal(tool: tool, args: args, evidence: evidence, events: events)
    }

    /// 本周（ISO 周）自动修订 `growth(apply)` 是否已到上限：只取本周 growth 事件。
    private func autoRevisionOverBudget(now: Date) throws -> Bool {
        let window = ISOWeek.window(containing: now, timeZone: timeZone)
        let events = try projector.events(
            from: window.start, to: window.end, types: [.growth]
        ).compactMap { $0.ledgerEvent() }
        return GrowthGate.autoRevisionOverBudget(events: events, now: now, timeZone: timeZone)
    }

    /// `proposed` 提案的 `createdSeq` → 事件 ts（7 天过期扫描只读这些事件）。
    private func createdEventTimestamps(
        for proposals: [ProjectedGrowthProposal]
    ) throws -> [Int64: Date] {
        let seqs = proposals.filter { $0.status == "proposed" }.map(\.createdSeq)
        guard !seqs.isEmpty else { return [:] }
        let subset = try projector.events(seqs: seqs)
        var out: [Int64: Date] = [:]
        for (seq, event) in subset {
            guard event.type == EventType.growth.rawValue,
                  GrowthPayload(json: event.payload).op == "propose",
                  let ts = Timestamp.parse(event.ts)
            else { continue }
            out[seq] = ts
        }
        return out
    }

    private func mapGate(_ error: GrowthGateError) -> GrowthActionError {
        switch error {
        case .frozen:
            return .frozen
        case .budgetExhausted:
            return .budgetExhausted
        default:
            return .invalidProposal(error)
        }
    }
}
