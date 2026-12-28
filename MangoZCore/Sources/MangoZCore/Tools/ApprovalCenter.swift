import Foundation
import CryptoKit

/// 审批 / 问询卡中心错误（P3.5）。
public enum ApprovalCenterError: Error, Equatable, CustomStringConvertible {
    case notFound(String)
    /// 卡不是 `requested` 状态（已批准 / 已拒 / 过期 / 已回答）
    case notPending(String, ApprovalStatus)
    /// 问询卡（`ask`）不能走批准 / 拒绝；审批卡不能走回答
    case wrongKind(String)

    public var description: String {
        switch self {
        case .notFound(let id):
            return "找不到卡：\(id)"
        case .notPending(let id, let status):
            return "卡 \(id) 状态是 \(status.rawValue)，不能再操作"
        case .wrongKind(let id):
            return "卡 \(id) 不能用这个操作"
        }
    }
}

/// 审批 / 问询卡中心（actor，P3.5）：`approval` 统一协议（§7.1）的读写入口。
///
/// - 两张卡一份状态机：审批 `requested → approved | rejected | expired`；
///   问询（`tool == "ask"`）`requested → answered | expired`；共用 `approvals` 台账与 30 min 到期。
/// - 决定事件（`approved` / `rejected` / `answered` / `expired`）由这里追加并立刻折进投影；
///   `decided_seq` 由投影按事件 seq 回填。
/// - 幂等：`hasExecuted(approvalID:)` 查账本里该 approval 是否已有非 `pending_approval` / `pending_answer`
///   的 `tool_result`；`receipt_id = "rcpt_" + approval id`。
/// - 24 h 拒绝记忆：同一 `tool + args`（确定性 JSON 的 sha256）在拒绝后 24 h 内再提 → `recentlyRejected` 为 true。
/// - 过期：`reconcileExpired` 扫投影把到期的 `requested` 补写 `approval(expired)`（启动 / 重建 / 定时器调用）；
///   `startExpiryTimer` 提供进程内周期扫描。
public actor ApprovalCenter {
    /// 审批 / 问询卡默认寿命：30 分钟。
    public static let defaultTTL: TimeInterval = 1_800
    /// 被拒动作的拒绝记忆：24 小时。
    public static let rejectMemory: TimeInterval = 86_400

    private let writer: LedgerWriter
    private let reader: LedgerReader
    private let projector: Projector
    private let clock: Clock
    private let ttl: TimeInterval
    private var timerTask: Task<Void, Never>?

    public init(
        writer: LedgerWriter,
        reader: LedgerReader,
        projector: Projector,
        clock: Clock = SystemClock(),
        ttl: TimeInterval = ApprovalCenter.defaultTTL
    ) {
        self.writer = writer
        self.reader = reader
        self.projector = projector
        self.clock = clock
        self.ttl = ttl
    }

    deinit {
        timerTask?.cancel()
    }

    /// 批准后的回执 id：`rcpt_` + approval id（如 `rcpt_appr_…`）。
    public static func receiptID(for approvalID: String) -> String {
        "rcpt_" + approvalID
    }

    // MARK: - 读

    public func approval(id: String) throws -> ProjectedApproval? {
        try projector.approval(id: id)
    }

    /// 账本里这张卡最早一条 `approval` payload（含 `stage` / `idem`，批准回放时读）。
    public func payload(id approvalID: String) throws -> ApprovalPayload? {
        if let row = try projector.approval(id: approvalID),
           let event = try projector.events(seqs: [row.requestedSeq])[row.requestedSeq],
           event.type == EventType.approval.rawValue {
            let payload = ApprovalPayload(json: event.payload)
            if payload.id == approvalID { return payload }
        }
        return try firstApprovalPayload(id: approvalID)
    }

    private func firstApprovalPayload(id approvalID: String) throws -> ApprovalPayload? {
        for event in try projector.events(type: .approval) {
            let payload = ApprovalPayload(json: event.payload)
            if payload.id == approvalID { return payload }
        }
        return nil
    }

    /// 未决卡（`requested`，按 `requested_seq` 升序）。
    public func pendingCards() throws -> [ProjectedApproval] {
        try projector.approvals().filter { $0.status == ApprovalStatus.requested.rawValue }
    }

    // MARK: - 决定（审批）

    /// 批准：`requested → approved`；已经 `approved` 时幂等返回现有行（不重复写事件）。
    public func approve(_ approvalID: String) async throws -> ProjectedApproval {
        guard let current = try approval(id: approvalID) else {
            throw ApprovalCenterError.notFound(approvalID)
        }
        guard current.tool != "ask" else {
            throw ApprovalCenterError.wrongKind(approvalID)
        }
        let status = ApprovalStatus(rawValue: current.status) ?? .requested
        switch status {
        case .approved:
            return current
        case .requested:
            break
        default:
            throw ApprovalCenterError.notPending(approvalID, status)
        }
        let event = try await writer.appendApproval(
            try payload(for: current, status: .approved),
            originSeq: current.requestedSeq
        )
        try projector.apply(event)
        return try approval(id: approvalID) ?? current
    }

    /// 拒绝：`requested → rejected`；已经 `rejected` 时幂等返回现有行。
    public func reject(_ approvalID: String) async throws -> ProjectedApproval {
        guard let current = try approval(id: approvalID) else {
            throw ApprovalCenterError.notFound(approvalID)
        }
        guard current.tool != "ask" else {
            throw ApprovalCenterError.wrongKind(approvalID)
        }
        let status = ApprovalStatus(rawValue: current.status) ?? .requested
        switch status {
        case .rejected:
            return current
        case .requested:
            break
        default:
            throw ApprovalCenterError.notPending(approvalID, status)
        }
        let event = try await writer.appendApproval(
            try payload(for: current, status: .rejected),
            originSeq: current.requestedSeq
        )
        try projector.apply(event)
        _ = try await appendConfirmRejectIfNeeded(
            for: current, reason: "user_rejected", source: .user
        )
        return try approval(id: approvalID) ?? current
    }

    // MARK: - 决定（问询）

    /// 回答：`requested → answered`（只对 `requested` 的问询卡写事件）；已 `answered` 幂等返回；
    /// 过期 / 被拒 / 审批卡返回 nil（调用方不再把回答塞进上下文）。
    public func answer(_ askID: String) async throws -> ProjectedApproval? {
        guard let current = try approval(id: askID), current.tool == "ask" else { return nil }
        let status = ApprovalStatus(rawValue: current.status) ?? .requested
        switch status {
        case .answered:
            return current
        case .requested:
            break
        default:
            return nil
        }
        let event = try await writer.appendApproval(
            try payload(for: current, status: .answered),
            originSeq: current.requestedSeq
        )
        try projector.apply(event)
        return try approval(id: askID) ?? current
    }

    // MARK: - 过期

    /// 把单张未决卡标记为过期；不是 `requested` 时返回 nil。
    @discardableResult
    public func expire(_ approvalID: String) async throws -> ProjectedApproval? {
        guard let current = try approval(id: approvalID),
              ApprovalStatus(rawValue: current.status) == .requested else { return nil }
        let event = try await writer.appendApproval(
            try payload(for: current, status: .expired),
            originSeq: current.requestedSeq
        )
        try projector.apply(event)
        _ = try await appendConfirmRejectIfNeeded(
            for: current, reason: "expired", source: .system
        )
        return try approval(id: approvalID) ?? current
    }

    /// 启动 / 重建 / 定时扫描：把 `requested` 且 `expires_at <= now` 的卡补写 `approval(expired)`。
    @discardableResult
    public func reconcileExpired(now: Date? = nil) async throws -> [LedgerEvent] {
        let date = now ?? clock.now()
        var written: [LedgerEvent] = []
        for current in try pendingCards() {
            guard let expires = Timestamp.parse(current.expiresAt), expires <= date else { continue }
            let event = try await writer.appendApproval(
                try payload(for: current, status: .expired),
                originSeq: current.requestedSeq
            )
            try projector.apply(event)
            written.append(event)
            if let rejectEvent = try await appendConfirmRejectIfNeeded(
                for: current, reason: "expired", source: .system
            ) {
                written.append(rejectEvent)
            }
        }
        return written
    }

    /// 确认型修订工具（`prospective_add` / `relationship_propose` / `user_model_propose`）的卡被拒 / 过期时，
    /// 补写 `growth(reject, proposal_id: gp_<callSeq>, args/evidence 从首次 propose 复制, source: .user/.system)`；
    /// 非修订工具 / 找不到 propose → 不写（返回 nil）。
    private func appendConfirmRejectIfNeeded(
        for row: ProjectedApproval, reason: String, source: EventSource
    ) async throws -> LedgerEvent? {
        guard GrowthGate.confirmToolNames.contains(row.tool) else { return nil }
        let proposalID = GrowthGate.proposalID(callSeq: row.callSeq)
        guard let proposal = try projector.growthProposal(id: proposalID) else { return nil }
        let rejectEvent = try await writer.appendGrowth(
            op: "reject", tool: row.tool, proposalID: proposalID,
            args: proposal.args, evidence: proposal.evidence,
            reason: reason, source: source
        )
        try projector.apply(rejectEvent)
        return rejectEvent
    }

    /// 进程内周期扫描（默认 60 s 一次）；不调用则只有启动 / 重建时补过期。
    public func startExpiryTimer(interval: TimeInterval = 60) {
        timerTask?.cancel()
        let nanos = UInt64(max(0.01, interval) * 1_000_000_000)
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: nanos)
                if Task.isCancelled { break }
                _ = try? await self?.reconcileExpired()
            }
        }
    }

    public func stopExpiryTimer() {
        timerTask?.cancel()
        timerTask = nil
    }

    // MARK: - 幂等 / 拒绝记忆 / 问询去重

    /// 同一 approval 是否已有非 pending 的 `tool_result`（有 = 已执行过 / 已取消，不再做）。
    public func hasExecuted(approvalID: String) throws -> Bool {
        let since = try projector.approval(id: approvalID)?.requestedSeq ?? 0
        return try projector.hasToolResult(approvalID: approvalID, after: since)
    }

    /// 被拒动作 24 h 记忆：同 `tool + args`（确定性 JSON sha256）在拒绝后 24 h 内再被提 → true。
    public func recentlyRejected(
        tool: String,
        arguments: JSONValue,
        now: Date? = nil
    ) throws -> Bool {
        let date = now ?? clock.now()
        let rejectedRows = try projector.approvals().filter {
            $0.status == ApprovalStatus.rejected.rawValue
        }
        guard !rejectedRows.isEmpty else { return false }
        let toolCalls = try projector.events(seqs: rejectedRows.map(\.callSeq))
        let decidedEvents = try projector.events(seqs: rejectedRows.compactMap(\.decidedSeq))
        var calls: [Int64: ToolCallPayload] = [:]
        for (seq, event) in toolCalls where event.type == EventType.toolCall.rawValue {
            calls[seq] = ToolCallPayload(json: event.payload)
        }
        var rejectedAt: [String: Date] = [:]
        for event in decidedEvents.values where event.type == EventType.approval.rawValue {
            let payload = ApprovalPayload(json: event.payload)
            guard payload.status == .rejected, let ts = Timestamp.parse(event.ts) else { continue }
            rejectedAt[payload.id] = max(rejectedAt[payload.id] ?? .distantPast, ts)
        }
        let target = Self.signature(tool: tool, arguments: arguments)
        for row in rejectedRows {
            guard let call = calls[row.callSeq], call.tool == tool else { continue }
            guard Self.signature(tool: call.tool, arguments: call.args) == target else { continue }
            let decided = rejectedAt[row.id] ?? Timestamp.parse(row.expiresAt) ?? .distantPast
            let age = date.timeIntervalSince(decided)
            if age >= -60, age <= Self.rejectMemory {
                return true
            }
        }
        return false
    }

    /// 同日同 `question` 已经问过（未决 / 已回答 / 已过期都算）→ true（不重问）。
    public func askAlreadyToday(question: String) throws -> Bool {
        let now = clock.now()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let start = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: 1, to: start)
            ?? start.addingTimeInterval(86_400)
        for event in try projector.events(from: start, to: end, types: [.approval]) {
            let payload = ApprovalPayload(json: event.payload)
            if payload.tool == "ask", payload.preview.title == question {
                return true
            }
        }
        return false
    }

    // MARK: - 内部

    private func requestPayload(for row: ProjectedApproval) throws -> ApprovalPayload? {
        if let event = try projector.events(seqs: [row.requestedSeq])[row.requestedSeq],
           event.type == EventType.approval.rawValue {
            let payload = ApprovalPayload(json: event.payload)
            if payload.id == row.id, !payload.callID.isEmpty { return payload }
        }
        for event in try projector.events(type: .approval) {
            let payload = ApprovalPayload(json: event.payload)
            if payload.id == row.id, !payload.callID.isEmpty { return payload }
        }
        return nil
    }

    private func payload(for row: ProjectedApproval, status: ApprovalStatus) throws -> ApprovalPayload {
        let request = try requestPayload(for: row)
        return ApprovalPayload(
            id: row.id, callID: request?.callID ?? "", callSeq: row.callSeq, tool: row.tool,
            preview: row.preview, status: status, expiresAt: row.expiresAt,
            decidedSeq: nil, receiptID: row.receiptID,
            stage: request?.stage ?? 1, idem: request?.idem
        )
    }

    /// `tool + 确定性 args JSON` 的 sha256（键序固定）。
    static func signature(tool: String, arguments: JSONValue) -> String {
        let argsText = (try? LedgerCodec.encodePayloadText(arguments)) ?? "{}"
        let data = Data((tool + "\u{0}" + argsText).utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
