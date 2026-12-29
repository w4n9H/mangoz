import Foundation

/// 一次主权动作的结果（P5 §7.2）：写了哪些事件 + 是否要刷新叙事层读模型。
public struct LookbackActionOutcome: Equatable, Sendable {
    public let events: [LedgerEvent]
    public let refresh: Bool

    public init(events: [LedgerEvent], refresh: Bool = true) {
        self.events = events
        self.refresh = refresh
    }
}

/// 主权动作的错误（人话原因；报错即零写入）。
public enum LookbackActionError: Error, Equatable, CustomStringConvertible {
    case factNotFound(String)
    case memoryTargetNotFound(String)
    case prospectNotFound(String)
    case prospectNotOpen(String)
    case invalidDueAt(String)
    case invalidExpireAt(String)
    case dueNotBeforeExpire(dueAt: String, expireAt: String)
    case emptyStatement
    case wakeNotFound(String)
    case selfNoteNotFound(String)
    case procedureNotFound(String)
    case emptyProcedureName

    public var description: String {
        switch self {
        case .factNotFound(let id):
            return "这条记忆不在账上（\(id)）"
        case .memoryTargetNotFound(let id):
            return "找不到要处理的对象（\(id)）"
        case .prospectNotFound(let id):
            return "找不到这条承诺（\(id)）"
        case .prospectNotOpen(let id):
            return "这条承诺已经处理过，不能再改（\(id)）"
        case .invalidDueAt(let value):
            return "到期时间格式不对（\(value)）"
        case .invalidExpireAt(let value):
            return "失效时间格式不对（\(value)）"
        case .dueNotBeforeExpire(let dueAt, let expireAt):
            return "到期必须早于失效（\(dueAt) / \(expireAt)）"
        case .emptyStatement:
            return "纠正内容不能为空"
        case .wakeNotFound(let id):
            return "找不到这条自唤醒（\(id)）"
        case .selfNoteNotFound(let id):
            return "找不到这条自记（\(id)）"
        case .procedureNotFound(let id):
            return "找不到这条习惯（\(id)）"
        case .emptyProcedureName:
            return "习惯名不能为空"
        }
    }
}

/// 承诺卡「改期…」的失效时间策略：只改 due 不显式给 expire 时，新 due 若已越过原 expire，
/// 自动把 expire 顺延到「新 due + max(原 due→expire 窗口, 1 小时)」，避免改期到更晚被校验拒绝。
public enum ReschedulePolicy {
    public static let minWindow: TimeInterval = 3600

    /// 需要顺延就返回新的 expire ISO 字符串；不需要 / 缺原 expire / 新 due 非法返回 nil（保留原 expire）。
    public static func extendedExpire(
        dueAt: String, currentDueAt: String?, currentExpireAt: String?
    ) -> String? {
        guard let newDue = Timestamp.parse(dueAt) else { return nil }
        guard let expireRaw = currentExpireAt, let currentExpire = Timestamp.parse(expireRaw) else {
            return nil
        }
        guard newDue >= currentExpire else { return nil }
        var window = minWindow
        if let currentDueAt, let currentDue = Timestamp.parse(currentDueAt) {
            window = max(currentExpire.timeIntervalSince(currentDue), minWindow)
        }
        return Timestamp.string(from: newDue.addingTimeInterval(window))
    }
}

