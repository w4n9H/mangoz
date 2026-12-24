import Foundation
import MangoZKit

/// 一次工具执行的结果（loop / 测试读它；同时已落好账本 `tool_call` / `tool_result` / 可选 `approval`）。
public struct ToolExecution: Equatable, Sendable {
    public var status: ToolResultStatus
    public var content: String
    public var summary: String
    public var message: String?
    public var errorKind: ToolErrorKind?
    public var approvalID: String?
    public var callSeq: Int64?
    public var resultSeq: Int64?
    /// 进上下文用的副本：`ok` 且来源不可信时包 `<untrusted source="…">…</untrusted>`（账本存原文）。
    public var modelContent: String
    public var durationMS: Int
    public var blob: BlobRef?
    public var pointer: JSONValue?
    public var meta: JSONValue?

    public init(
        status: ToolResultStatus,
        content: String = "",
        summary: String = "",
        message: String? = nil,
        errorKind: ToolErrorKind? = nil,
        approvalID: String? = nil,
        callSeq: Int64? = nil,
        resultSeq: Int64? = nil,
        modelContent: String = "",
        durationMS: Int = 0,
        blob: BlobRef? = nil,
        pointer: JSONValue? = nil,
        meta: JSONValue? = nil
    ) {
        self.status = status
        self.content = content
        self.summary = summary
        self.message = message
        self.errorKind = errorKind
        self.approvalID = approvalID
        self.callSeq = callSeq
        self.resultSeq = resultSeq
        self.modelContent = modelContent
        self.durationMS = durationMS
        self.blob = blob
        self.pointer = pointer
        self.meta = meta
    }
}

/// 工具执行体内部产物（执行器统一落账 / 包 `<untrusted>`）。
struct ToolOutcome {
    var status: ToolResultStatus
    var content: String = ""
    var summary: String = ""
    var errorKind: ToolErrorKind? = nil
    var message: String? = nil
    var approvalID: String? = nil
    var receiptID: String? = nil
    var blob: BlobRef? = nil
    var pointer: JSONValue? = nil
    var meta: JSONValue? = nil
    /// 非 nil = 结果进上下文前包 `<untrusted source="…">`
    var untrustedSource: String? = nil
    /// 需要确认时带上的 `approval(requested)` 事件（落账顺序：toolCall → toolResult → approval）
    var approval: ApprovalPayload? = nil
}

/// 工具闸门（P3 §5.2）：**五问固定顺序**——查名字 → 校参数 → 定 effect → 过边界 → 按 effect 放行。
///
/// 每次执行前先落 `tool_call`，执行 / 拒绝 / 出卡后落 `tool_result`（`origin_seq = tool_call.seq`）；
/// 需要确认再落 `approval(requested)`。账本 `content` 存原文，`<untrusted>` 只加在 `modelContent` 上。
public final class ToolExecutor: ToolRunning, Sendable {
    /// 单条 `tool_result.content` 上限（字符，P3.4）：超了截断带 `…（截断，原长 N 字）`；账本 / 上下文都是这份。
    public static let maxResultChars = 4_000
    /// `skill.load` 的正文上限（P6.3）：不套 4k 通用截断，放宽到 16k 字。
    public static let maxSkillLoadChars = 16_000
    public static let truncationMarkerPrefix = "…（截断，原长 "
    private let writer: LedgerWriter
    private let reader: LedgerReader
    private let projector: Projector
    private let clock: Clock
    private let idGen: IDGen
    private let home: URL
    private let workspaceRoots: [URL]
    private let deepSeekKeyProvider: @Sendable () -> String?
    private let webRetry: RetryPolicy
    private let approvalTTL: TimeInterval
    private let jobs: JobRegistry
    private let gate: PathGate
    private let approvals: ApprovalCenter
    private let usageMeter: UsageMeter
    private let minimaxKeyProvider: @Sendable () -> String?
    private let imageSession: URLSession
    private let imageBaseURL: URL
    private let blobs: BlobStore
    private let wakeScheduler: (any WakeScheduling)?
    /// P7.4：连接器状态中心（nil = 未接入：连接器工具返回 `connector_not_connected`）
    private let connectors: ConnectorHub?
    /// P7.4：能力档（工具箱 / 连接器读写 / 订阅的能力开关；缺省 `.steady`）
    private let capabilities: CapabilityProfile
    /// 事件订阅开关（默认跟随 `ConnectorEventSubscriptions.isEnabled`，当前暂停）。
    private let connectorSubscriptionsEnabled: Bool

    public init(
        writer: LedgerWriter,
        reader: LedgerReader,
        projector: Projector,
        clock: Clock = SystemClock(),
        idGen: IDGen = IDGen(),
        home: URL = URL(fileURLWithPath: NSHomeDirectory()),
        workspaceRoots: [URL],
        deepSeekKeyProvider: @escaping @Sendable () -> String?,
        webRetry: RetryPolicy = .standard,
        approvalTTL: TimeInterval = 1800,
        jobs: JobRegistry = JobRegistry(),
        approvals: ApprovalCenter? = nil,
        usageMeter: UsageMeter? = nil,
        minimaxKeyProvider: @escaping @Sendable () -> String? = { MiniMaxKeychain.readAPIKey() },
        imageSession: URLSession = .shared,
        imageBaseURL: URL = ImageGenTool.defaultBaseURL,
        blobs: BlobStore? = nil,
        wakeScheduler: (any WakeScheduling)? = nil,
        connectors: ConnectorHub? = nil,
        capabilities: CapabilityProfile = .steady,
        connectorSubscriptionsEnabled: Bool = ConnectorEventSubscriptions.isEnabled
    ) {
        self.writer = writer
        self.reader = reader
        self.projector = projector
        self.clock = clock
        self.idGen = idGen
        self.home = home
        self.workspaceRoots = workspaceRoots
        self.deepSeekKeyProvider = deepSeekKeyProvider
        self.webRetry = webRetry
        self.approvalTTL = approvalTTL
        self.jobs = jobs
        self.gate = PathGate(roots: workspaceRoots, home: home)
        self.approvals = approvals ?? ApprovalCenter(
            writer: writer, reader: reader, projector: projector,
            clock: clock, ttl: approvalTTL
        )
        self.usageMeter = usageMeter ?? UsageMeter(clock: clock)
        self.minimaxKeyProvider = minimaxKeyProvider
        self.imageSession = imageSession
        self.imageBaseURL = imageBaseURL
        self.blobs = blobs ?? BlobStore(root: AppPaths.defaultRoot)
        self.wakeScheduler = wakeScheduler
        self.connectors = connectors
        self.capabilities = capabilities
        self.connectorSubscriptionsEnabled = connectorSubscriptionsEnabled
    }

    // MARK: - 只读批判定（P3.4 loop）

    /// loop 的只读并发批判定：`effect == .read` 且 `gate == .auto`（动态 effect 按真实参数判；未知工具不分批）。
    public func isReadOnly(tool: String, arguments: JSONValue) -> Bool {
        guard let spec = ToolRegistry.spec(named: tool) else { return false }
        let plan = planEffect(tool: tool, spec: spec, args: arguments)
        return plan.effect == .read && plan.gate == .auto
    }

    /// 「允许完全访问」模式（`meta.access == full_access`）：跳过审批确认卡、醒来回合放开只读闸。
    /// 即时读投影（切换模式后无需重建执行器）。
    public func allowsFullAccess() -> Bool {
        AccessConfig.load(projector: projector).mode == .fullAccess
    }

    static func cancelledOutcome() -> ToolOutcome {
        ToolOutcome(status: .cancelled, errorKind: .cancelled, message: "已停止")
    }

