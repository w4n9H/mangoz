import Foundation

/// `wake.schedule` 工具调用结果（ToolExecutor 负责把它转成 `ToolOutcome` / 审批卡）。
public enum WakeScheduleToolResult: Equatable, Sendable {
    case done(content: String, summary: String, meta: JSONValue)
    case failed(status: ToolResultStatus, kind: ToolErrorKind, message: String)
    case pendingApproval(ApprovalPreview)
}

/// 调度器向工具层暴露的唯一入口（P4 §6）；测试可注入假实现。
public protocol WakeScheduling: Sendable {
    func scheduleWake(
        arguments: JSONValue,
        callID: String,
        callSeq: Int64,
        turn: String?,
        approved: Bool,
        approvalID: String?,
        approvalSeq: Int64?
    ) async -> WakeScheduleToolResult
}

/// 唤醒调度器（actor，P4）：七路触发、三道门、自定唤醒、心跳 / 清晨 / 夜间、合盖补账。
/// Core 内没有 Timer / sleep 循环；App 用 `WakeLoop` 按 `nextFireDate(after:)` 驱动 `tick(now:)`。
public actor WakeScheduler: WakeScheduling {
    private let writer: LedgerWriter
    private let reader: LedgerReader
    private let projector: Projector
    private let clock: Clock
    private let idGen: IDGen
    private let timeZone: TimeZone
    private let usageMeter: UsageMeter
    public let ticks: TickLedger

    /// 醒来回合期间的非 nil 值：只允许沿用同一前瞻（不能新建 / 改挂）。
    private var activeWakeProspectiveID: String?
    /// 已按批准卡建过 schedule 的 approval id → 当时的回执（内存幂等；重启靠主账 origin_seq 再查）。
    private var processedApprovalResults: [String: WakeScheduleToolResult] = [:]

    public init(
        root: URL,
        writer: LedgerWriter,
        reader: LedgerReader,
        projector: Projector,
        clock: Clock = SystemClock(),
        idGen: IDGen = IDGen(),
        timeZone: TimeZone = .current,
        usageMeter: UsageMeter? = nil,
        tickLedger: TickLedger? = nil
    ) {
        self.writer = writer
        self.reader = reader
        self.projector = projector
        self.clock = clock
        self.idGen = idGen
        self.timeZone = timeZone
        self.usageMeter = usageMeter ?? UsageMeter(clock: clock, timeZone: timeZone)
        self.ticks = tickLedger ?? TickLedger(root: root, clock: clock, timeZone: timeZone)
    }

    // MARK: - 醒来回合范围（P4.5 用）

    public func beginWakeTurn(prospectiveID: String) {
        activeWakeProspectiveID = prospectiveID
    }

    public func endWakeTurn() {
        activeWakeProspectiveID = nil
    }

    // MARK: - wake.schedule（P4.4）

    public func scheduleWake(
        arguments: JSONValue,
        callID: String,
        callSeq: Int64,
        turn: String?,
        approved: Bool,
        approvalID: String?,
        approvalSeq: Int64?
    ) async -> WakeScheduleToolResult {
        let now = clock.now()

        // 批准后执行先看幂等（同 approval 已建过 → 直接回现有回执，不重复建前瞻 / 闹钟）
        if approved, let approvalID, let cached = processedApprovalResults[approvalID] {
            return cached
        }
        if approved {
            if let existing = existingApprovedSchedule(
                approvalID: approvalID, approvalSeq: approvalSeq
            ) {
                let result = doneResult(
                    wakeID: existing.wakeID, prospectiveID: existing.prospectiveID,
                    dueAt: existing.dueAt, firesRemaining: existing.firesRemaining,
                    clamped: false, effectiveAfterSec: existing.effectiveAfterSec
                )
                if let approvalID { processedApprovalResults[approvalID] = result }
                return result
            }
        }

        let because = arguments.string("because").trimmingCharacters(in: .whitespacesAndNewlines)
        let check = arguments.string("check").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !because.isEmpty, !check.isEmpty else {
            return .failed(
                status: .error, kind: .toolInvalidArgs,
                message: "tool_invalid_args：because 与 check 不能为空"
            )
        }

        let prospectiveArg = arguments.optionalString("prospective_id")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = arguments.optionalString("title")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasProspective = !prospectiveArg.isEmpty
        let hasTitle = !title.isEmpty
        if hasProspective && hasTitle {
            return .failed(
                status: .error, kind: .toolInvalidArgs,
                message: "prospective_id 与 title 只能给一个"
            )
        }
        guard hasProspective || hasTitle else {
            return .failed(
                status: .error, kind: .toolInvalidArgs,
                message: "no_owner：wake.schedule 必须挂到一条前瞻上（prospective_id 或 title）"
            )
        }

        // 醒来回合限制：只能沿用本次醒来的同一前瞻，不能新建 / 改挂
        if let active = activeWakeProspectiveID {
            if hasTitle || prospectiveArg != active {
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "no_owner：醒来回合只能沿用本次前瞻 \(active)，不能新建或改挂"
                )
            }
        }

        // 归属校验：引用已有前瞻时必须存在且 open
        if hasProspective {
            guard let prospect = prospectRow(id: prospectiveArg) else {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "prospective_not_open：找不到前瞻 \(prospectiveArg)"
                )
            }
            guard prospect.status == "open" else {
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "prospective_not_open：前瞻 \(prospectiveArg) 状态是 \(prospect.status)"
                )
            }
        }

        // 时间解析
        let afterRaw = arguments.optionalString("after")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let atRaw = arguments.optionalString("at")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !afterRaw.isEmpty && !atRaw.isEmpty {
            return .failed(
                status: .error, kind: .toolInvalidArgs,
                message: "after 与 at 只能给一个"
            )
        }
        let requestedInterval: TimeInterval
        if !afterRaw.isEmpty {
            guard let seconds = WakeTime.parseAfter(afterRaw) else {
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "after 格式不对（支持 30m / 2h / 90s，范围 5s–24h）"
                )
            }
            requestedInterval = WakeTime.effectiveAfter(seconds)
        } else if !atRaw.isEmpty {
            guard let target = WakeTime.parseAt(atRaw, now: now, timeZone: timeZone) else {
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "at 格式不对（ISO8601 或本地 HH:MM）"
                )
            }
            requestedInterval = target.timeIntervalSince(now)
        } else {
            requestedInterval = WakeLimits.defaultWakeInterval
        }

        // 单目标连续上限（已受理的 arm / 已 fire 都计入）
        let targetWakes: [ProjectedWake]
        if hasProspective {
            targetWakes = ((try? projector.wakes()) ?? [])
                .filter { $0.prospectiveID == prospectiveArg }
        } else {
            targetWakes = []
        }
        let previousFires = targetWakes.count
        guard WakeSchedule.canScheduleMoreFires(previousFires: previousFires) else {
            return .failed(
                status: .error, kind: .toolFailed,
                message: "target_fires_exceeded：同一前瞻最多连续 \(WakeLimits.targetMaxFires) 次自唤醒"
            )
        }

        // 退避：基准 = 该目标首次成功 schedule 的请求间隔
        let targetBase: TimeInterval
        if let first = targetWakes.min(by: { $0.createdSeq < $1.createdSeq }) {
            let stored = TimeInterval(first.baseInterval)
            targetBase = stored > 0 ? stored : requestedInterval
        } else {
            targetBase = requestedInterval
        }
        guard let effective = WakeSchedule.effectiveScheduleInterval(
            requested: requestedInterval, baseInterval: targetBase, previousFires: previousFires
        ) else {
            return .failed(
                status: .error, kind: .toolFailed,
                message: "target_fires_exceeded：同一前瞻最多连续 \(WakeLimits.targetMaxFires) 次自唤醒"
            )
        }
        let dueAt = now.addingTimeInterval(effective.interval)

        let maxFires = arguments.optionalInt("max_fires") ?? WakeLimits.targetMaxFires
        guard (1...WakeLimits.targetMaxFires).contains(maxFires) else {
            return .failed(
                status: .error, kind: .toolInvalidArgs,
                message: "max_fires 只能是 1…\(WakeLimits.targetMaxFires)"
            )
        }
        let onReady = arguments.optionalString("on_ready") ?? "speak"
        guard onReady == "speak" || onReady == "quiet" else {
            return .failed(
                status: .error, kind: .toolInvalidArgs,
                message: "on_ready 只能是 speak 或 quiet"
            )
        }

        // 时间窗校验（默认 expire = now + 3h；被抬到更晚时至少留 30 min）
        let explicitExpire = arguments.optionalString("expire_at")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var expireDate: Date?
        if !explicitExpire.isEmpty {
            guard let parsed = Timestamp.parse(explicitExpire) else {
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "invalid_expire：expire_at 不是 ISO8601 时间"
                )
            }
            expireDate = parsed
        } else {
            let standard = WakeSchedule.defaultExpireAt(now: now, timeZone: timeZone)
            if dueAt >= standard {
                expireDate = dueAt.addingTimeInterval(WakeLimits.defaultWakeInterval)
            }
        }
        let window: WakeSchedule.Window
        switch WakeSchedule.validateWindow(
            dueAt: dueAt, expireAt: expireDate, now: now, timeZone: timeZone
        ) {
        case .success(let value):
            window = value
        case .failure(let error):
            switch error {
            case .dueInPast:
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "too_far：醒来时间必须晚于现在"
                )
            case .expireNotAfterDue:
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "invalid_expire：expire_at 必须晚于醒来时间"
                )
            case .dueBeyondHorizon:
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "too_far：醒来时间不能超过 24 小时"
                )
            case .expireBeyondHorizon:
                return .failed(
                    status: .error, kind: .toolInvalidArgs,
                    message: "invalid_expire：expire_at 不能超过 24 小时"
                )
            }
        }

        // 每日 5 次预算：第 6 次起不直接受理，出审批卡；批准后只建这一次（计入溢出）
        let approvedOverflow = approved
        if !approved {
            let consumed = await usageMeter.tryConsume("self_wake")
            guard consumed else {
                return .pendingApproval(approvalPreview(
                    prospectiveArg: prospectiveArg, title: title,
                    because: because, check: check, dueAt: window.dueAt
                ))
            }
        }

        // 归属 / 用户消息（新建前瞻绑定当前 user_message.seq）
        let targetProspectiveID: String
        if hasTitle {
            targetProspectiveID = idGen.entityID(prefix: "p_")
            let userSeq = latestUserMessageSeq(turn: turn)
            guard userSeq > 0 else {
                if approved { await usageMeter.record("self_wake") }
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "no_owner：找不到当前用户消息，不能新建前瞻"
                )
            }
            do {
                let prospectEvent = try await writer.append(
                    type: .prospect,
                    source: .assistant,
                    turn: turn,
                    originSeq: userSeq,
                    payload: ProspectPayload(
                        op: "add", id: targetProspectiveID, kind: "promise",
                        title: title,
                        dueAt: Timestamp.string(from: window.dueAt, timeZone: timeZone),
                        expireAt: Timestamp.string(from: window.expireAt, timeZone: timeZone)
                    ).json
                )
                try projector.apply(prospectEvent)
            } catch {
                if approved { await usageMeter.record("self_wake") }
                return .failed(
                    status: .error, kind: .toolFailed,
                    message: "tool_failed：写前瞻失败（\(error.localizedDescription)）"
                )
            }
        } else {
            targetProspectiveID = prospectiveArg
        }

        // 同一前瞻同时只允许 1 条 armed：旧的标 cancel(superseded)
        let sourceOrigin = approved ? approvalSeq : callSeq
        do {
            for old in try projector.armedWakes() where old.prospectiveID == targetProspectiveID {
                let cancelEvent = try await writer.appendWake(
                    WakePayload(
                        op: "cancel", id: old.id, prospectiveID: targetProspectiveID,
                        source: "self_scheduled", reason: "superseded"
                    ),
                    source: .assistant, turn: turn, originSeq: sourceOrigin
                )
                try projector.apply(cancelEvent)
            }
        } catch {
            if approved { await usageMeter.record("self_wake") }
            return .failed(
                status: .error, kind: .toolFailed,
                message: "tool_failed：取消失效闹钟失败（\(error.localizedDescription)）"
            )
        }

        // 写主账 wake(schedule) + 投影
        let wakeID = idGen.entityID(prefix: "wk_")
        let dueString = Timestamp.string(from: window.dueAt, timeZone: timeZone)
        let expireString = Timestamp.string(from: window.expireAt, timeZone: timeZone)
        let payload = WakePayload(
            op: "schedule", id: wakeID, prospectiveID: targetProspectiveID,
            source: "self_scheduled", because: because, check: check,
            dueAt: dueString, expireAt: expireString, onReady: onReady,
            maxFires: maxFires, fires: 0, baseInterval: Int(targetBase),
            approvedOverflow: approvedOverflow ? true : nil
        )
        do {
            let event = try await writer.appendWake(
                payload, source: .assistant, turn: turn, originSeq: sourceOrigin
            )
            try projector.apply(event)
        } catch {
            if approved { await usageMeter.record("self_wake") }
            return .failed(
                status: .error, kind: .toolFailed,
                message: "tool_failed：写调度失败（\(error.localizedDescription)）"
            )
        }
        let firesRemaining = max(0, WakeLimits.targetMaxFires - (previousFires + 1))
        let result = doneResult(
            wakeID: wakeID, prospectiveID: targetProspectiveID, dueAt: dueString,
            firesRemaining: firesRemaining, clamped: effective.clamped,
            effectiveAfterSec: Int(effective.interval)
        )
        if approved {
            await usageMeter.record("self_wake")
            if let approvalID {
                processedApprovalResults[approvalID] = result
            }
        }
        return result
    }

    // MARK: - wake.schedule 内部工具

    private func doneResult(
        wakeID: String, prospectiveID: String, dueAt: String,
        firesRemaining: Int, clamped: Bool, effectiveAfterSec: Int
    ) -> WakeScheduleToolResult {
        let receipt: JSONValue = .object([
            "id": .string(wakeID),
            "prospective_id": .string(prospectiveID),
            "due_at": .string(dueAt),
            "fires_remaining": .int(Int64(firesRemaining)),
            "clamped": .bool(clamped),
            "effective_after_sec": .int(Int64(effectiveAfterSec)),
        ])
        let content = (try? LedgerCodec.encodePayloadText(receipt)) ?? "{}"
        let dueDisplay = Timestamp.parse(dueAt).map {
            Timestamp.minuteString(from: $0, timeZone: timeZone)
        } ?? dueAt
        let summary = "约好 \(dueDisplay) 醒来"
            + (clamped ? "（已抬到 \(max(1, effectiveAfterSec / 60)) 分钟）" : "")
        return .done(content: content, summary: summary, meta: receipt)
    }

    private func approvalPreview(
        prospectiveArg: String, title: String, because: String, check: String, dueAt: Date
    ) -> ApprovalPreview {
        let ownerLine: String
        if !prospectiveArg.isEmpty {
            ownerLine = "前瞻：\(prospectiveArg) · \(because)"
        } else {
            ownerLine = "新建前瞻：\(title) · \(because)"
        }
        return ApprovalPreview(
            title: "第 6 次自定唤醒",
            lines: [
                ownerLine,
                "醒来时间：\(Timestamp.minuteString(from: dueAt, timeZone: timeZone))",
                "检查：\(check)",
            ],
            effect: "write",
            note: "每天第 6 次起需你点头；批准后只建这一次，30 分钟不点默认拒"
        )
    }

    private func prospectRow(id: String) -> (status: String, title: String)? {
        let rows = (try? projector.readLocked { box in
            try box.rows("SELECT status, title FROM prospects WHERE id = ?;", [.text(id)])
        }) ?? []
        guard let row = rows.first, let status = row[0].stringValue else { return nil }
        return (status, row[1].stringValue ?? "")
    }

    private func latestUserMessageSeq(turn: String?) -> Int64 {
        let events = (try? reader.readAll()) ?? []
        if let turn,
           let match = events.last(where: { $0.type == .userMessage && $0.turn == turn }) {
            return match.seq
        }
        return events.last(where: { $0.type == .userMessage })?.seq ?? 0
    }

    private func existingApprovedSchedule(
        approvalID: String?, approvalSeq: Int64?
    ) -> (wakeID: String, prospectiveID: String, dueAt: String, firesRemaining: Int, effectiveAfterSec: Int)? {
        let events = (try? reader.readAll()) ?? []
        for event in events.reversed() where event.type == .wake {
            let payload = WakePayload(json: event.payload)
            guard payload.op == "schedule", payload.approvedOverflow == true else { continue }
            let matchesSequence = approvalSeq.map { event.originSeq == $0 } ?? false
            guard matchesSequence else { continue }
            let dueAt = payload.dueAt ?? ""
            let effectiveAfter = payload.baseInterval ?? Int(WakeLimits.defaultWakeInterval)
            let priorCount = ((try? projector.wakes()) ?? [])
                .filter { $0.prospectiveID == (payload.prospectiveID ?? "") && $0.id != payload.id }
                .count
            return (
                wakeID: payload.id, prospectiveID: payload.prospectiveID ?? "",
                dueAt: dueAt,
                firesRemaining: max(0, WakeLimits.targetMaxFires - (priorCount + 1)),
                effectiveAfterSec: effectiveAfter
            )
        }
        return nil
    }
}