/// 主权四件事之「改得动 / 关得掉」（P5 §7.2 / §7.3）：全部经 `LedgerWriter` + `Projector`，
/// 先全量校验再逐条写（非法即零写入）；不乐观刷新（账本成功才返回）。
public actor LookbackActions {
    private let writer: LedgerWriter
    private let projector: Projector

    public init(writer: LedgerWriter, projector: Projector) {
        self.writer = writer
        self.projector = projector
    }

    // MARK: - 事实（朋友时间线行菜单）

    /// 纠正 fact：缺 fact 不写；写 `correction(target_id: about / topic / source_seq 继承, origin: user_said)`。
    public func correct(factID: String, statement: String) async throws -> LookbackActionOutcome {
        guard let fact = try projector.fact(id: factID), fact.status == "active" else {
            throw LookbackActionError.factNotFound(factID)
        }
        let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LookbackActionError.emptyStatement }
        let event = try await writer.append(
            type: .correction,
            source: .user,
            payload: CorrectionPayload(
                targetID: factID, about: fact.about, topic: fact.topic,
                statement: trimmed, sourceSeq: fact.sourceSeq, origin: "user_said"
            ).json
        )
        try projector.apply(event)
        return LookbackActionOutcome(events: [event])
    }

    /// 提权 / 确认事实（最小方案复用 `correction`）：推断条确认成 `user_said`、降权条恢复权重；
    /// 同原文写一条 correction（旧 fact `superseded`，新 fact `origin = user_said`、`weight = 1.0`）。
    /// 已是 `user_said` 且 `weight >= 0.9` 时幂等返回（零写入）。
    public func promote(factID: String) async throws -> LookbackActionOutcome {
        guard let fact = try projector.fact(id: factID), fact.status == "active" else {
            throw LookbackActionError.factNotFound(factID)
        }
        if fact.origin == "user_said", fact.weight >= 0.9 {
            return LookbackActionOutcome(events: [], refresh: false)
        }
        return try await correct(factID: factID, statement: fact.statement)
    }

    /// 降权 fact：`weight = 0.3`。
    public func demote(factID: String) async throws -> LookbackActionOutcome {
        guard let fact = try projector.fact(id: factID), fact.status == "active" else {
            throw LookbackActionError.factNotFound(factID)
        }
        let event = try await writer.appendForget(op: "demote", ids: [fact.id], source: .user)
        try projector.apply(event)
        return LookbackActionOutcome(events: [event])
    }

    /// 失效 fact / episode / procedure：`status = 'expired'`。
    public func expire(id: String) async throws -> LookbackActionOutcome {
        guard try projector.memoryTargetExists(id: id) else {
            throw LookbackActionError.memoryTargetNotFound(id)
        }
        let event = try await writer.appendForget(op: "expire", ids: [id], source: .user)
        try projector.apply(event)
        return LookbackActionOutcome(events: [event])
    }

    /// 软删（从记忆里删除）：`status = 'deleted'` + 删该 ref 的 FTS；账本原行不动（硬删走 `mangozctl scrub`）。
    public func delete(id: String) async throws -> LookbackActionOutcome {
        guard try projector.memoryTargetExists(id: id) else {
            throw LookbackActionError.memoryTargetNotFound(id)
        }
        let event = try await writer.appendForget(op: "delete", ids: [id], source: .user)
        try projector.apply(event)
        return LookbackActionOutcome(events: [event])
    }

    /// 用户改一条习惯（2026-12-29）：名称 / 何时用 / 步骤只改 active 行；缺失或空名 → 报错零写入。
    /// 复用 `growth(apply, tool: procedural_edit, source: user)`：不新增事件类型 / schema，
    /// 不写 `growth_proposals`（无 propose 行，不进待审修订）；原文仍是账本里那条可回滚记录。
    public func editProcedure(
        id: String, name: String, whenToUse: String, steps: [String]
    ) async throws -> LookbackActionOutcome {
        guard try projector.procedures().contains(where: { $0.id == id }) else {
            throw LookbackActionError.procedureNotFound(id)
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw LookbackActionError.emptyProcedureName }
        let trimmedWhen = whenToUse.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedSteps = steps
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let args: JSONValue = .object([
            "procedure_id": .string(id),
            "name": .string(trimmedName),
            "when_to_use": .string(trimmedWhen),
            "steps": .array(cleanedSteps.map { .string($0) }),
        ])
        let event = try await writer.appendGrowth(
            op: "apply", tool: "procedural_edit", args: args, source: .user
        )
        try projector.apply(event)
        return LookbackActionOutcome(events: [event])
    }

    // MARK: - 承诺卡

    /// 完成承诺：先 cancel 该前瞻 armed wakes（`prospect_closed`），再写 `prospect(done)`。
    public func complete(prospectID: String) async throws -> LookbackActionOutcome {
        guard let prospect = try findProspect(prospectID) else {
            throw LookbackActionError.prospectNotFound(prospectID)
        }
        guard prospect.status == "open" else {
            throw LookbackActionError.prospectNotOpen(prospectID)
        }
        let turn = await writer.newTurnID()
        var events: [LedgerEvent] = []
        events.append(contentsOf: try await cancelArmedWakes(
            prospectID: prospectID, reason: "prospect_closed", turn: turn
        ))
        let event = try await writer.append(
            type: .prospect, source: .user, turn: turn,
            payload: ProspectPayload(op: "done", id: prospectID).json
        )
        try projector.apply(event)
        events.append(event)
        return LookbackActionOutcome(events: events)
    }

    /// 放弃承诺：先 cancel armed wakes（`prospect_closed`），再写 `prospect(dropped, note?)`。
    public func drop(prospectID: String, note: String? = nil) async throws -> LookbackActionOutcome {
        try await dropMany(prospectIDs: [prospectID], note: note)
    }

    /// 批量放弃：先全量校验（任一缺失 / 非 open → 整批拒绝、零写入），再逐条写（同一 turn）。
    public func dropMany(prospectIDs: [String], note: String? = nil) async throws -> LookbackActionOutcome {
        var seen = Set<String>()
        let ids = prospectIDs.filter { seen.insert($0).inserted }
        guard !ids.isEmpty else { return LookbackActionOutcome(events: [], refresh: false) }

        // 先全量校验
        let prospects = try projector.prospects()
        let byID = Dictionary(uniqueKeysWithValues: prospects.map { ($0.id, $0) })
        for id in ids {
            guard let prospect = byID[id] else {
                throw LookbackActionError.prospectNotFound(id)
            }
            guard prospect.status == "open" else {
                throw LookbackActionError.prospectNotOpen(id)
            }
        }

        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let noteValue = (trimmedNote?.isEmpty == false) ? trimmedNote : nil
        let turn = await writer.newTurnID()
        var events: [LedgerEvent] = []
        for id in ids {
            events.append(contentsOf: try await cancelArmedWakes(
                prospectID: id, reason: "prospect_closed", turn: turn
            ))
            let event = try await writer.append(
                type: .prospect, source: .user, turn: turn,
                payload: ProspectPayload(op: "dropped", id: id, note: noteValue).json
            )
            try projector.apply(event)
            events.append(event)
        }
        return LookbackActionOutcome(events: events)
    }

    /// 改期：仅 open 行；`due_at` 合法且早于 `expire_at`（给了新 expire 用新的，否则用原 expire）；
    /// 同时 cancel 该前瞻 armed wakes（`rescheduled`）；非法 → 报错且零写入。
    public func reschedule(
        prospectID: String,
        dueAt: String,
        expireAt: String? = nil
    ) async throws -> LookbackActionOutcome {
        guard let prospect = try findProspect(prospectID) else {
            throw LookbackActionError.prospectNotFound(prospectID)
        }
        guard prospect.status == "open" else {
            throw LookbackActionError.prospectNotOpen(prospectID)
        }
        guard let dueDate = Timestamp.parse(dueAt) else {
            throw LookbackActionError.invalidDueAt(dueAt)
        }
        var newExpireAt: String?
        var effectiveExpireAt: String?
        var effectiveExpireDate: Date?
        if let expireAt {
            guard let date = Timestamp.parse(expireAt) else {
                throw LookbackActionError.invalidExpireAt(expireAt)
            }
            newExpireAt = expireAt
            effectiveExpireAt = expireAt
            effectiveExpireDate = date
        } else if let existing = prospect.expireAt, !existing.isEmpty {
            effectiveExpireAt = existing
            effectiveExpireDate = Timestamp.parse(existing)
        }
        if let effectiveExpireDate, let effectiveExpireAt, dueDate >= effectiveExpireDate {
            throw LookbackActionError.dueNotBeforeExpire(
                dueAt: dueAt, expireAt: effectiveExpireAt
            )
        }

        let turn = await writer.newTurnID()
        var events: [LedgerEvent] = []
        events.append(contentsOf: try await cancelArmedWakes(
            prospectID: prospectID, reason: "rescheduled", turn: turn
        ))
        let event = try await writer.append(
            type: .prospect, source: .user, turn: turn,
            payload: ProspectPayload(
                op: "reschedule", id: prospectID, dueAt: dueAt, expireAt: newExpireAt
            ).json
        )
        try projector.apply(event)
        events.append(event)
        return LookbackActionOutcome(events: events)
    }

    // MARK: - 自唤醒（设置 → 记忆与成长的时间表，P11.4 §7.1）

    /// 取消单条 armed 自唤醒：写 `wake(cancel, reason: "user_cancelled")`（`source: .user`），
    /// 不动自记 / 承诺；找不到 → 报错零写入；已非 armed → 幂等零写入（`refresh: false`）。
    public func cancelArmedWake(id: String) async throws -> LookbackActionOutcome {
        guard let wake = try projector.wakes().first(where: { $0.id == id }) else {
            throw LookbackActionError.wakeNotFound(id)
        }
        guard wake.status == "armed" else {
            return LookbackActionOutcome(events: [], refresh: false)
        }
        let turn = await writer.newTurnID()
        let event = try await appendWakeCancel(wake, reason: "user_cancelled", turn: turn)
        return LookbackActionOutcome(events: [event])
    }

    /// 取消某条自记名下全部 armed 自唤醒（按 `selfNoteID`）：自记不存在 → 报错零写入；
    /// 没有 armed → 幂等零写入（`refresh: false`）；不关闭自记。
    public func cancelArmedWakes(selfNoteID: String) async throws -> LookbackActionOutcome {
        guard try projector.selfNote(id: selfNoteID) != nil else {
            throw LookbackActionError.selfNoteNotFound(selfNoteID)
        }
        let targets = try projector.armedWakes().filter {
            $0.ownerKind == WakeOwnerKind.selfNote.rawValue && $0.selfNoteID == selfNoteID
        }
        guard !targets.isEmpty else {
            return LookbackActionOutcome(events: [], refresh: false)
        }
        let turn = await writer.newTurnID()
        var events: [LedgerEvent] = []
        for wake in targets {
            events.append(try await appendWakeCancel(wake, reason: "user_cancelled", turn: turn))
        }
        return LookbackActionOutcome(events: events)
    }

    // MARK: - 偏好

    /// 写 `system(config, key:"lookback")`：同值不写；异值一条并折 `meta.lookback`。
    public func saveConfig(_ config: LookbackConfig) async throws -> LookbackActionOutcome {
        try await LookbackConfig.save(config, via: writer, projector: projector)
    }

    // MARK: - 内部

    private func findProspect(_ id: String) throws -> ProjectedProspect? {
        try projector.prospects().first { $0.id == id }
    }

    private func appendWakeCancel(
        _ wake: ProjectedWake, reason: String, turn: String
    ) async throws -> LedgerEvent {
        let isSelfNote = wake.ownerKind == WakeOwnerKind.selfNote.rawValue
        let event = try await writer.append(
            type: .wake, source: .user, turn: turn,
            payload: WakePayload(
                op: "cancel", id: wake.id, prospectiveID: wake.prospectiveID,
                reason: reason,
                ownerKind: isSelfNote ? wake.ownerKind : nil,
                selfNoteID: isSelfNote ? wake.selfNoteID : nil
            ).json
        )
        try projector.apply(event)
        return event
    }

    private func cancelArmedWakes(
        prospectID: String,
        reason: String,
        turn: String
    ) async throws -> [LedgerEvent] {
        let wakes = try projector.armedWakes(prospectiveID: prospectID)
        var events: [LedgerEvent] = []
        for wake in wakes {
            let event = try await writer.append(
                type: .wake, source: .user, turn: turn,
                payload: WakePayload(
                    op: "cancel", id: wake.id, prospectiveID: prospectID, reason: reason
                ).json
            )
            try projector.apply(event)
            events.append(event)
        }
        return events
    }
}