    /// 单条工具结果截断（P3.4）：`≤ 4000` 原样；超了前 4000 字 + `…（截断，原长 N 字）`。
    static func truncateResult(_ text: String, limit: Int = ToolExecutor.maxResultChars) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…（截断，原长 \(text.count) 字）"
    }

    // MARK: - 入口

    public func execute(
        callID: String,
        tool: String,
        arguments: JSONValue,
        turn: String? = nil
    ) async throws -> ToolExecution {
        let started = clock.now()
        let key = deepSeekKeyProvider()

        // ① 查名字：不在本轮可调工具里（未启用 / 按需 / 禁名 / 未配 key 时 web.*）→ 连 tool_call 都不写
        let known = ToolRegistry.spec(named: tool) != nil
            && (key != nil || !ToolRegistry.webToolNames.contains(tool))
        guard known, let spec = ToolRegistry.spec(named: tool) else {
            let message = "没有这个工具：\(tool)"
            let payload = ToolResultPayload(
                callID: callID, tool: tool, status: .error,
                content: "", summary: "", durationMS: 0,
                errorKind: .toolInvalidArgs, message: message
            )
            let event = try await writer.appendToolResult(payload, turn: turn, originSeq: nil)
            try projector.apply(event)
            return ToolExecution(
                status: .error, content: "", summary: "",
                message: message, errorKind: .toolInvalidArgs,
                approvalID: nil, callSeq: nil, resultSeq: event.seq,
                modelContent: message, durationMS: 0
            )
        }

        // ② 校参数（不合法也落 tool_call，再回 tool_invalid_args 让模型改）
        if let invalid = JSONSchema.validate(arguments, against: spec.schema) {
            let call = try await writer.appendToolCall(
                callID: callID, tool: tool, args: arguments,
                effect: spec.effect, gate: spec.gate, turn: turn
            )
            try projector.apply(call)
            return try await record(
                callID: callID, tool: tool, callSeq: call.seq, turn: turn, started: started,
                outcome: ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: invalid)
            )
        }

        // ③ 定 effect（`shell.run` / `job.start` 由 `effectOf(args)` 判）
        let plan = planEffect(tool: tool, spec: spec, args: arguments)

        // 执行前先落 tool_call
        let call = try await writer.appendToolCall(
            callID: callID, tool: tool, args: arguments,
            effect: plan.effect, gate: plan.gate, turn: turn
        )
        try projector.apply(call)

        // ④ 过边界 + ⑤ 按 effect 放行（P3.4：执行前 / 执行后检查取消 → `tool_result(cancelled)`，绝不写 done）
        let outcome: ToolOutcome
        if Task.isCancelled {
            outcome = Self.cancelledOutcome()
        } else {
            do {
                // ⑤ 按 effect 放行：`fullAccess` 复用批准后回放路径（`approved: true` + stage 2），
                // 跳过写 / 删 / 命令 / 后台任务 / 生图 / 连接器两段确认 / 订阅 / 成长确认的出卡分支，
                // 也不查 24h 拒绝记忆；参数校验、PathGate 硬边界、冻结门、计费记录照旧。
                // `wake.schedule` 单独走自己的预算路径（未超限照常消费；超限时在 performWakeSchedule 内按已批准直接受理）。
                let fullAccess = allowsFullAccess()
                let autoApproved = fullAccess && tool != "wake.schedule"
                let performed = try await perform(
                    tool: tool, spec: spec, args: arguments, effect: plan.effect,
                    plan: plan, callID: callID, callSeq: call.seq, turn: turn, key: key,
                    approved: autoApproved, approvalStage: autoApproved ? 2 : 1
                )
                if Task.isCancelled,
                   performed.status != .pendingApproval,
                   performed.status != .pendingAnswer,
                   performed.status != .cancelled {
                    outcome = Self.cancelledOutcome()
                } else {
                    outcome = performed
                }
            } catch is CancellationError {
                outcome = Self.cancelledOutcome()
            } catch {
                outcome = ToolOutcome(
                    status: .error, errorKind: .toolFailed,
                    message: "工具执行出错：\(error.localizedDescription)"
                )
            }
        }
        return try await record(
            callID: callID, tool: tool, callSeq: call.seq, turn: turn, started: started,
            outcome: outcome
        )
    }

    // MARK: - 批准后执行（P3.5 runApproved）

    /// 批准后执行：跳过"出确认卡"这一步（卡已批准），**仍重新校参数 + 硬边界**；写新 `tool_call`
    /// （`originSeq = approvalSeq`）与 `tool_result(approval: approvalID, receipt_id: rcpt_<id>)`。
    /// 取消 → `tool_result(cancelled, approval: approvalID)`（不带回执）。
    public func executeApproved(
        approvalID: String,
        callID: String,
        tool: String,
        arguments: JSONValue,
        turn: String?,
        approvalSeq: Int64?
    ) async throws -> ToolExecution {
        let started = clock.now()
        let key = deepSeekKeyProvider()
        let receipt = ApprovalCenter.receiptID(for: approvalID)

        guard let spec = ToolRegistry.spec(named: tool) else {
            let message = "没有这个工具：\(tool)"
            let payload = ToolResultPayload(
                callID: callID, tool: tool, status: .error,
                content: "", summary: "", durationMS: 0,
                errorKind: .toolInvalidArgs, message: message,
                approval: approvalID, receiptID: receipt
            )
            let event = try await writer.appendToolResult(payload, turn: turn, originSeq: approvalSeq)
            try projector.apply(event)
            return ToolExecution(
                status: .error, content: "", summary: "", message: message,
                errorKind: .toolInvalidArgs, approvalID: approvalID,
                callSeq: nil, resultSeq: event.seq, modelContent: message, durationMS: 0
            )
        }

        if let invalid = JSONSchema.validate(arguments, against: spec.schema) {
            let call = try await writer.appendToolCall(
                callID: callID, tool: tool, args: arguments,
                effect: spec.effect, gate: spec.gate, turn: turn, originSeq: approvalSeq
            )
            try projector.apply(call)
            return try await record(
                callID: callID, tool: tool, callSeq: call.seq, turn: turn, started: started,
                outcome: ToolOutcome(
                    status: .error, errorKind: .toolInvalidArgs, message: invalid,
                    approvalID: approvalID, receiptID: receipt
                )
            )
        }

        let plan = planEffect(tool: tool, spec: spec, args: arguments)
        let call = try await writer.appendToolCall(
            callID: callID, tool: tool, args: arguments,
            effect: plan.effect, gate: plan.gate, turn: turn, originSeq: approvalSeq
        )
        try projector.apply(call)

        // P7.4：这张被批准的卡是第几段确认 / 幂等键（`connector.call` 两段确认与写幂等用）
        let storedApproval = (try? await approvals.payload(id: approvalID)) ?? nil
        let approvalStage = storedApproval?.stage ?? 1
        let approvalIdem = storedApproval?.idem

        let outcome: ToolOutcome
        if Task.isCancelled {
            var cancelled = Self.cancelledOutcome()
            cancelled.approvalID = approvalID
            outcome = cancelled
        } else {
            do {
                let performed = try await perform(
                    tool: tool, spec: spec, args: arguments, effect: plan.effect,
                    plan: plan, callID: callID, callSeq: call.seq, turn: turn, key: key,
                    approved: true, approvalID: approvalID, approvalSeq: approvalSeq,
                    approvalStage: approvalStage, approvalIdem: approvalIdem
                )
                if Task.isCancelled,
                   performed.status != .cancelled,
                   performed.status != .pendingApproval,
                   performed.status != .pendingAnswer {
                    var cancelled = Self.cancelledOutcome()
                    cancelled.approvalID = approvalID
                    outcome = cancelled
                } else {
                    outcome = performed
                }
            } catch is CancellationError {
                var cancelled = Self.cancelledOutcome()
                cancelled.approvalID = approvalID
                outcome = cancelled
            } catch {
                outcome = ToolOutcome(
                    status: .error, errorKind: .toolFailed,
                    message: "工具执行出错：\(error.localizedDescription)",
                    approvalID: approvalID
                )
            }
        }
        var final = outcome
        if final.status == .pendingApproval, final.approval != nil {
            // P7.4：两段确认的第一段批准后不执行——出第二张卡（不回执，approvalID 取新卡 id）
            final.receiptID = nil
        } else {
            final.approvalID = approvalID
            final.receiptID = final.status == .cancelled ? nil : receipt
            final.approval = nil
        }
        return try await record(
            callID: callID, tool: tool, callSeq: call.seq, turn: turn, started: started,
            outcome: final
        )
    }

    // MARK: - 醒来回合只读闸（P4.5）

    /// 醒来回合里除 `read` 档与 `wake.schedule` 外的调用：不执行，仍落 `tool_call` + `tool_result(error)`。
    public func rejectWakeTool(
        callID: String,
        tool: String,
        arguments: JSONValue,
        turn: String?
    ) async throws -> ToolExecution {
        let started = clock.now()
        let spec = ToolRegistry.spec(named: tool)
        let plan = spec.map { planEffect(tool: tool, spec: $0, args: arguments) }
        let call = try await writer.appendToolCall(
            callID: callID, tool: tool, args: arguments,
            effect: plan?.effect ?? .write, gate: plan?.gate ?? .confirm, turn: turn
        )
        try projector.apply(call)
        let message = "醒来回合只读：\(tool) 不能在这里调用，只允许 read 档工具和 wake.schedule"
        return try await record(
            callID: callID, tool: tool, callSeq: call.seq, turn: turn, started: started,
            outcome: ToolOutcome(status: .error, errorKind: .toolFailed, message: message)
        )
    }

    // MARK: - 落账

    private func record(
        callID: String,
        tool: String,
        callSeq: Int64,
        turn: String?,
        started: Date,
        outcome: ToolOutcome
    ) async throws -> ToolExecution {
        let durationMS = max(0, Int(clock.now().timeIntervalSince(started) * 1000))
        // P3.4：单条结果截断 ≤ 4k 字；P6.3：`skill.load` 放宽到 16k
        let content = tool == "skill.load"
            ? Self.truncateResult(outcome.content, limit: Self.maxSkillLoadChars)
            : Self.truncateResult(outcome.content)
        let payload = ToolResultPayload(
            callID: callID, tool: tool, status: outcome.status,
            content: content, summary: outcome.summary, durationMS: durationMS,
            errorKind: outcome.errorKind, message: outcome.message,
            approval: outcome.approvalID, receiptID: outcome.receiptID,
            blob: outcome.blob, pointer: outcome.pointer, meta: outcome.meta
        )
        let resultEvent = try await writer.appendToolResult(payload, turn: turn, originSeq: callSeq)
        try projector.apply(resultEvent)
        if let approval = outcome.approval {
            let approvalEvent = try await writer.appendApproval(approval, turn: turn)
            try projector.apply(approvalEvent)
        }
        let modelContent: String
        if outcome.status == .ok {
            if let source = outcome.untrustedSource {
                modelContent = "<untrusted source=\"\(source)\">\n\(content)\n</untrusted>"
            } else {
                modelContent = content
            }
        } else {
            modelContent = outcome.message
                ?? (content.isEmpty ? outcome.summary : content)
        }
        return ToolExecution(
            status: outcome.status, content: content, summary: outcome.summary,
            message: outcome.message, errorKind: outcome.errorKind,
            approvalID: outcome.approvalID, callSeq: callSeq, resultSeq: resultEvent.seq,
            modelContent: modelContent, durationMS: durationMS,
            blob: outcome.blob, pointer: outcome.pointer, meta: outcome.meta
        )
    }

    // MARK: - 定 effect

    private struct EffectPlan {
        let effect: Effect
        let gate: GatePolicy
        let shellVerdict: ShellVerdict?
    }

    private func planEffect(tool: String, spec: ToolSpec, args: JSONValue) -> EffectPlan {
        switch tool {
        case "shell.run":
            switch ShellClassifier.classify(args.string("command")) {
            case .read:
                return EffectPlan(effect: .read, gate: .auto, shellVerdict: .read)
            case .write:
                return EffectPlan(effect: .write, gate: .confirm, shellVerdict: .write)
            case .irreversible:
                return EffectPlan(effect: .irreversible, gate: .doubleConfirm, shellVerdict: .irreversible)
            case .denied:
                return EffectPlan(effect: .write, gate: .confirm, shellVerdict: ShellClassifier.classify(args.string("command")))
            }
        case "job.start":
            let verdict = ShellClassifier.classify(args.string("command"))
            switch verdict {
            case .irreversible:
                return EffectPlan(effect: .irreversible, gate: .doubleConfirm, shellVerdict: verdict)
            default:
                // job.start 本身就是写动作：起后台任务永远先确认（包括只读命令）
                return EffectPlan(effect: .write, gate: .confirm, shellVerdict: verdict)
            }
        case "connector.call":
            // P7.4：实际生效档位取 manifest 工具档位（未知工具按静态上限 external / confirm）
            let effect = args.optionalString("connector")
                .flatMap { ConnectorManifests.manifest(id: $0) }
                .flatMap { manifest in args.optionalString("tool").flatMap { manifest.tool($0) } }?
                .effect ?? .external
            switch effect {
            case .read:
                return EffectPlan(effect: .read, gate: .auto, shellVerdict: nil)
            case .write, .external:
                return EffectPlan(effect: .external, gate: .confirm, shellVerdict: nil)
            case .irreversible:
                return EffectPlan(effect: .irreversible, gate: .doubleConfirm, shellVerdict: nil)
            }
        default:
            return EffectPlan(effect: spec.effect, gate: spec.gate, shellVerdict: nil)
        }
    }

    // MARK: - 分派

    private func perform(
        tool: String,
        spec: ToolSpec,
        args: JSONValue,
        effect: Effect,
        plan: EffectPlan,
        callID: String,
        callSeq: Int64,
        turn: String?,
        key: String?,
        approved: Bool = false,
        approvalID: String? = nil,
        approvalSeq: Int64? = nil,
        approvalStage: Int = 1,
        approvalIdem: String? = nil
    ) async throws -> ToolOutcome {
        // P6.3 冻结门：除 growth.freeze 外的 6 个修订工具在冻结期一律拒绝（不校验、不落提案、不出卡）
        if GrowthGate.revisionToolNames.contains(tool), tool != "growth.freeze" {
            let events = try reader.readAll()
            if let error = GrowthGate.freezeError(events: events, tool: tool, args: args) {
                return Self.revisionOutcome(for: error)
            }
        }
        switch tool {
        case "skill.load":
            return try performSkillLoad(args)
        case "style.note", "procedural.learn":
            return try await performAutoRevision(
                tool: tool, args: args, callID: callID, callSeq: callSeq, turn: turn
            )
        case "question.ask":
            return try await performQuestionAsk(
                args: args, callID: callID, callSeq: callSeq
            )
        case "prospective.add", "relationship.propose", "user_model.propose":
            return try await performConfirmRevision(
                tool: tool, args: args, callID: callID, callSeq: callSeq,
                approved: approved, approvalID: approvalID
            )
        case "growth.freeze":
            return try await performGrowthFreeze(args)
        case "glob":
            return try performGlob(args)
        case "grep":
            return try performGrep(args)
        case "read":
            return try performRead(args)
        case "write":
            return try await performWrite(args, callID: callID, callSeq: callSeq, approved: approved)
        case "edit":
            return try await performEdit(args, callID: callID, callSeq: callSeq, approved: approved)
        case "trash":
            return await performTrash(args, callID: callID, callSeq: callSeq, approved: approved)
        case "shell.run":
            return try await performShell(
                args, spec: spec, effect: effect, plan: plan,
                callID: callID, callSeq: callSeq, approved: approved
            )
        case "job.start":
            return try await performJobStart(
                args, effect: effect, plan: plan,
                callID: callID, callSeq: callSeq, approved: approved
            )
        case "job.status":
            return await performJobStatus(args)
        case "job.cancel":
            return await performJobCancel(args)
        case "web.search":
            return try await performWebSearch(args, key: key)
        case "web.fetch":
            return try await performWebFetch(args, key: key)
        case "ask":
            return await performAsk(args, callID: callID, callSeq: callSeq)
        case "generate_image":
            return await performGenerateImage(
                args, callID: callID, callSeq: callSeq, approved: approved
            )
        case "ledger.read":
            return try SelfTools.ledgerRead(args: args, reader: reader)
        case "narrative.recall":
            return try await SelfTools.narrativeRecall(args: args, projector: projector, clock: clock)
        case "narrative.project":
            return try SelfTools.narrativeProject(args: args, projector: projector)
        case "pointer":
            return try await SelfTools.pointer(
                args: args, projector: projector, gate: gate, clock: clock,
                idGen: idGen, key: key, retry: webRetry
            )
        case "wake.schedule":
            return await performWakeSchedule(
                args, callID: callID, callSeq: callSeq, turn: turn,
                approved: approved, approvalID: approvalID, approvalSeq: approvalSeq
            )
        case "connector.list":
            return await performConnectorList()
        case "connector.call":
            return await performConnectorCall(
                args, callID: callID, callSeq: callSeq,
                approved: approved, approvalID: approvalID,
                approvalStage: approvalStage, approvalIdem: approvalIdem
            )
        case "connector.subscribe":
            return await performConnectorSubscribe(
                args, callID: callID, callSeq: callSeq, approved: approved
            )
        default:
            return ToolOutcome(status: .error, errorKind: .toolFailed, message: "工具 \(tool) 还没接入")
        }
    }

    // MARK: - 唤醒工具 wake.schedule（P4.4）

    private func performWakeSchedule(
        _ args: JSONValue,
        callID: String,
        callSeq: Int64,
        turn: String?,
        approved: Bool,
        approvalID: String?,
        approvalSeq: Int64?
    ) async -> ToolOutcome {
        guard let wakeScheduler else {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "唤醒调度器还没接入，定不了唤醒"
            )
        }
        let result = await wakeScheduler.scheduleWake(
            arguments: args, callID: callID, callSeq: callSeq, turn: turn,
            approved: approved, approvalID: approvalID, approvalSeq: approvalSeq
        )
        switch result {
        case .done(let content, let summary, let meta):
            return ToolOutcome(status: .ok, content: content, summary: summary, meta: meta)
        case .failed(let status, let kind, let message):
            return ToolOutcome(status: status, errorKind: kind, message: message)
        case .pendingApproval(let preview):
            if allowsFullAccess() {
                // 完全访问：每日 5 次预算溢出不弹卡，按已批准路径直接受理（计入溢出）
                let bypass = await wakeScheduler.scheduleWake(
                    arguments: args, callID: callID, callSeq: callSeq, turn: turn,
                    approved: true, approvalID: nil, approvalSeq: nil
                )
                switch bypass {
                case .done(let content, let summary, let meta):
                    return ToolOutcome(status: .ok, content: content, summary: summary, meta: meta)
                case .failed(let status, let kind, let message):
                    return ToolOutcome(status: status, errorKind: kind, message: message)
                case .pendingApproval:
                    return ToolOutcome(
                        status: .error, errorKind: .toolFailed,
                        message: "完全访问下仍无法安排唤醒"
                    )
                }
            }
            return await requestApproval(
                callID: callID, callSeq: callSeq, tool: "wake.schedule",
                args: args, preview: preview
            )
        }
    }

    // MARK: - 连接器（P7.4 connector.list / connector.call / connector.subscribe）

    private var capabilityStageLabel: String {
        capabilities.stage.rawValue.uppercased()
    }

    private func capabilityDisabledOutcome() -> ToolOutcome {
        ToolOutcome(
            status: .error, errorKind: .toolFailed,
            message: "这一周这项还关着（狗粮阶段 \(capabilityStageLabel)）。",
            meta: .object(["code": .string(ConnectorErrorCode.capabilityDisabled.rawValue)])
        )
    }

    private func connectorErrorOutcome(
        _ code: ConnectorErrorCode,
        message: String? = nil,
        connector: String? = nil,
        tool: String? = nil
    ) -> ToolOutcome {
        var meta: [String: JSONValue] = ["code": .string(code.rawValue)]
        if let connector { meta["connector"] = .string(connector) }
        if let tool { meta["tool"] = .string(tool) }
        return ToolOutcome(
            status: .error,
            errorKind: code == .connectorTimeout ? .timeout : .toolFailed,
            message: message ?? code.message,
            meta: .object(meta)
        )
    }

    private func performConnectorList() async -> ToolOutcome {
        guard capabilities.connectorRead else { return capabilityDisabledOutcome() }
        guard connectors != nil else {
            return connectorErrorOutcome(
                .connectorNotConnected, message: "连接器还没接入。"
            )
        }
        let states = (try? projector.connectorStates()) ?? [:]
        var rows: [JSONValue] = []
        for manifest in ConnectorManifests.all {
            guard let state = states[manifest.id], state.status == .connected else { continue }
            let scopes: [JSONValue] = manifest.scopes
                .filter { state.hasScope($0.id) }
                .map { scope in
                    .object([
                        "id": .string(scope.id),
                        "title": .string(scope.title),
                        "is_write": .bool(scope.isWrite),
                    ])
                }
            let tools: [JSONValue] = manifest.tools
                .map { spec in
                    .object([
                        "name": .string(spec.name),
                        "title": .string(spec.title),
                        "effect": .string(spec.effect.rawValue),
                        "scope": .string(spec.scope),
                    ])
                }
            rows.append(.object([
                "id": .string(manifest.id),
                "name": .string(manifest.name),
                "scopes": .array(scopes),
                "tools": .array(tools),
            ]))
        }
        let text = (try? LedgerCodec.encodePayloadText(.object(["connectors": .array(rows)])))
            ?? "{\"connectors\":[]}"
        if rows.isEmpty {
            let names = ConnectorManifests.all.map(\.name).joined(separator: " / ")
            return ToolOutcome(
                status: .ok,
                content: text + "\n还没连接任何连接器（\(names)）。",
                summary: "还没连接任何连接器"
            )
        }
        return ToolOutcome(status: .ok, content: text, summary: "已连接 \(rows.count) 个连接器")
    }

    private func connectorReadOutcome(
        connector: String, tool: String, state: ConnectorState,
        output: ConnectorAdapterOutput
    ) -> ToolOutcome {
        let read = ConnectorPlan.assembleRead(
            connector: connector, tool: tool, content: output.content,
            state: state, now: clock.now()
        )
        let stored = read.storedPointers
        var json = read.json.objectValue ?? [:]
        json["pointers"] = .array(stored)
        let meta = JSONValue.object(json)
        let content = (try? LedgerCodec.encodePayloadText(meta)) ?? read.text
        return ToolOutcome(
            status: .ok, content: content,
            summary: output.summary.isEmpty ? "读了连接器（\(connector)）" : output.summary,
            pointer: stored.first,
            meta: meta,
            untrustedSource: "connector:\(connector):\(tool)"
        )
    }

    private func performConnectorCall(
        _ args: JSONValue,
        callID: String,
        callSeq: Int64,
        approved: Bool,
        approvalID: String?,
        approvalStage: Int,
        approvalIdem: String?
    ) async -> ToolOutcome {
        let connector = args.string("connector")
        let toolName = args.string("tool")
        let callArgs: JSONValue = args["args"] ?? .object([:])
        guard let manifest = ConnectorManifests.manifest(id: connector) else {
            return connectorErrorOutcome(
                .connectorUnknown,
                message: "没有这个连接器：\(connector)。",
                connector: connector, tool: toolName
            )
        }
        guard let spec = manifest.tool(toolName) else {
            return connectorErrorOutcome(
                .unknownTool, message: "\(manifest.name)没有这个动作：\(toolName)。",
                connector: connector, tool: toolName
            )
        }
        guard capabilities.connectorRead else { return capabilityDisabledOutcome() }
        guard let hub = connectors else {
            return connectorErrorOutcome(
                .connectorNotConnected, message: "连接器还没接入。",
                connector: connector, tool: toolName
            )
        }
        let state = (try? await hub.state(for: connector)) ?? ConnectorState(id: connector)
        switch state.status {
        case .expired:
            return connectorErrorOutcome(
                .connectorExpired, connector: connector, tool: toolName
            )
        case .connected:
            break
        default:
            return connectorErrorOutcome(
                .connectorNotConnected, connector: connector, tool: toolName
            )
        }
        let missingScope = ConnectorPlan.missingScope(
            manifest: manifest, tool: toolName, state: state
        )

        // 读：自动执行（零审批卡），整段包 <untrusted source="connector:<id>:<tool>">
        if spec.effect == .read {
            if let missingScope {
                return connectorErrorOutcome(
                    .scopeDenied,
                    message: "还没有这个操作的授权 scope（缺 \(missingScope)），重新连接一下连接器即可恢复读权限。",
                    connector: connector, tool: toolName
                )
            }
            let result = await hub.perform(
                connector: connector, tool: toolName, args: callArgs, idempotencyKey: nil
            )
            switch result {
            case .failure(let code, let message):
                return connectorErrorOutcome(
                    code, message: message, connector: connector, tool: toolName
                )
            case .success(let output):
                return connectorReadOutcome(
                    connector: connector, tool: toolName, state: state, output: output
                )
            }
        }

        // 写（external / irreversible）：能力档关 → 不写、不出卡
        guard capabilities.connectorWrite else { return capabilityDisabledOutcome() }
        guard let preview = ConnectorPlan.makePreview(
            manifest: manifest, tool: toolName, args: callArgs, now: clock.now()
        ) else {
            return connectorErrorOutcome(
                .argsInvalid,
                message: "参数不对，没有执行：\(spec.title) 缺少必填字段或格式不对。",
                connector: connector, tool: toolName
            )
        }

        let idem = approvalIdem ?? ConnectorPlan.idempotencyKey(callSeq: callSeq)
        // 未批准：出第一张卡（默认读写全部 scope，普通写预览卡，不再有单独申请写权限的升级卡）
        if !approved {
            return await requestApproval(
                callID: callID, callSeq: callSeq, tool: "connector.call", args: args,
                preview: preview, stage: 1, idem: ConnectorPlan.idempotencyKey(callSeq: callSeq)
            )
        }

        // 两段确认：第一张卡（stage 1）批准后不执行 → 旧只读连接 / 撤过写权限时先补 grant，再出第二张卡（stage 2）
        if spec.effect == .irreversible, approvalStage <= 1 {
            if let missingScope {
                _ = try? await hub.grant(connector: connector, scope: missingScope)
            }
            let second = ApprovalPreview(
                title: preview.title,
                lines: ["第二次确认：删掉就回不来了"] + preview.lines,
                effect: preview.effect,
                note: preview.note
            )
            return await requestApproval(
                callID: callID, callSeq: callSeq, tool: "connector.call", args: args,
                preview: second, stage: 2, idem: idem
            )
        }

        // 批准回放执行：旧只读连接 / 撤过写权限时先补 grant，再执行
        if let missingScope {
            _ = try? await hub.grant(connector: connector, scope: missingScope)
        }
        let result = await hub.perform(
            connector: connector, tool: toolName, args: callArgs,
            idempotencyKey: spec.idempotent ? idem : nil
        )
        switch result {
        case .failure(let code, let message):
            return connectorErrorOutcome(
                code, message: message, connector: connector, tool: toolName
            )
        case .success(let output):
            return await connectorWriteOutcome(
                connector: connector, tool: toolName, manifest: manifest, spec: spec,
                args: callArgs, state: state, output: output, approvalID: approvalID
            )
        }
    }

    private func connectorWriteOutcome(
        connector: String, tool: String, manifest: ConnectorManifest,
        spec: ConnectorToolSpec, args: JSONValue, state: ConnectorState,
        output: ConnectorAdapterOutput, approvalID: String?
    ) async -> ToolOutcome {
        var verifiedLabel: String
        if let verified = output.verified, !verified.isEmpty {
            verifiedLabel = verified
        } else {
            let ok = await connectors?.verifyAfterWrite(
                connector: connector, tool: tool, args: args, output: output
            ) ?? false
            if !ok {
                var meta: [String: JSONValue] = [
                    "code": .string(ConnectorErrorCode.writeUnverified.rawValue),
                    "connector": .string(connector),
                    "tool": .string(tool),
                ]
                if let external = output.externalID, !external.isEmpty {
                    meta["external_id"] = .string(external)
                }
                var resultObject: [String: JSONValue] = [:]
                if let external = output.externalID, !external.isEmpty {
                    resultObject["external_id"] = .string(external)
                }
                let content = (try? LedgerCodec.encodePayloadText(.object(resultObject))) ?? "{}"
                return ToolOutcome(
                    status: .error,
                    content: content, summary: output.summary,
                    errorKind: .toolFailed,
                    message: ConnectorErrorCode.writeUnverified.message,
                    approvalID: approvalID,
                    meta: .object(meta),
                    untrustedSource: "connector:\(connector):\(tool)"
                )
            }
            verifiedLabel = spec.effect == .irreversible ? "gone" : "readback"
        }

        var result: [String: JSONValue] = [:]
        if let external = output.externalID, !external.isEmpty {
            result["external_id"] = .string(external)
        }
        if let etag = output.etag, !etag.isEmpty { result["etag"] = .string(etag) }
        result["verified"] = .string(verifiedLabel)
        var pointersJSON: [JSONValue] = []
        if let external = output.externalID, !external.isEmpty,
           let etag = output.etag, !etag.isEmpty {
            let pointer = ConnectorPointer(
                id: ConnectorPlan.pointerID(connector: connector, externalID: external),
                connector: connector, etag: etag, epoch: state.epoch
            )
            pointersJSON.append(ConnectorPlan.storedPointerJSON(
                pointer, at: Timestamp.string(from: clock.now())
            ))
        }
        if !pointersJSON.isEmpty { result["pointers"] = .array(pointersJSON) }
        var meta = result
        meta["connector"] = .string(connector)
        meta["tool"] = .string(tool)
        let content = (try? LedgerCodec.encodePayloadText(.object(result))) ?? "{}"
        return ToolOutcome(
            status: .ok, content: content,
            summary: output.summary.isEmpty ? "\(manifest.name)·\(spec.title)" : output.summary,
            pointer: pointersJSON.first,
            meta: .object(meta),
            untrustedSource: "connector:\(connector):\(tool)"
        )
    }

    private func performConnectorSubscribe(
        _ args: JSONValue, callID: String, callSeq: Int64, approved: Bool
    ) async -> ToolOutcome {
        let connector = args.string("connector")
        let eventID = args.string("event")
        guard let manifest = ConnectorManifests.manifest(id: connector) else {
            return connectorErrorOutcome(
                .connectorUnknown,
                message: "没有这个连接器：\(connector)。",
                connector: connector
            )
        }
        guard let event = manifest.events.first(where: { $0.id == eventID }) else {
            return connectorErrorOutcome(
                .unknownTool, message: "\(manifest.name)没有这个事件：\(eventID)。",
                connector: connector
            )
        }
        guard capabilities.connectorRead, capabilities.connectorSubscribe else {
            return capabilityDisabledOutcome()
        }
        guard connectorSubscriptionsEnabled else {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "连接器事件订阅暂时停用（连接器目前只保留操作能力，后续开放）。"
            )
        }
        guard let hub = connectors else {
            return connectorErrorOutcome(
                .connectorNotConnected, message: "连接器还没接入。", connector: connector
            )
        }
        let state = (try? await hub.state(for: connector)) ?? ConnectorState(id: connector)
        switch state.status {
        case .expired:
            return connectorErrorOutcome(
                .connectorExpired, connector: connector, tool: eventID
            )
        case .connected:
            break
        default:
            return connectorErrorOutcome(
                .connectorNotConnected, connector: connector, tool: eventID
            )
        }
        let doneSummary = event.subscribeSummary ?? "订阅了\(event.title)"
        let doneContent = "已订阅：\(event.title)（\(manifest.name)）"
        if approved {
            if !state.subscribed.contains(eventID) {
                _ = try? await hub.subscribe(connector: connector, event: eventID)
            }
            return ToolOutcome(status: .ok, content: doneContent, summary: doneSummary)
        }
        if state.subscribed.contains(eventID) {
            return ToolOutcome(status: .ok, content: doneContent, summary: doneSummary)
        }
        let preview = ApprovalPreview(
            title: event.subscribeTitle ?? "订阅\(event.title)",
            lines: [
                "订阅\(event.title)：有新动静时叫醒我，只看不碰、不会擅自联系别人",
                "每 \(event.pollMinutes) 分钟看一次；可随时在设置 → 连接器页签里关",
            ],
            effect: "有新动静时会叫醒我（只看不碰）",
            note: "30 分钟内有效；批准后开始订阅"
        )
        return await requestApproval(
            callID: callID, callSeq: callSeq, tool: "connector.subscribe",
            args: args, preview: preview
        )
    }

    // MARK: - 文件·读

    private func denied(_ denial: PathGateDenial) -> ToolOutcome {
        ToolOutcome(status: .denied, message: denial.message)
    }

    private func performRead(_ args: JSONValue) throws -> ToolOutcome {
        let pathArg = args.string("path")
        let lexical = gate.expand(pathArg)
        switch gate.check(pathArg, mode: .read) {
        case .denied(let denial):
            return denied(denial)
        case .needsApproval:
            return ToolOutcome(status: .denied, message: "`\(lexical.path)` 不在工作区里（只能读授权目录及其子目录）")
        case .inRoot(let real):
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: real.path, isDirectory: &isDir) else {
                return ToolOutcome(status: .error, errorKind: .toolFailed, message: "找不到文件：\(lexical.path)")
            }
            if isDir.boolValue {
                return ToolOutcome(
                    status: .error, errorKind: .toolFailed,
                    message: "`\(lexical.path)` 是目录，不是文件；看目录用 glob"
                )
            }
            let size = (try? real.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size > gate.maxFileBytes {
                return ToolOutcome(
                    status: .error, errorKind: .toolFailed,
                    message: "文件太大（\(size) 字节 > \(gate.maxFileBytes)），读不了"
                )
            }
            guard let data = try? Data(contentsOf: real) else {
                return ToolOutcome(status: .error, errorKind: .toolFailed, message: "读不了文件：\(lexical.path)")
            }
            guard let text = String(data: data, encoding: .utf8) else {
                return ToolOutcome(status: .error, errorKind: .toolFailed, message: "不是 UTF-8 文本文件，读不了")
            }
            var lines = text.components(separatedBy: "\n")
            if text.hasSuffix("\n"), lines.last == "" { lines.removeLast() }
            if text.isEmpty { lines = [] }
            let offset = max(args.optionalInt("offset") ?? 1, 1)
            let limit = min(max(args.optionalInt("limit") ?? 400, 1), 2000)
            let startIndex = min(offset - 1, lines.count)
            let endIndex = min(startIndex + limit, lines.count)
            let shown = lines[startIndex..<endIndex]
            let content = shown.enumerated()
                .map { index, line in "\(startIndex + index + 1): \(line)" }
                .joined(separator: "\n")
            let summary: String
            if offset == 1 && shown.count == lines.count {
                summary = "读了 \(lines.count) 行"
            } else {
                summary = "读了 \(shown.count) 行（共 \(lines.count) 行，从第 \(startIndex + 1) 行起）"
            }
            return ToolOutcome(
                status: .ok, content: content, summary: summary, untrustedSource: "file"
            )
        }
    }

    private func performGlob(_ args: JSONValue) throws -> ToolOutcome {
        let pathArg = args.string("path", default: ".")
        let pattern = args.string("pattern").trimmingCharacters(in: .whitespacesAndNewlines)
        let lexical = gate.expand(pathArg)
        switch gate.check(pathArg, mode: .read) {
        case .denied(let denial):
            return denied(denial)
        case .needsApproval:
            return ToolOutcome(status: .denied, message: "`\(lexical.path)` 不在工作区里")
        case .inRoot(let real):
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: real.path, isDirectory: &isDir) else {
                return ToolOutcome(status: .error, errorKind: .toolFailed, message: "找不到：\(lexical.path)")
            }
            var lines: [String] = []
            if isDir.boolValue {
                if pattern.isEmpty {
                    let children = try fm.contentsOfDirectory(
                        at: real,
                        includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                        options: []
                    ).sorted { $0.lastPathComponent < $1.lastPathComponent }
                    for child in children {
                        let childIsDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                        if childIsDir {
                            lines.append("\(child.lastPathComponent)/")
                        } else {
                            lines.append("\(child.lastPathComponent)  \(Self.byteSize(child))")
                        }
                    }
                } else {
                    let enumerator = fm.enumerator(
                        at: real,
                        includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                        options: [],
                        errorHandler: { _, _ in true }
                    )
                    while let object = enumerator?.nextObject() {
                        guard let url = object as? URL else { continue }
                        let itemIsDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                        if itemIsDir { continue }
                        let relative = Self.relativePath(of: url, under: real.path)
                        let target = pattern.contains("/") ? relative : url.lastPathComponent
                        guard Self.globMatch(pattern, target) else { continue }
                        lines.append("\(relative)  \(Self.byteSize(url))")
                        if lines.count >= 500 { break }
                    }
                    lines.sort()
                }
            } else if pattern.isEmpty || Self.globMatch(pattern, real.lastPathComponent) {
                lines = ["\(real.lastPathComponent)  \(Self.byteSize(real))"]
            }
            if lines.isEmpty {
                let content = pattern.isEmpty ? "目录是空的" : "没有匹配的文件"
                return ToolOutcome(status: .ok, content: content, summary: pattern.isEmpty ? "0 项" : "找到 0 个文件")
            }
            let summary = pattern.isEmpty ? "\(lines.count) 项" : "找到 \(lines.count) 个文件"
            return ToolOutcome(status: .ok, content: lines.joined(separator: "\n"), summary: summary)
        }
    }

    private func performGrep(_ args: JSONValue) throws -> ToolOutcome {
        let pattern = args.string("pattern")
        let pathArg = args.string("path", default: ".")
        let ignoreCase = args.bool("ignore_case")
        let maxResults = min(max(args.optionalInt("max_results") ?? 50, 1), 200)
        let lexical = gate.expand(pathArg)
        switch gate.check(pathArg, mode: .read) {
        case .denied(let denial):
            return denied(denial)
        case .needsApproval:
            return ToolOutcome(status: .denied, message: "`\(lexical.path)` 不在工作区里")
        case .inRoot(let real):
            let regex: NSRegularExpression
            do {
                regex = try NSRegularExpression(
                    pattern: pattern,
                    options: ignoreCase ? [.caseInsensitive] : []
                )
            } catch {
                return ToolOutcome(
                    status: .error, errorKind: .toolInvalidArgs,
                    message: "正则表达式不合法：\(pattern)"
                )
            }
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: real.path, isDirectory: &isDir) else {
                return ToolOutcome(status: .error, errorKind: .toolFailed, message: "找不到：\(lexical.path)")
            }
            var files: [URL] = []
            if isDir.boolValue {
                if let enumerator = fm.enumerator(
                    at: real,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                    options: [],
                    errorHandler: { _, _ in true }
                ) {
                    while let object = enumerator.nextObject() {
                        guard let url = object as? URL else { continue }
                        let itemIsDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                        if !itemIsDir { files.append(url) }
                    }
                }
            } else {
                files = [real]
            }
            files.sort { $0.path < $1.path }
            var hits: [String] = []
            var matchedFiles = 0
            for file in files {
                if hits.count >= maxResults { break }
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if size > gate.maxFileBytes { continue }
                guard let data = try? Data(contentsOf: file),
                      let text = String(data: data, encoding: .utf8) else { continue }
                let relative = isDir.boolValue
                    ? Self.relativePath(of: file, under: real.path)
                    : file.lastPathComponent
                var matchedThisFile = false
                for (index, line) in text.components(separatedBy: "\n").enumerated() {
                    let range = NSRange(line.startIndex..<line.endIndex, in: line)
                    guard regex.firstMatch(in: line, options: [], range: range) != nil else { continue }
                    hits.append("\(relative):\(index + 1): \(line)")
                    if !matchedThisFile {
                        matchedThisFile = true
                        matchedFiles += 1
                    }
                    if hits.count >= maxResults { break }
                }
            }
            if hits.isEmpty {
                return ToolOutcome(
                    status: .ok, content: "没有命中", summary: "没有命中", untrustedSource: "file"
                )
            }
            return ToolOutcome(
                status: .ok, content: hits.joined(separator: "\n"),
                summary: "命中 \(hits.count) 处，\(matchedFiles) 个文件",
                untrustedSource: "file"
            )
        }
    }

    // MARK: - 文件·写

    /// 出卡；先查 24 h 拒绝记忆（同 `tool + args` 被拒过 → denied，不重复问）。
    private func requestApproval(
        callID: String,
        callSeq: Int64,
        tool: String,
        args: JSONValue,
        preview: ApprovalPreview,
        stage: Int = 1,
        idem: String? = nil
    ) async -> ToolOutcome {
        if (try? await approvals.recentlyRejected(tool: tool, arguments: args)) == true {
            return ToolOutcome(
                status: .denied,
                message: "这个动作 24 小时内被拒过，不重复问；换个做法或先问我"
            )
        }
        let id = idGen.entityID(prefix: "appr_")
        let expires = Timestamp.string(from: clock.now().addingTimeInterval(approvalTTL))
        let approval = ApprovalPayload(
            id: id, callID: callID, callSeq: callSeq, tool: tool,
            preview: preview, status: .requested, expiresAt: expires,
            stage: stage, idem: idem
        )
        return ToolOutcome(
            status: .pendingApproval, content: "", summary: preview.title,
            message: "等你确认：\(preview.title)", approvalID: id, approval: approval
        )
    }

    private func performWrite(
        _ args: JSONValue, callID: String, callSeq: Int64, approved: Bool
    ) async throws -> ToolOutcome {
        let pathArg = args.string("path")
        let content = args.string("content")
        let lexical = gate.expand(pathArg)
        switch gate.check(pathArg, mode: .write) {
        case .denied(let denial):
            return denied(denial)
        case .needsApproval(let real):
            guard approved else {
                return await requestApproval(
                    callID: callID, callSeq: callSeq, tool: "write", args: args,
                    preview: ApprovalPreview(
                        title: "写文件 · 工作区外",
                        lines: [
                            "目标：\(lexical.path)",
                            "内容：\(Self.snippet(content, limit: 120))（\(content.utf8.count) 字节）",
                        ],
                        effect: "write",
                        note: "出工作区的写入，批准后按锁定路径落盘；30 分钟不点默认拒"
                    )
                )
            }
            return Self.writeFile(real: real, lexical: lexical, content: content)
        case .inRoot(let real):
            return Self.writeFile(real: real, lexical: lexical, content: content)
        }
    }

    private static func writeFile(real: URL, lexical: URL, content: String) -> ToolOutcome {
        do {
            try FileManager.default.createDirectory(
                at: real.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data(content.utf8).write(to: real, options: .atomic)
        } catch {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "写不进 \(lexical.path)：\(error.localizedDescription)"
            )
        }
        return ToolOutcome(
            status: .ok,
            content: "已写入 \(lexical.path)（\(content.count) 字）",
            summary: "已写入 \(content.count) 字"
        )
    }

    private func performEdit(
        _ args: JSONValue, callID: String, callSeq: Int64, approved: Bool
    ) async throws -> ToolOutcome {
        let pathArg = args.string("path")
        let old = args.string("old")
        let new = args.string("new")
        let lexical = gate.expand(pathArg)
        switch gate.check(pathArg, mode: .write) {
        case .denied(let denial):
            return denied(denial)
        case .needsApproval(let real):
            guard approved else {
                return await requestApproval(
                    callID: callID, callSeq: callSeq, tool: "edit", args: args,
                    preview: ApprovalPreview(
                        title: "改文件 · 工作区外",
                        lines: [
                            "目标：\(lexical.path)",
                            "旧：\(Self.snippet(old, limit: 80))",
                            "新：\(Self.snippet(new, limit: 80))",
                        ],
                        effect: "write",
                        note: "出工作区的改写，批准后按锁定路径落盘；30 分钟不点默认拒"
                    )
                )
            }
            return Self.editFile(real: real, lexical: lexical, old: old, new: new)
        case .inRoot(let real):
            return Self.editFile(real: real, lexical: lexical, old: old, new: new)
        }
    }

    private static func editFile(real: URL, lexical: URL, old: String, new: String) -> ToolOutcome {
        let fm = FileManager.default
        guard fm.fileExists(atPath: real.path) else {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "找不到要改的文件：\(lexical.path)"
            )
        }
        guard let data = try? Data(contentsOf: real),
              let text = String(data: data, encoding: .utf8) else {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "不是 UTF-8 文本文件，改不了"
            )
        }
        let count = Self.occurrences(of: old, in: text)
        if count == 0 {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "没找到要替换的旧文本（old 必须与文件里一字不差）"
            )
        }
        if count > 1 {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "旧文本在文件里出现 \(count) 次，必须唯一才改；多写几行上下文再来"
            )
        }
        do {
            try Data(text.replacingOccurrences(of: old, with: new).utf8).write(to: real, options: .atomic)
        } catch {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "写不进 \(lexical.path)：\(error.localizedDescription)"
            )
        }
        return ToolOutcome(
            status: .ok,
            content: "已改 \(lexical.path)：替换 1 处（\(old.count) → \(new.count) 字）",
            summary: "已改 1 处"
        )
    }

    private func performTrash(
        _ args: JSONValue, callID: String, callSeq: Int64, approved: Bool
    ) async -> ToolOutcome {
        let pathArg = args.string("path")
        let lexical = gate.expand(pathArg)
        switch gate.check(pathArg, mode: .write) {
        case .denied(let denial):
            return denied(denial)
        case .needsApproval(let real), .inRoot(let real):
            guard approved else {
                return await requestApproval(
                    callID: callID, callSeq: callSeq, tool: "trash", args: args,
                    preview: ApprovalPreview(
                        title: "移到回收站",
                        lines: [
                            "目标：\(lexical.path)",
                            "移到 macOS 回收站（还能从回收站找回）",
                        ],
                        effect: "write",
                        note: "删除类动作先确认，也先进回收站；30 分钟不点默认拒"
                    )
                )
            }
            do {
                try FileManager.default.trashItem(at: real, resultingItemURL: nil)
            } catch {
                return ToolOutcome(
                    status: .error, errorKind: .toolFailed,
                    message: "移不进回收站：\(lexical.path)（\(error.localizedDescription)）"
                )
            }
            return ToolOutcome(
                status: .ok,
                content: "已移到回收站：\(lexical.path)",
                summary: "已移到回收站"
            )
        }
    }

    // MARK: - shell.run / job.*

    private func performShell(
        _ args: JSONValue, spec: ToolSpec, effect: Effect, plan: EffectPlan,
        callID: String, callSeq: Int64, approved: Bool
    ) async throws -> ToolOutcome {
        let command = args.string("command")
        let cwdArg = args.string("cwd", default: ".")
        let cwdLexical = gate.expand(cwdArg)
        let cwdURL: URL
        switch gate.check(cwdArg, mode: .read) {
        case .denied(let denial):
            return denied(denial)
        case .needsApproval:
            return ToolOutcome(status: .denied, message: "`\(cwdLexical.path)` 不在工作区里，不能在那里跑命令")
        case .inRoot(let real):
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: real.path, isDirectory: &isDir), isDir.boolValue else {
                return ToolOutcome(
                    status: .error, errorKind: .toolFailed,
                    message: "工作目录不存在：\(cwdLexical.path)"
                )
            }
            cwdURL = real
        }
        guard let verdict = plan.shellVerdict else {
            return ToolOutcome(status: .error, errorKind: .toolFailed, message: "内部错误：缺少 shell 判定")
        }
        switch verdict {
        case .denied(let reason):
            return ToolOutcome(
                status: .denied,
                message: "\(reason)：提权命令一律拒绝（sudo / doas 不执行）"
            )
        case .write:
            guard approved else {
                return await requestApproval(
                    callID: callID, callSeq: callSeq, tool: "shell.run", args: args,
                    preview: ApprovalPreview(
                        title: "跑命令 · 确认",
                        lines: [
                            "目录：\(cwdURL.path)",
                            "命令：\(command)",
                            "可能改文件 / 装包 / 联网，批准后在新回合执行",
                        ],
                        effect: "write",
                        note: "不认识的命令一律按写类先确认；30 分钟不点默认拒"
                    )
                )
            }
            return await runShellCommand(command: command, cwd: cwdURL, spec: spec)
        case .irreversible:
            guard approved else {
                return await requestApproval(
                    callID: callID, callSeq: callSeq, tool: "shell.run", args: args,
                    preview: ApprovalPreview(
                        title: "跑命令 · 不可逆",
                        lines: [
                            "目录：\(cwdURL.path)",
                            "命令：\(command)",
                            "可能删除文件或改写历史，不可撤回",
                        ],
                        effect: "irreversible",
                        note: "不可逆动作：会再问一次；30 分钟不点默认拒"
                    )
                )
            }
            return await runShellCommand(command: command, cwd: cwdURL, spec: spec)
        case .read:
            return await runShellCommand(command: command, cwd: cwdURL, spec: spec)
        }
    }

    /// 跑一条 shell 并整理成 `ToolOutcome`（只读自动 / 批准后的写类共用；取消杀进程组）。
    private func runShellCommand(
        command: String, cwd cwdURL: URL, spec: ToolSpec
    ) async -> ToolOutcome {
        do {
            // P3.4：取消时杀掉整个进程组（取消标志 + `SIGKILL`）；被杀则按 CancellationError 走 `tool_result(cancelled)`
            let result = try await Self.runShellCancellable(
                command: command, cwd: cwdURL, timeout: TimeInterval(spec.timeoutSeconds)
            )
            let content = JobRegistry.combine(result)
            let source = "shell:\(cwdURL.path)"
            if result.timedOut {
                return ToolOutcome(
                    status: .timeout, content: content,
                    summary: "exit 124 · 超时", errorKind: .timeout,
                    message: "命令超过 \(spec.timeoutSeconds) 秒没跑完，已终止整个进程组",
                    untrustedSource: source
                )
            }
            if result.exitCode != 0 {
                let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let message = "命令退出码 \(result.exitCode)"
                    + (stderr.isEmpty ? "" : "：\(String(stderr.prefix(300)))")
                return ToolOutcome(
                    status: .error, content: content,
                    summary: "exit \(result.exitCode)", errorKind: .toolFailed,
                    message: message, untrustedSource: source
                )
            }
            var summary = "exit 0"
            if result.truncated { summary += "（输出截断）" }
            return ToolOutcome(
                status: .ok,
                content: content.isEmpty ? "（没有输出）" : content,
                summary: summary, untrustedSource: source
            )
        } catch is CancellationError {
            return Self.cancelledOutcome()
        } catch {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "命令执行出错：\(error.localizedDescription)"
            )
        }
    }

    private func performJobStart(
        _ args: JSONValue, effect: Effect, plan: EffectPlan,
        callID: String, callSeq: Int64, approved: Bool
    ) async throws -> ToolOutcome {
        let command = args.string("command")
        let cwdArg = args.string("cwd", default: ".")
        let cwdLexical = gate.expand(cwdArg)
        switch gate.check(cwdArg, mode: .read) {
        case .denied(let denial):
            return denied(denial)
        case .needsApproval:
            return ToolOutcome(status: .denied, message: "`\(cwdLexical.path)` 不在工作区里，不能在那里起任务")
        case .inRoot(let real):
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: real.path, isDirectory: &isDir), isDir.boolValue else {
                return ToolOutcome(
                    status: .error, errorKind: .toolFailed,
                    message: "工作目录不存在：\(cwdLexical.path)"
                )
            }
            if let verdict = plan.shellVerdict, case .denied(let reason) = verdict {
                return ToolOutcome(
                    status: .denied,
                    message: "\(reason)：提权命令一律拒绝（sudo / doas 不执行）"
                )
            }
            let irreversible = effect == .irreversible
            guard approved else {
                return await requestApproval(
                    callID: callID, callSeq: callSeq, tool: "job.start", args: args,
                    preview: ApprovalPreview(
                        title: irreversible ? "起后台任务 · 不可逆" : "起后台任务 · 确认",
                        lines: [
                            "目录：\(real.path)",
                            "命令：\(command)",
                            "后台运行；之后用 job.status 查",
                        ],
                        effect: irreversible ? "irreversible" : "write",
                        note: "后台任务只在本次运行的内存里；30 分钟不点默认拒"
                    )
                )
            }
            do {
                let jobID = try await jobs.start(command: command, cwd: real)
                return ToolOutcome(
                    status: .ok,
                    content: "已起后台任务 \(jobID)（用 job.status 查）",
                    summary: "起了后台任务",
                    meta: .object(["job_id": .string(jobID)])
                )
            } catch {
                return ToolOutcome(
                    status: .error, errorKind: .toolFailed,
                    message: "起后台任务失败：\(error.localizedDescription)"
                )
            }
        }
    }

    private func performJobStatus(_ args: JSONValue) async -> ToolOutcome {
        let id = args.string("job_id")
        let status = await jobs.status(id)
        return ToolOutcome(
            status: .ok,
            content: JobRegistry.statusText(for: status),
            summary: status.map { "任务 \($0.state)" } ?? "任务不在了",
            untrustedSource: "job.status"
        )
    }

    private func performJobCancel(_ args: JSONValue) async -> ToolOutcome {
        let id = args.string("job_id")
        if await jobs.cancel(id) {
            return ToolOutcome(status: .ok, content: "已终止任务 \(id)", summary: "已终止")
        }
        return ToolOutcome(
            status: .error, errorKind: .toolFailed,
            message: "任务不在了（可能已结束或重启过）：\(id)"
        )
    }

    // MARK: - P6.3 技能 / 修订工具

    private static func latestUserSeq(_ events: [LedgerEvent]) -> Int64? {
        events.filter { $0.type == .userMessage }.map(\.seq).max()
    }

    private static func revisionOutcome(for error: GrowthGateError) -> ToolOutcome {
        switch error {
        case .noEvidence:
            return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: "至少给一条证据 seq")
        case .evidenceNotFound(let seq):
            return ToolOutcome(
                status: .error, errorKind: .toolInvalidArgs,
                message: "证据 seq \(seq) 不存在"
            )
        case .evidenceIsOwnWords(let seq):
            return ToolOutcome(
                status: .error, errorKind: .toolInvalidArgs,
                message: "证据 seq \(seq) 是自己的话，不能当证据"
            )
        case .invalidArgs(let message):
            return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: message)
        case .frozen:
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "成长已冻结：先解冻才能修订（growth.freeze false）"
            )
        case .budgetExhausted:
            return ToolOutcome(
                status: .error, errorKind: .budgetExceeded,
                message: "这周的自动修订用完了（最多 3 条 / ISO 周）"
            )
        case .notProposed:
            return ToolOutcome(
                status: .error, errorKind: .toolFailed, message: "没有对应的待审提案"
            )
        case .alreadyDecided(let id):
            return ToolOutcome(
                status: .error, errorKind: .toolFailed, message: "提案 \(id) 已经决定了"
            )
        }
    }

    private static func revisionAppliedSummary(tool: String, args: JSONValue) -> String {
        switch tool {
        case "style.note":
            return "记下一条默契：\(args.string("trait"))"
        case "procedural.learn":
            return "学到一个做法：\(args.string("name"))"
        case "prospective.add":
            return "记住承诺：\(args.string("title"))"
        case "relationship.propose":
            return "记住关系：\(args.string("name"))"
        case "user_model.propose":
            return "记下关于你：\(args.string("topic"))"
        default:
            return tool
        }
    }

    /// 确认卡上的时间：ISO8601 → 本地 `yyyy-MM-dd HH:mm`；空 = 未定；解析不了原样。
    private static func displayTime(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "未定" }
        guard let date = Timestamp.parse(trimmed) else { return trimmed }
        return Timestamp.minuteString(from: date)
    }

    private static func confirmPreview(
        tool: String, args: JSONValue, evidence: [Int64]
    ) -> ApprovalPreview {
        switch tool {
        case "prospective.add":
            let title = args.string("title")
            let due = Self.displayTime(args.string("due_at"))
            let expire = Self.displayTime(args.string("expire_at"))
            return ApprovalPreview(
                title: "我想记住这个承诺：\(title)",
                lines: ["时间：\(due)", "到期作废：\(expire)"],
                effect: "write",
                note: "确认后不衰减、到期触发；30 分钟不点默认拒"
            )
        case "relationship.propose":
            let name = args.string("name")
            let rel = args.string("rel")
            let rawPrivacy = args.string("privacy")
            let privacy = rawPrivacy.isEmpty ? "normal" : rawPrivacy
            return ApprovalPreview(
                title: "我想记下关系：\(name)",
                lines: ["关系：\(rel)", "隐私：\(privacy)"],
                effect: "write",
                note: "确认后不衰减、到期触发；30 分钟不点默认拒"
            )
        case "user_model.propose":
            let topic = args.string("topic")
            let statement = args.string("statement")
            let evidenceText = evidence.map { "seq \($0)" }.joined(separator: "、")
            return ApprovalPreview(
                title: "我想记下关于你的：\(topic)",
                lines: [statement, "证据：\(evidenceText)"],
                effect: "write",
                note: "确认后记为事实；推断不会自动升格，除非你明说；30 分钟不点默认拒"
            )
        default:
            return ApprovalPreview(
                title: tool, lines: [], effect: "write", note: "30 分钟不点默认拒"
            )
        }
    }

    /// `skill.load`：按名字读 `<home>/skills/<name>/SKILL.md`；正文原样交给落账（16k 截断在 `record`），
    /// 进上下文包 `<untrusted source="skill:<name>">`。
    private func performSkillLoad(_ args: JSONValue) throws -> ToolOutcome {
        let name = args.string("name")
        let asciiAllowed = name.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
                || scalar == "-" || scalar == "_" || scalar == "."
        }
        guard !name.isEmpty, name.count <= 120, asciiAllowed,
              !name.contains(".."), !name.contains("/"), !name.contains("\\") else {
            return ToolOutcome(
                status: .error, errorKind: .toolInvalidArgs,
                message: "没有这个技能：\(name)"
            )
        }
        let path = AppPaths.skillsDirectory(root: home)
            .appending(path: name, directoryHint: .isDirectory)
            .appending(path: "SKILL.md")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path.path, isDirectory: &isDir),
              !isDir.boolValue,
              let data = try? Data(contentsOf: path),
              let text = String(data: data, encoding: .utf8) else {
            return ToolOutcome(
                status: .error, errorKind: .toolInvalidArgs,
                message: "没有这个技能：\(name)"
            )
        }
        return ToolOutcome(
            status: .ok, content: text, summary: "读了技能 \(name)",
            untrustedSource: "skill:\(name)"
        )
    }

    /// 自动修订（`style.note` / `procedural.learn`）：校验 → 共用 3 条/ISO 周预算 → 写 `propose` + `apply`
    /// （超预算写 `propose` + `reject(reason:"budget")`，不生效）。
    private func performAutoRevision(
        tool: String, args: JSONValue, callID: String, callSeq: Int64, turn: String?
    ) async throws -> ToolOutcome {
        let events = try reader.readAll()
        let evidence: [Int64]
        if tool == "style.note" {
            evidence = args.int64Array("evidence")
        } else if let seq = Self.latestUserSeq(events) {
            evidence = [seq]
        } else {
            evidence = []
        }
        if let error = GrowthGate.validateProposal(
            tool: tool, args: args, evidence: evidence, events: events
        ) {
            return Self.revisionOutcome(for: error)
        }
        let proposalID = GrowthGate.proposalID(callSeq: callSeq)
        let allowed: Bool
        if GrowthGate.autoRevisionOverBudget(events: events, now: clock.now()) {
            allowed = false
        } else {
            allowed = await usageMeter.tryConsume(UsageMeter.autoRevisionKind)
        }
        let proposeEvent = try await writer.appendGrowth(
            op: "propose", tool: tool, proposalID: proposalID,
            args: args, evidence: evidence, source: .assistant
        )
        try projector.apply(proposeEvent)
        if !allowed {
            let rejectEvent = try await writer.appendGrowth(
                op: "reject", tool: tool, proposalID: proposalID,
                args: args, evidence: evidence, reason: "budget", source: .assistant
            )
            try projector.apply(rejectEvent)
            return Self.revisionOutcome(for: .budgetExhausted)
        }
        let applyEvent = try await writer.appendGrowth(
            op: "apply", tool: tool, proposalID: proposalID,
            args: args, evidence: evidence, source: .assistant
        )
        try projector.apply(applyEvent)
        let summary = Self.revisionAppliedSummary(tool: tool, args: args)
        return ToolOutcome(status: .ok, content: summary, summary: summary)
    }

    /// `question.ask`：历史同题（含 `ask`）归一化去重 → 与 `ask` 共用 ≤2 次/天预算 →
    /// 落 `tool_result(pending_answer)` + `approval(requested, tool:"ask")`；不写 growth。
    private func performQuestionAsk(
        args: JSONValue, callID: String, callSeq: Int64
    ) async throws -> ToolOutcome {
        let question = args.string("question")
        let events = try reader.readAll()
        if QuestionLedger.hasAsked(question, events: events) {
            return ToolOutcome(
                status: .error, errorKind: .toolInvalidArgs,
                message: "这个问题已经问过了，不重问"
            )
        }
        guard await usageMeter.tryConsume("ask") else {
            return ToolOutcome(
                status: .error, errorKind: .budgetExceeded,
                message: "今天问询次数用完了（每天最多 \(UsageMeter.askDailyLimit) 次），先不问了"
            )
        }
        let options = (args["options"]?.arrayValue ?? []).compactMap(\.stringValue)
        let id = idGen.entityID(prefix: "ask_")
        let expires = Timestamp.string(from: clock.now().addingTimeInterval(approvalTTL))
        let preview = ApprovalPreview(
            title: question,
            lines: options,
            effect: "ask",
            note: "30 分钟不答就算过期，不重问"
        )
        let approval = ApprovalPayload(
            id: id, callID: callID, callSeq: callSeq, tool: "ask",
            preview: preview, status: .requested, expiresAt: expires
        )
        return ToolOutcome(
            status: .pendingAnswer, content: "", summary: question,
            message: "等你回答：\(question)", approvalID: id, approval: approval
        )
    }

    /// 确认型修订工具（`prospective.add` / `relationship.propose` / `user_model.propose`）：
    /// 未批准 → 24h 拒绝记忆 → 校验证据 → 写 `growth(propose)` + 出确认卡；
    /// 批准后回放（`approved == true`）→ 写 `growth(apply)` + 回执（冻结门已在外层拦）。
    private func performConfirmRevision(
        tool: String, args: JSONValue, callID: String, callSeq: Int64,
        approved: Bool, approvalID: String?
    ) async throws -> ToolOutcome {
        if approved {
            if let approvalID {
                return try await applyConfirmRevision(tool: tool, args: args, approvalID: approvalID)
            }
            // 完全访问模式：无确认卡直接生效（仍过证据门，落 propose + apply）
            return try await autoApplyConfirmRevision(tool: tool, args: args, callSeq: callSeq)
        }
        if (try? await approvals.recentlyRejected(tool: tool, arguments: args)) == true {
            return ToolOutcome(
                status: .denied,
                message: "这个动作 24 小时内被拒过，不重复问；换个做法或先问我"
            )
        }
        let events = try reader.readAll()
        let evidence: [Int64]
        if tool == "user_model.propose" {
            evidence = args.int64Array("evidence")
        } else if let seq = Self.latestUserSeq(events) {
            evidence = [seq]
        } else {
            evidence = []
        }
        if let error = GrowthGate.validateProposal(
            tool: tool, args: args, evidence: evidence, events: events
        ) {
            return Self.revisionOutcome(for: error)
        }
        let proposalID = GrowthGate.proposalID(callSeq: callSeq)
        let proposeEvent = try await writer.appendGrowth(
            op: "propose", tool: tool, proposalID: proposalID,
            args: args, evidence: evidence, source: .assistant
        )
        try projector.apply(proposeEvent)
        let preview = Self.confirmPreview(tool: tool, args: args, evidence: evidence)
        let id = idGen.entityID(prefix: "appr_")
        let expires = Timestamp.string(from: clock.now().addingTimeInterval(approvalTTL))
        let approval = ApprovalPayload(
            id: id, callID: callID, callSeq: callSeq, tool: tool,
            preview: preview, status: .requested, expiresAt: expires
        )
        return ToolOutcome(
            status: .pendingApproval, content: "", summary: preview.title,
            message: "等你确认：\(preview.title)", approvalID: id, approval: approval
        )
    }

    /// 完全访问模式下的确认型修订（`prospective.add` / `relationship.propose` / `user_model.propose`）：
    /// 不走确认卡，仍先过证据 / 参数校验，再按当前 `callSeq` 落 `growth(propose)` + `growth(apply)`（来源 `.assistant`）。
    private func autoApplyConfirmRevision(
        tool: String, args: JSONValue, callSeq: Int64
    ) async throws -> ToolOutcome {
        let events = try reader.readAll()
        let evidence: [Int64]
        if tool == "user_model.propose" {
            evidence = args.int64Array("evidence")
        } else if let seq = Self.latestUserSeq(events) {
            evidence = [seq]
        } else {
            evidence = []
        }
        if let error = GrowthGate.validateProposal(
            tool: tool, args: args, evidence: evidence, events: events
        ) {
            return Self.revisionOutcome(for: error)
        }
        let proposalID = GrowthGate.proposalID(callSeq: callSeq)
        let proposeEvent = try await writer.appendGrowth(
            op: "propose", tool: tool, proposalID: proposalID,
            args: args, evidence: evidence, source: .assistant
        )
        try projector.apply(proposeEvent)
        let applyEvent = try await writer.appendGrowth(
            op: "apply", tool: tool, proposalID: proposalID,
            args: args, evidence: evidence, source: .assistant
        )
        try projector.apply(applyEvent)
        let summary = Self.revisionAppliedSummary(tool: tool, args: args)
        if tool == "prospective.add" {
            let prospectID = "p_\(applyEvent.seq)"
            return ToolOutcome(
                status: .ok,
                content: "\(summary)（承诺 \(prospectID)）",
                summary: summary,
                meta: .object(["prospect_id": .string(prospectID)])
            )
        }
        return ToolOutcome(status: .ok, content: summary, summary: summary)
    }

    private func applyConfirmRevision(
        tool: String, args: JSONValue, approvalID: String?
    ) async throws -> ToolOutcome {
        guard let approvalID,
              let row = try projector.approvals().first(where: { $0.id == approvalID }) else {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed, message: "找不到要执行的确认卡"
            )
        }
        let proposalID = GrowthGate.proposalID(callSeq: row.callSeq)
        let proposal = try projector.growthProposal(id: proposalID)
        let evidence = proposal?.evidence ?? args.int64Array("evidence")
        let applyEvent = try await writer.appendGrowth(
            op: "apply", tool: tool, proposalID: proposalID,
            args: args, evidence: evidence, source: .user
        )
        try projector.apply(applyEvent)
        let summary = Self.revisionAppliedSummary(tool: tool, args: args)
        if tool == "prospective.add" {
            // 落账即投影出 `p_<growth apply seq>`；回执带 id，模型随后 wake.schedule 用 prospective_id 绑定而不是再用 title 新建
            let prospectID = "p_\(applyEvent.seq)"
            return ToolOutcome(
                status: .ok,
                content: "\(summary)（承诺 \(prospectID)）",
                summary: summary,
                meta: .object(["prospect_id": .string(prospectID)])
            )
        }
        return ToolOutcome(status: .ok, content: summary, summary: summary)
    }

    /// `growth.freeze`：状态翻转才写 `growth(freeze|unfreeze)`；同状态幂等零写入。
    private func performGrowthFreeze(_ args: JSONValue) async throws -> ToolOutcome {
        let frozen = args.bool("frozen")
        let events = try reader.readAll()
        let current = RevisionState.isFrozen(events: events)
        let meta: JSONValue = .object(["frozen": .bool(frozen)])
        if current == frozen {
            let text = frozen ? "成长已冻结" : "成长未冻结"
            return ToolOutcome(status: .ok, content: text, summary: text, meta: meta)
        }
        let event = try await writer.appendGrowth(
            op: frozen ? "freeze" : "unfreeze", tool: "growth.freeze",
            args: args, source: .assistant
        )
        try projector.apply(event)
        let summary = frozen ? "冻结成长" : "解冻成长"
        return ToolOutcome(
            status: .ok,
            content: frozen ? "已冻结成长：先停在当前版本" : "已解冻成长：修订恢复",
            summary: summary,
            meta: meta
        )
    }

    // MARK: - 问询卡 ask（P3.5）

    /// `ask`：预算（`UsageMeter` 2 次/天）+ 同日同题去重 → 落 `tool_result(pending_answer)` + `approval(requested)`；即停回合。
    private func performAsk(_ args: JSONValue, callID: String, callSeq: Int64) async -> ToolOutcome {
        let question = args.string("question")
        if (try? await approvals.askAlreadyToday(question: question)) == true {
            return ToolOutcome(
                status: .error, errorKind: .budgetExceeded,
                message: "这个问题今天已经问过了，不重问"
            )
        }
        guard await usageMeter.tryConsume("ask") else {
            return ToolOutcome(
                status: .error, errorKind: .budgetExceeded,
                message: "今天问询次数用完了（每天最多 \(UsageMeter.askDailyLimit) 次），先不问了"
            )
        }
        let options = (args["options"]?.arrayValue ?? []).compactMap(\.stringValue)
        let id = idGen.entityID(prefix: "ask_")
        let expires = Timestamp.string(from: clock.now().addingTimeInterval(approvalTTL))
        let preview = ApprovalPreview(
            title: question,
            lines: options,
            effect: "ask",
            note: "30 分钟不答就算过期，不重问"
        )
        let approval = ApprovalPayload(
            id: id, callID: callID, callSeq: callSeq, tool: "ask",
            preview: preview, status: .requested, expiresAt: expires
        )
        return ToolOutcome(
            status: .pendingAnswer, content: "", summary: question,
            message: "等你回答：\(question)", approvalID: id, approval: approval
        )
    }

    // MARK: - 生图（P3.6 generate_image）

    /// 未批准：按 `args + 当前档位` 现算确认卡预览（prompt 原文 / `1K · 1:1` / 档位 + 单价 / 副作用）。
    /// 已批准：读 `meta.image` 定档位 → 调 MiniMax（不重试）→ 验图 → 落 `blobs/<sha256>` →
    /// `tool_result(ok, blob, meta{quality,width,height,price_cny})`，base64 不进上下文 / 账本 / 快照；
    /// `UsageMeter` 记 1 张 + 人民币金额（不设上限）。
    private func performGenerateImage(
        _ args: JSONValue, callID: String, callSeq: Int64, approved: Bool
    ) async -> ToolOutcome {
        let prompt = args.string("prompt")
        let quality = ImageQualityConfig.load(projector: projector).quality
        guard approved else {
            let preview = ApprovalPreview(
                title: quality.imagePreviewTitle,
                lines: [prompt, "1K · 1:1", quality.imageTierLine],
                effect: "external",
                note: "调用 MiniMax 生图，按张计费，不可撤回"
            )
            return await requestApproval(
                callID: callID, callSeq: callSeq, tool: "generate_image", args: args, preview: preview
            )
        }
        guard let key = minimaxKeyProvider() else {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "没配 MiniMax key（生图不可用）"
            )
        }
        do {
            let image = try await ImageGenTool(
                key: key, baseURL: imageBaseURL, session: imageSession
            ).generate(prompt: prompt, quality: quality)
            let ref: BlobRef
            do {
                ref = try blobs.put(data: image.data, mime: image.mime)
            } catch let error as BlobStoreError {
                return ToolOutcome(status: .error, errorKind: .toolFailed, message: error.description)
            }
            let size = "\(image.width)×\(image.height)"
            let exported = exportGeneratedImage(image.data, mime: image.mime)
            let sha8 = ref.sha256.prefix(8)
            let meta: JSONValue = .object([
                "quality": .string(quality.rawValue),
                "width": .int(Int64(image.width)),
                "height": .int(Int64(image.height)),
                "price_cny": .double(quality.priceCNY),
            ])
            _ = await usageMeter.tryConsume("generate_image")
            await usageMeter.recordSpend("generate_image", cny: quality.priceCNY)
            let content: String
            if let exported {
                content = "图已存好 · \(size) · 存到 \(exported.path)（blob \(sha8)…；图不在上下文里）"
            } else {
                content = "图已存好 · \(size) · blob \(sha8)…（图不在上下文里）"
            }
            return ToolOutcome(
                status: .ok,
                content: content,
                summary: "画好一张图 · \(size)",
                blob: ref,
                meta: meta
            )
        } catch let error as ImageGenError {
            if case .cancelled = error { return Self.cancelledOutcome() }
            return ToolOutcome(status: .error, errorKind: error.errorKind, message: error.message)
        } catch is CancellationError {
            return Self.cancelledOutcome()
        } catch {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "生图出错：\(error.localizedDescription)"
            )
        }
    }

    /// 把生成图另存一份到用户找得到的地方：第一个工作区授权根下的 `Images/`（如 `~/Desktop/Images/mangoz-时间戳.jpg`）。
    /// 仅当根存在且写成功才返回路径；失败 / 没有工作区根时仍保留 blob，不影响生图结果。
    private func exportGeneratedImage(_ data: Data, mime: String) -> URL? {
        guard let root = workspaceRoots.first else { return nil }
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return nil }
        let dir = root.appending(path: "Images", directoryHint: .isDirectory)
        let ext = mime.contains("png") ? "png" : (mime.contains("webp") ? "webp" : "jpg")
        let name = "mangoz-\(Timestamp.fileStamp(from: clock.now())).\(ext)"
        let url = dir.appending(path: name)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - Web（DeepSeek 独立 Search & Fetch API）

    private func performWebSearch(_ args: JSONValue, key: String?) async throws -> ToolOutcome {
        guard let key else {
            return ToolOutcome(status: .error, errorKind: .toolFailed, message: "没配 DeepSeek key（联网工具不可用）")
        }
        let query = args.string("query")
        let count = min(max(args.optionalInt("count") ?? 5, 1), 5)
        do {
            let hits = try await SearchClient(key: key, policy: webRetry)
                .search(query, count: count, needContent: false)
            if hits.isEmpty {
                return ToolOutcome(
                    status: .ok,
                    content: "没有搜到结果（换个关键词，或直接 web.fetch 给定链接）",
                    summary: "没搜到", untrustedSource: "web.search"
                )
            }
            let lines = hits.enumerated().map { index, hit -> String in
                var block = "\(index + 1). \(hit.title.isEmpty ? "（无标题）" : hit.title)\n   \(hit.url)"
                var meta: [String] = []
                if let site = hit.siteName, !site.isEmpty { meta.append(site) }
                if let date = hit.date, !date.isEmpty { meta.append(date) }
                if let score = hit.score { meta.append(String(format: "score %.2f", score)) }
                if let authority = hit.authority { meta.append("authority \(authority)") }
                if !meta.isEmpty { block += "\n   " + meta.joined(separator: " · ") }
                let summary = hit.summary.isEmpty ? (hit.body ?? "") : hit.summary
                if !summary.isEmpty {
                    block += "\n   " + TextBudget.preview(summary, limit: 300)
                }
                return block
            }
            return ToolOutcome(
                status: .ok, content: lines.joined(separator: "\n\n"),
                summary: "搜到 \(hits.count) 条结果", untrustedSource: "web.search"
            )
        } catch let error as WebToolError {
            return ToolOutcome(status: .error, errorKind: error.errorKind, message: error.message)
        } catch {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "搜索失败：\(error.localizedDescription)"
            )
        }
    }

    private func performWebFetch(_ args: JSONValue, key: String?) async throws -> ToolOutcome {
        guard let key else {
            return ToolOutcome(status: .error, errorKind: .toolFailed, message: "没配 DeepSeek key（联网工具不可用）")
        }
        let rawURL = args.string("url")
        do {
            _ = try UrlGuard.validate(rawURL)
        } catch let error as UrlGuardError {
            return ToolOutcome(status: .denied, message: error.message)
        } catch {
            return ToolOutcome(status: .denied, message: "网址不合法")
        }
        do {
            let page = try await FetchClient(key: key, policy: webRetry).fetch(rawURL)
            let title = page.title.isEmpty ? page.url.absoluteString : page.title
            var content = "\(title)\n\(page.url.absoluteString)\n\n\(page.markdown)"
            if page.omittedLines > 0 {
                content += "\n…（截断 \(page.omittedLines) 行）"
            }
            return ToolOutcome(
                status: .ok, content: content,
                summary: "读了《\(title)》\(page.markdown.count) 字",
                untrustedSource: "web.fetch"
            )
        } catch let error as WebToolError {
            return ToolOutcome(status: .error, errorKind: error.errorKind, message: error.message)
        } catch {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "读取失败：\(error.localizedDescription)"
            )
        }
    }

    // MARK: - 小工具

    /// 可取消地跑一条 shell：取消时 `SIGKILL` 整个进程组并抛 `CancellationError`。
    static func runShellCancellable(
        command: String, cwd: URL, timeout: TimeInterval
    ) async throws -> ShellResult {
        let control = ShellCancelControl()
        let task = Task.detached(priority: .userInitiated) {
            ShellRunner.run(
                command: command, cwd: cwd, timeout: timeout,
                onSpawn: { pid in control.spawned(pid) }
            )
        }
        return try await withTaskCancellationHandler {
            let result = await task.value
            if control.isCancelled {
                throw CancellationError()
            }
            return result
        } onCancel: {
            control.cancel()
            task.cancel()
        }
    }

    static func snippet(_ text: String, limit: Int) -> String {
        let flattened = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard flattened.count > limit else { return flattened }
        return String(flattened.prefix(limit)) + "…"
    }

    static func byteSize(_ url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return "\(size) 字节"
    }

    static func relativePath(of url: URL, under rootPath: String) -> String {
        let root = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
        let path = url.path
        // 临时目录常见 `/var/...` 与枚举返回的 `/private/var/...` 两种写法
        var candidates = [root]
        if root.hasPrefix("/private/") {
            candidates.append(String(root.dropFirst("/private".count)))
        } else {
            candidates.append("/private" + root)
        }
        for candidate in candidates where path.hasPrefix(candidate + "/") {
            return String(path.dropFirst(candidate.count + 1))
        }
        return url.lastPathComponent
    }

    static func globMatch(_ pattern: String, _ name: String) -> Bool {
        let escaped = pattern.map { character -> String in
            switch character {
            case "*": return "[^/]*"
            case "?": return "[^/]"
            case ".", "+", "(", ")", "[", "]", "{", "}", "^", "$", "|", "\\":
                return "\\\(character)"
            default:
                return String(character)
            }
        }.joined()
        return name.range(of: "^\(escaped)$", options: .regularExpression) != nil
    }

    static func occurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchStart = haystack.startIndex
        while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            count += 1
            searchStart = range.upperBound
        }
        return count
    }
}

/// 可取消 shell 的进程组开关：取消发生在 spawn 前 / 后都能立刻杀掉子进程组。
private final class ShellCancelControl: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var cancelled = false

    func spawned(_ pid: pid_t) {
        lock.lock()
        self.pid = pid
        let alreadyCancelled = cancelled
        lock.unlock()
        if alreadyCancelled {
            Self.terminate(pid)
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let pid = self.pid
        lock.unlock()
        if pid > 0 {
            Self.terminate(pid)
        }
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    private static func terminate(_ pid: pid_t) {
        kill(-pid, SIGKILL)
        kill(pid, SIGKILL)
    }
}
