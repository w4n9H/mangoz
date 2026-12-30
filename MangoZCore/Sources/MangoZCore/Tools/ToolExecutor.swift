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
    /// P7.4：能力档（工具箱 / 连接器读写的能力开关；缺省 `.steady`）
    private let capabilities: CapabilityProfile
    /// P8.2：工作台任务板（nil = 未接入：`work_*` 工具返回 `workbench_not_connected`）
    private let workbench: TaskBoard?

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
        workbench: TaskBoard? = nil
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
        self.workbench = workbench
    }

    // MARK: - 只读批判定（P3.4 loop）

    /// loop 的只读并发批判定：`effect == .read` 且 `gate == .auto`（动态 effect 按真实参数判；未知工具不分批）。
    public func isReadOnly(tool: String, arguments: JSONValue) -> Bool {
        guard let spec = ToolRegistry.spec(named: tool) else { return false }
        let plan = planEffect(tool: tool, spec: spec, args: arguments)
        return plan.effect == .read && plan.gate == .auto
    }

    /// 「完全访问」档位（`meta.access == full_access` 且未过期）：跳过审批确认卡、醒来回合放开只读闸。
    /// 即时读投影（切换模式后无需重建执行器）。
    public func allowsFullAccess() -> Bool {
        AccessConfig.load(projector: projector, now: clock.now()).mode == .fullAccess
    }

    /// P9.2：当前是否属于「免确认卡」档位——完全访问，或时间盒（30 分钟）有效期内。
    /// 过期的时间盒即时按普通模式算；醒来回合只读闸对这两档放开。
    public func allowsElevatedAccess() -> Bool {
        AccessConfig.load(projector: projector, now: clock.now()).isElevated(now: clock.now())
    }

    /// P9.2：时间盒到期回落留痕（幂等；只在 meta 仍是过期的 `time_boxed` 时写一次）。
    private func expireTimeBoxIfNeeded() async {
        guard AccessConfig.rawLoad(projector: projector).needsExpiryTrace(now: clock.now()) else { return }
        _ = try? await AccessExpiry.shared.expireIfNeeded(
            projector: projector, writer: writer, now: clock.now()
        )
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

        // ① 查名字：不在本轮可调工具里（未启用 / 按需 / 禁名 / 未配 key 时 web_*）→ 连 tool_call 都不写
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

        // ③ 定 effect（`shell_run` / `job` 由真实参数判）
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
                // ⑤ 按 effect 放行：`fullAccess` / 有效期内时间盒复用批准后回放路径（`approved: true` + stage 2），
                // 跳过写 / 删 / 命令 / 后台任务 / 生图 / 连接器写 / 订阅 / 成长确认的出卡分支，
                // 也不查 24h 拒绝记忆；参数校验、PathGate 硬边界、冻结门、计费记录照旧。
                // P9.2：不可逆动作在**所有档位**至少确认一次——`irreversible` 绝不自动批准（含 `work_merge` / `work_discard`）；
                // 时间盒到期后先写回落留痕，再按普通模式（即时生效）过闸。
                // `wake_schedule` 单独走自己的预算路径（未超限照常消费；超限时在 performWakeSchedule 内按已批准直接受理）。
                await expireTimeBoxIfNeeded()
                let elevated = allowsElevatedAccess()
                let autoApproved = elevated && plan.effect != .irreversible && tool != "wake_schedule"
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

        // P7.4：这张被批准的卡是第几段确认 / 幂等键（`connector_call` 两段确认与写幂等用）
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

    /// 醒来回合里除 `read` 档、`wake_schedule`、`self_note`、`wake_manage` 外的调用：不执行，仍落 `tool_call` + `tool_result(error)`。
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
        let message = "醒来回合只读：\(tool) 不能在这里调用，只允许 read 档工具、wake_schedule、self_note 和 wake_manage"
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
        let content = Self.truncateResult(outcome.content)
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
            // P9.2：审批卡来源标记——本回合上下文含外部不可信内容、或卡由连接器调用产生时打标记
            // （只做提示，不自动改 effect；`ask` 问询卡不打）。
            var marked = approval
            if marked.tool != "ask", !marked.preview.external,
               hasExternalContext(turn: turn, beforeSeq: callSeq, approvalTool: marked.tool) {
                marked.preview.external = true
            }
            let approvalEvent = try await writer.appendApproval(marked, turn: turn)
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

    /// P9.2：结果会包 `<untrusted>` 的工具（与 `record()` 的 `untrustedSource` 对应；审批卡来源提示用）。
    static let untrustedResultTools: Set<String> = [
        "read", "grep", "shell_run", "job", "web_search", "web_fetch", "connector_call",
        WorkTools.diffName,
    ]

    /// P9.2：当前卡是否由外部不可信内容触发——本回合在本次调用之前已有成功的、结果会包 `<untrusted>` 的工具结果，
    /// 或当前卡本身就是连接器调用（`connector_call`）。只做提示，不自动改 effect。
    private func hasExternalContext(
        turn: String?, beforeSeq callSeq: Int64, approvalTool tool: String
    ) -> Bool {
        if tool == "connector_call" { return true }
        guard let turn, !turn.isEmpty else { return false }
        // P10.5 补（M3）：只查同 turn、callSeq 之前的 tool_result，不再全量读账本
        guard let results = try? projector.toolResults(turns: [turn], beforeSeq: callSeq) else {
            return false
        }
        return results.contains { event in
            let payload = ToolResultPayload(json: event.payload)
            return payload.status == .ok && Self.untrustedResultTools.contains(payload.tool)
        }
    }

    private struct EffectPlan {
        let effect: Effect
        let gate: GatePolicy
        let shellVerdict: ShellVerdict?
        /// P9.1：降级 / 拒绝说明（确认卡展示）
        let shellNote: String?

        init(
            effect: Effect, gate: GatePolicy, shellVerdict: ShellVerdict?, shellNote: String? = nil
        ) {
            self.effect = effect
            self.gate = gate
            self.shellVerdict = shellVerdict
            self.shellNote = shellNote
        }
    }

    private func planEffect(tool: String, spec: ToolSpec, args: JSONValue) -> EffectPlan {
        switch tool {
        case "shell_run":
            let evaluation = ShellClassifier.evaluate(
                args.string("command"),
                cwd: gate.expand(args.string("cwd", default: ".")),
                gate: gate
            )
            switch evaluation.verdict {
            case .read:
                return EffectPlan(effect: .read, gate: .auto, shellVerdict: .read, shellNote: evaluation.note)
            case .write:
                return EffectPlan(effect: .write, gate: .confirm, shellVerdict: .write, shellNote: evaluation.note)
            case .irreversible:
                return EffectPlan(
                    effect: .irreversible, gate: .doubleConfirm, shellVerdict: .irreversible,
                    shellNote: evaluation.note
                )
            case .denied(let reason):
                return EffectPlan(
                    effect: .write, gate: .confirm, shellVerdict: .denied(reason: reason),
                    shellNote: evaluation.note
                )
            }
        case "job":
            switch args.string("action") {
            case "start":
                let evaluation = ShellClassifier.evaluate(
                    args.string("command"),
                    cwd: gate.expand(args.string("cwd", default: ".")),
                    gate: gate
                )
                switch evaluation.verdict {
                case .irreversible:
                    return EffectPlan(
                        effect: .irreversible, gate: .doubleConfirm, shellVerdict: evaluation.verdict,
                        shellNote: evaluation.note
                    )
                default:
                    // 起后台任务本身就是写动作：永远先确认（包括只读命令）
                    return EffectPlan(
                        effect: .write, gate: .confirm, shellVerdict: evaluation.verdict,
                        shellNote: evaluation.note
                    )
                }
            case "status":
                return EffectPlan(effect: .read, gate: .auto, shellVerdict: nil)
            case "cancel":
                return EffectPlan(effect: .write, gate: .auto, shellVerdict: nil)
            default:
                // 非法 action：按只读处理，执行体返回参数错误
                return EffectPlan(effect: .read, gate: .auto, shellVerdict: nil)
            }
        case "connector_call":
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
        // P6.3 冻结门：6 个修订工具在冻结期一律拒绝（不校验、不落提案、不出卡；解冻在设置「成长」页开关）
        // P10.5 补（M3）：只查最后一条冻结 / 解冻操作，不再全量读账本
        if GrowthGate.revisionToolNames.contains(tool),
           try RevisionState.isFrozen(projector: projector) {
            return Self.revisionOutcome(for: .frozen)
        }
        switch tool {
        case "style_note", "procedural_learn":
            return try await performAutoRevision(
                tool: tool, args: args, callID: callID, callSeq: callSeq, turn: turn
            )
        case "question_ask":
            return try await performQuestionAsk(
                args: args, callID: callID, callSeq: callSeq
            )
        case "prospective_add", "relationship_propose", "user_model_propose", "memory_merge":
            return try await performConfirmRevision(
                tool: tool, args: args, callID: callID, callSeq: callSeq,
                approved: approved, approvalID: approvalID
            )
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
        case "shell_run":
            return try await performShell(
                args, spec: spec, effect: effect, plan: plan,
                callID: callID, callSeq: callSeq, approved: approved
            )
        case "job":
            return try await performJob(
                args, effect: effect, plan: plan,
                callID: callID, callSeq: callSeq, approved: approved
            )
        case "web_search":
            return try await performWebSearch(args, key: key)
        case "web_fetch":
            return try await performWebFetch(args, key: key)
        case "ask":
            return await performAsk(args, callID: callID, callSeq: callSeq)
        case "generate_image":
            return await performGenerateImage(
                args, callID: callID, callSeq: callSeq, approved: approved
            )
        case "narrative_read":
            return try await SelfTools.narrativeRead(args: args, projector: projector, clock: clock)
        case "pointer":
            return try await SelfTools.pointer(
                args: args, projector: projector, gate: gate, clock: clock,
                idGen: idGen, key: key, retry: webRetry
            )
        case "wake_schedule":
            return await performWakeSchedule(
                args, callID: callID, callSeq: callSeq, turn: turn,
                approved: approved, approvalID: approvalID, approvalSeq: approvalSeq
            )
        case "self_note":
            return try await SelfNoteTools.perform(
                args: args, projector: projector, writer: writer,
                clock: clock, idGen: idGen, turn: turn
            )
        case "wake_manage":
            return await performWakeManage(args, callSeq: callSeq, turn: turn)
        case "connector_list":
            return await performConnectorList()
        case "connector_call":
            return await performConnectorCall(
                args, callID: callID, callSeq: callSeq,
                approved: approved, approvalID: approvalID,
                approvalStage: approvalStage, approvalIdem: approvalIdem
            )
        case WorkTools.delegateName:
            return await performWorkDelegate(args)
        case WorkTools.statusName:
            return await performWorkStatus(args)
        case WorkTools.continueName:
            return await performWorkContinue(args)
        case WorkTools.stopName:
            return await performWorkStop(args)
        case WorkTools.diffName:
            return await performWorkDiff(args)
        case WorkTools.mergeName:
            return await performWorkMerge(
                args, callID: callID, callSeq: callSeq,
                approved: approved, approvalID: approvalID,
                approvalIdem: approvalIdem
            )
        case WorkTools.discardName:
            return await performWorkDiscard(
                args, callID: callID, callSeq: callSeq,
                approved: approved, approvalID: approvalID,
                approvalIdem: approvalIdem
            )
        default:
            return ToolOutcome(status: .error, errorKind: .toolFailed, message: "工具 \(tool) 还没接入")
        }
    }

    // MARK: - 唤醒工具 wake_schedule（P4.4）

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
            if allowsElevatedAccess() {
                // 完全访问 / 有效期内时间盒：自唤醒日预算溢出不弹卡，按已批准路径直接受理（计入溢出；预算不放开）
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
                callID: callID, callSeq: callSeq, tool: "wake_schedule",
                args: args, preview: preview
            )
        }
    }

    // MARK: - 自唤醒管理 wake_manage（P11.2）

    private func performWakeManage(
        _ args: JSONValue, callSeq: Int64, turn: String?
    ) async -> ToolOutcome {
        guard let wakeScheduler else {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "唤醒调度器还没接入，管不了自唤醒"
            )
        }
        let result = await wakeScheduler.manageWakes(
            arguments: args, callSeq: callSeq, turn: turn
        )
        switch result {
        case .done(let content, let summary, let meta):
            return ToolOutcome(status: .ok, content: content, summary: summary, meta: meta)
        case .failed(let status, let kind, let message):
            return ToolOutcome(status: status, errorKind: kind, message: message)
        case .pendingApproval:
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "wake_manage 不出确认卡"
            )
        }
    }

    // MARK: - 连接器（P7.4 connector_list / connector_call）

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
                    var object: [String: JSONValue] = [
                        "name": .string(spec.name),
                        "title": .string(spec.title),
                        "effect": .string(spec.effect.rawValue),
                        "scope": .string(spec.scope),
                    ]
                    if let hint = spec.argsHint, !hint.isEmpty {
                        object["args_hint"] = .string(hint)
                    }
                    return .object(object)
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
                callID: callID, callSeq: callSeq, tool: "connector_call", args: args,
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
                callID: callID, callSeq: callSeq, tool: "connector_call", args: args,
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

    // MARK: - P8.2 工作台工具（7 个 work_*）

    private func workOutcome(_ error: WorkBoardError) -> ToolOutcome {
        switch error {
        case .argsInvalid(let message), .notFound(let message), .stateConflict(let message):
            return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: message)
        case .sandboxUnavailable(let message):
            return ToolOutcome(status: .error, errorKind: .toolFailed, message: "sandbox_unavailable：\(message)")
        case .modelUnavailable(let message):
            return ToolOutcome(status: .error, errorKind: .toolFailed, message: "model_unavailable：\(message)")
        case .worktreeFailed(let message):
            return ToolOutcome(status: .error, errorKind: .toolFailed, message: "worktree_failed：\(message)")
        case .mergeConflict(let files):
            let list = files.joined(separator: ", ")
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "merge_conflict：合并有冲突，未执行（主分支未动；任务保持待确认）：\(list)",
                meta: .object(["error_code": .string("merge_conflict"), "conflicts": .array(files.map { .string($0) })])
            )
        }
    }

    private func workbenchMissingOutcome() -> ToolOutcome {
        ToolOutcome(status: .error, errorKind: .toolFailed, message: "工作台还没接入，work_* 工具不可用")
    }

    private func nonEmptyArg(_ args: JSONValue, _ key: String) -> String? {
        let value = args.string(key).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func performWorkDelegate(_ args: JSONValue) async -> ToolOutcome {
        guard let board = workbench else { return workbenchMissingOutcome() }
        guard let title = nonEmptyArg(args, "title") else {
            return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: "缺少任务标题（title）")
        }
        guard let prompt = nonEmptyArg(args, "prompt") else {
            return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: "缺少任务单（prompt）")
        }
        guard let repoText = nonEmptyArg(args, "repo") else {
            return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: "缺少仓库路径（repo）")
        }
        let repoURL: URL
        switch gate.check(repoText, mode: .read) {
        case .inRoot(let real):
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: real.path, isDirectory: &isDir), isDir.boolValue else {
                return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: "仓库目录不存在：\(real.path)")
            }
            repoURL = real
        case .denied(let denial):
            return ToolOutcome(
                status: .error, errorKind: .toolInvalidArgs,
                message: "repo 必须在工作区授权根内：\(denial.message)"
            )
        case .needsApproval:
            return ToolOutcome(
                status: .error, errorKind: .toolInvalidArgs,
                message: "repo 必须在工作区授权根内，不在根外偷偷建任务：\(repoText)"
            )
        }
        let modelArg = nonEmptyArg(args, "model")
        if let modelArg, WorkerModelCatalog.option(forID: modelArg) == nil {
            return ToolOutcome(
                status: .error, errorKind: .toolInvalidArgs,
                message: "未知 worker 模型：\(modelArg)（可选：\(WorkerModelCatalog.all.map(\.id).joined(separator: " / "))）"
            )
        }
        let result = await board.delegate(
            title: title, prompt: prompt, repo: repoURL, modelID: modelArg
        )
        switch result {
        case .failure(let error):
            return workOutcome(error)
        case .success(let task):
            let budget = await board.currentConfig()
            let content = """
            已派给工作台：\(task.taskID)（\(task.title)）
            模型：\(WorkTools.modelLabel(task.model))（\(task.model)） · 仓库：\(task.repo) · 分支：\(task.branch)
            worktree：\(task.worktree)
            当前状态：\(task.status.displayName)（后台异步跑；完成 / 失败会另出提醒，不占本回合）
            \(WorkTools.budgetLine(budget))
            """
            return ToolOutcome(
                status: .ok, content: content, summary: "已派活 \(task.taskID)",
                meta: .object([
                    "task_id": .string(task.taskID),
                    "status": .string(task.status.rawValue),
                    "model": .string(task.model),
                    "branch": .string(task.branch),
                    "worktree": .string(task.worktree),
                ])
            )
        }
    }

    private func workTaskText(_ task: WorkTask, includePrompt: Bool) -> String {
        var lines: [String] = []
        lines.append("任务 \(task.taskID)：\(task.title)")
        lines.append("状态：\(task.status.displayName)（最近动作：\(task.lastAction ?? "-")）")
        lines.append("模型：\(WorkTools.modelLabel(task.model))（\(task.model)） · 角色：\(task.role)")
        lines.append("仓库：\(task.repo) · 分支：\(task.branch) · 基线：\(String(task.baseline.prefix(12)))")
        lines.append("worktree：\(task.worktree)")
        lines.append("耗时：\(task.durationSeconds) 秒 · 改动文件：\(task.filesChanged)")
        if let error = task.errorCode, !error.isEmpty {
            lines.append("错误：\(error)（\(WorkTools.errorLabel(error))）")
        }
        if let last = task.lastResult, !last.isEmpty {
            lines.append("上次结果：\(last)")
        }
        if includePrompt {
            lines.append("任务单：\(task.prompt)")
            if !task.instructions.isEmpty {
                lines.append("返工 / 继续指令：")
                for (index, instruction) in task.instructions.enumerated() {
                    lines.append("  \(index + 1). \(instruction)")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private func performWorkStatus(_ args: JSONValue) async -> ToolOutcome {
        if let taskID = nonEmptyArg(args, "task_id") {
            guard let task = try? projector.workTask(id: taskID) else {
                return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: "找不到任务：\(taskID)")
            }
            return ToolOutcome(
                status: .ok, content: workTaskText(task, includePrompt: true),
                summary: "\(task.taskID) · \(task.status.displayName)",
                meta: .object(["task": task.json])
            )
        }
        guard let board = workbench else { return workbenchMissingOutcome() }
        let state = (try? projector.workState()) ?? .empty
        let routes = ModelRoutes.load(projector: projector)
        let selection = WorkerModelCatalog.defaultSelection(from: routes)
        let models = await board.availableModels()
        let sandbox = await board.sandboxReport()
        var lines: [String] = []
        lines.append("工作台配置：并发 \(state.config.concurrency) · 总超时 \(state.config.timeoutMin) min · 最大步数 \(state.config.maxSteps) · token 上限 \(WorkConfig.tokenLimit)")
        if models.isEmpty {
            lines.append("可用 worker 模型：无（还没配置模型 key；模型不可用会拒绝派活）")
        } else {
            let list = models.map { option -> String in
                let mark = option.id == selection.modelID ? "（默认）" : ""
                return "\(option.id)（\(option.displayName)，思考 \(option.thinking.rawValue)\(mark)）"
            }.joined(separator: "、")
            lines.append("可用 worker 模型：\(list)")
        }
        lines.append("沙箱：\(sandbox.summary)")
        if state.tasks.isEmpty {
            lines.append("任务：当前没有任务")
        } else {
            lines.append("任务（\(state.tasks.count)）：")
            for task in state.sortedTasks {
                lines.append(contentsOf: workTaskText(task, includePrompt: false).split(separator: "\n").map { "  " + $0 })
            }
        }
        var meta: [String: JSONValue] = [
            "config": state.config.json,
            "default_model": .string(selection.modelID),
            "models": .array(models.map(\.json)),
            "sandbox": .object([
                "available": .bool(sandbox.available),
                "sandboxed": .bool(sandbox.sandboxed),
                "summary": .string(sandbox.summary),
            ]),
            "tasks": .array(state.sortedTasks.map(\.json)),
        ]
        if let reason = sandbox.reason { meta["sandbox_reason"] = .string(reason) }
        return ToolOutcome(
            status: .ok, content: lines.joined(separator: "\n"),
            summary: "工作台：\(state.tasks.count) 个任务" + (models.isEmpty ? " · 无可用模型" : ""),
            meta: .object(meta)
        )
    }

    private func performWorkContinue(_ args: JSONValue) async -> ToolOutcome {
        guard let board = workbench else { return workbenchMissingOutcome() }
        guard let taskID = nonEmptyArg(args, "task_id") else {
            return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: "缺少任务 id（task_id）")
        }
        let instruction = nonEmptyArg(args, "instruction")
        switch await board.continueTask(taskID: taskID, instruction: instruction) {
        case .failure(let error):
            return workOutcome(error)
        case .success(let task):
            return ToolOutcome(
                status: .ok,
                content: "已继续（新会话 · 已附现状摘要）：\(task.taskID) · 状态：\(task.status.displayName)",
                summary: "已继续 \(task.taskID)",
                meta: .object(["task_id": .string(task.taskID), "status": .string(task.status.rawValue)])
            )
        }
    }

    private func performWorkStop(_ args: JSONValue) async -> ToolOutcome {
        guard let board = workbench else { return workbenchMissingOutcome() }
        guard let taskID = nonEmptyArg(args, "task_id") else {
            return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: "缺少任务 id（task_id）")
        }
        switch await board.stop(taskID: taskID) {
        case .failure(let error):
            return workOutcome(error)
        case .success(let task):
            return ToolOutcome(
                status: .ok,
                content: "已停止：\(task.taskID)（状态：\(task.status.displayName)；worktree 与改动保留）",
                summary: "已停止 \(task.taskID)",
                meta: .object(["task_id": .string(task.taskID), "status": .string(task.status.rawValue)])
            )
        }
    }

    private func performWorkDiff(_ args: JSONValue) async -> ToolOutcome {
        guard let board = workbench else { return workbenchMissingOutcome() }
        guard let taskID = nonEmptyArg(args, "task_id") else {
            return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: "缺少任务 id（task_id）")
        }
        switch await board.diffSummary(taskID: taskID) {
        case .failure(let error):
            return workOutcome(error)
        case .success(let summary):
            return ToolOutcome(
                status: .ok, content: summary.render(maxChars: 6_000),
                summary: "\(taskID) diff：\(summary.chineseStatLine)",
                meta: .object([
                    "task_id": .string(taskID),
                    "files_changed": .int(Int64(summary.filesChanged)),
                    "add": .int(Int64(summary.additions)),
                    "del": .int(Int64(summary.deletions)),
                    "files": .array(summary.changedPaths.map { .string($0) }),
                ]),
                untrustedSource: "worker:\(taskID)"
            )
        }
    }

    private func performWorkMerge(
        _ args: JSONValue,
        callID: String,
        callSeq: Int64,
        approved: Bool,
        approvalID: String?,
        approvalIdem: String?
    ) async -> ToolOutcome {
        guard let board = workbench else { return workbenchMissingOutcome() }
        guard let taskID = nonEmptyArg(args, "task_id") else {
            return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: "缺少任务 id（task_id）")
        }
        guard let task = try? projector.workTask(id: taskID) else {
            return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: "找不到任务：\(taskID)")
        }
        guard task.status == .needsReview else {
            let hint: String
            if task.status == .paused {
                hint = "任务已暂停，先继续跑完再合并"
            } else if task.status == .merged {
                hint = "任务已合并"
            } else {
                hint = "任务状态是「\(task.status.displayName)」，不能合并"
            }
            return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: hint)
        }
        let idem = approvalIdem ?? "work_merge:\(taskID)"
        switch await board.previewMerge(taskID: taskID) {
        case .failure(let error):
            return workOutcome(error)
        case .success(let dryRun):
            var files = 0
            var additions = 0
            var deletions = 0
            if case .success(let summary) = await board.diffSummary(taskID: taskID) {
                files = summary.filesChanged
                additions = summary.additions
                deletions = summary.deletions
            }
            if !approved {
                let preview = WorkTools.mergePreview(
                    taskID: taskID, sourceBranch: task.branch, targetBranch: dryRun.targetBranch,
                    filesChanged: files, additions: additions, deletions: deletions
                )
                return await requestApproval(
                    callID: callID, callSeq: callSeq, tool: WorkTools.mergeName, args: args,
                    preview: preview, stage: 1, idem: idem
                )
            }
            let receipt = approvalID.map { ApprovalCenter.receiptID(for: $0) }
            switch await board.merge(taskID: taskID, approvalID: approvalID, receiptID: receipt) {
            case .failure(let error):
                return workOutcome(error)
            case .success(let commit):
                return ToolOutcome(
                    status: .ok,
                    content: "已合并到 \(dryRun.targetBranch)：\(commit)（--no-ff，未 push）",
                    summary: "已合并到 \(dryRun.targetBranch) · 未 push",
                    meta: .object([
                        "task_id": .string(taskID),
                        "target_branch": .string(dryRun.targetBranch),
                        "merge_commit": .string(commit),
                        "pushed": .bool(false),
                    ])
                )
            }
        }
    }

    private func performWorkDiscard(
        _ args: JSONValue,
        callID: String,
        callSeq: Int64,
        approved: Bool,
        approvalID: String?,
        approvalIdem: String?
    ) async -> ToolOutcome {
        guard let board = workbench else { return workbenchMissingOutcome() }
        guard let taskID = nonEmptyArg(args, "task_id") else {
            return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: "缺少任务 id（task_id）")
        }
        guard let task = try? projector.workTask(id: taskID) else {
            return ToolOutcome(status: .error, errorKind: .toolInvalidArgs, message: "找不到任务：\(taskID)")
        }
        switch task.status {
        case .running:
            return ToolOutcome(
                status: .error, errorKind: .toolInvalidArgs,
                message: "任务还在运行，请先 work_stop 再丢弃"
            )
        case .merged, .archived, .discarded:
            return ToolOutcome(
                status: .error, errorKind: .toolInvalidArgs,
                message: "任务状态是「\(task.status.displayName)」，不能丢弃"
            )
        default:
            break
        }
        let idem = approvalIdem ?? "work_discard:\(taskID)"
        let queued = task.status == .queued
        if !approved {
            let preview = WorkTools.discardPreview(
                taskID: taskID, branch: task.branch, worktree: task.worktree, queued: queued
            )
            return await requestApproval(
                callID: callID, callSeq: callSeq, tool: WorkTools.discardName, args: args,
                preview: preview, stage: 1, idem: idem
            )
        }
        let receipt = approvalID.map { ApprovalCenter.receiptID(for: $0) }
        switch await board.discard(taskID: taskID, approvalID: approvalID, receiptID: receipt) {
        case .failure(let error):
            return workOutcome(error)
        case .success:
            return ToolOutcome(
                status: .ok,
                content: "已丢弃：\(taskID)（worktree 与分支 \(task.branch) 已删除）",
                summary: "已丢弃 \(taskID)",
                meta: .object(["task_id": .string(taskID), "status": .string(WorkTaskStatus.discarded.rawValue)])
            )
        }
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

    // MARK: - shell_run / job_*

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
            return Self.shellDeniedOutcome(reason)
        case .write:
            guard approved else {
                var lines = [
                    "目录：\(cwdURL.path)",
                    "命令：\(command)",
                    "可能改文件 / 装包 / 联网，批准后在新回合执行",
                ]
                if let note = plan.shellNote { lines.append(note) }
                return await requestApproval(
                    callID: callID, callSeq: callSeq, tool: "shell_run", args: args,
                    preview: ApprovalPreview(
                        title: "跑命令 · 确认",
                        lines: lines,
                        effect: "write",
                        note: "不认识的命令一律按写类先确认；30 分钟不点默认拒"
                    )
                )
            }
            return await runShellCommand(command: command, cwd: cwdURL, spec: spec)
        case .irreversible:
            guard approved else {
                var lines = [
                    "目录：\(cwdURL.path)",
                    "命令：\(command)",
                    "可能删除文件或改写历史，不可撤回",
                ]
                if let note = plan.shellNote { lines.append(note) }
                return await requestApproval(
                    callID: callID, callSeq: callSeq, tool: "shell_run", args: args,
                    preview: ApprovalPreview(
                        title: "跑命令 · 不可逆",
                        lines: lines,
                        effect: "irreversible",
                        note: "不可逆动作：会再问一次；30 分钟不点默认拒"
                    )
                )
            }
            return await runShellCommand(command: command, cwd: cwdURL, spec: spec)
        case .read:
            // P9.1：只读走 argv 直执行（绝对路径命令表，不经 shell）
            guard let segments = ShellClassifier.readOnlyPipeline(for: command) else {
                return ToolOutcome(
                    status: .error, errorKind: .toolFailed,
                    message: "内部错误：只读命令缺少直接执行参数"
                )
            }
            return await runReadOnlyShell(segments: segments, cwd: cwdURL, spec: spec)
        }
    }

    /// 跑一条 shell 并整理成 `ToolOutcome`（批准后的写类；取消杀进程组）。
    private func runShellCommand(
        command: String, cwd cwdURL: URL, spec: ToolSpec
    ) async -> ToolOutcome {
        do {
            // P3.4：取消时杀掉整个进程组（取消标志 + `SIGKILL`）；被杀则按 CancellationError 走 `tool_result(cancelled)`
            let result = try await Self.runShellCancellable(
                command: command, cwd: cwdURL, timeout: TimeInterval(spec.timeoutSeconds)
            )
            return Self.shellOutcome(result: result, cwd: cwdURL, spec: spec)
        } catch is CancellationError {
            return Self.cancelledOutcome()
        } catch {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "命令执行出错：\(error.localizedDescription)"
            )
        }
    }

    /// 跑只读 argv 直执行（P9.1：每段绝对路径、管道由 ShellRunner 连接、不经 shell）。
    private func runReadOnlyShell(
        segments: [[String]], cwd cwdURL: URL, spec: ToolSpec
    ) async -> ToolOutcome {
        do {
            let result = try await Self.runReadOnlyCancellable(
                segments: segments, cwd: cwdURL, timeout: TimeInterval(spec.timeoutSeconds)
            )
            return Self.shellOutcome(result: result, cwd: cwdURL, spec: spec)
        } catch is CancellationError {
            return Self.cancelledOutcome()
        } catch {
            return ToolOutcome(
                status: .error, errorKind: .toolFailed,
                message: "命令执行出错：\(error.localizedDescription)"
            )
        }
    }

    private static func shellOutcome(result: ShellResult, cwd: URL, spec: ToolSpec) -> ToolOutcome {
        let content = JobRegistry.combine(result)
        let source = "shell:\(cwd.path)"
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
    }

    private static func shellDeniedOutcome(_ reason: String) -> ToolOutcome {
        if reason == "sudo" || reason == "doas" {
            return ToolOutcome(
                status: .denied,
                message: "\(reason)：提权命令一律拒绝（sudo / doas 不执行）"
            )
        }
        return ToolOutcome(status: .denied, message: reason)
    }

    private func performJob(
        _ args: JSONValue, effect: Effect, plan: EffectPlan,
        callID: String, callSeq: Int64, approved: Bool
    ) async throws -> ToolOutcome {
        switch args.string("action") {
        case "start":
            guard !args.string("command").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return ToolOutcome(
                    status: .error, errorKind: .toolInvalidArgs,
                    message: "action=start 需要 command"
                )
            }
            return try await performJobStart(
                args, effect: effect, plan: plan,
                callID: callID, callSeq: callSeq, approved: approved
            )
        case "status":
            guard let id = args.optionalString("job_id"), !id.isEmpty else {
                return ToolOutcome(
                    status: .error, errorKind: .toolInvalidArgs,
                    message: "action=status 需要 job_id"
                )
            }
            return await performJobStatus(id: id)
        case "cancel":
            guard let id = args.optionalString("job_id"), !id.isEmpty else {
                return ToolOutcome(
                    status: .error, errorKind: .toolInvalidArgs,
                    message: "action=cancel 需要 job_id"
                )
            }
            return await performJobCancel(id: id)
        default:
            return ToolOutcome(
                status: .error, errorKind: .toolInvalidArgs,
                message: "action 只能是 start / status / cancel"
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
                return Self.shellDeniedOutcome(reason)
            }
            let irreversible = effect == .irreversible
            guard approved else {
                return await requestApproval(
                    callID: callID, callSeq: callSeq, tool: "job", args: args,
                    preview: ApprovalPreview(
                        title: irreversible ? "起后台任务 · 不可逆" : "起后台任务 · 确认",
                        lines: [
                            "目录：\(real.path)",
                            "命令：\(command)",
                            "后台运行；之后用 job（action: status）查",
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
                    content: "已起后台任务 \(jobID)（用 job（action: status）查）",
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

    private func performJobStatus(id: String) async -> ToolOutcome {
        let status = await jobs.status(id)
        return ToolOutcome(
            status: .ok,
            content: JobRegistry.statusText(for: status),
            summary: status.map { "任务 \($0.state)" } ?? "任务不在了",
            untrustedSource: "job_status"
        )
    }

    private func performJobCancel(id: String) async -> ToolOutcome {
        if await jobs.cancel(id) {
            return ToolOutcome(status: .ok, content: "已终止任务 \(id)", summary: "已终止")
        }
        return ToolOutcome(
            status: .error, errorKind: .toolFailed,
            message: "任务不在了（可能已结束或重启过）：\(id)"
        )
    }

    // MARK: - P6.3 修订工具

    // ── P10.5 补（M3）：修订门所需的定点事件读取（不再全量读账本） ──

    /// 证据 seq 对应的事件（`validateProposal` 只读这些 seq 的存在性与类型）。
    private func evidenceEvents(for seqs: [Int64]) throws -> [LedgerEvent] {
        let unique = Array(Set(seqs))
        guard !unique.isEmpty else { return [] }
        let map = try projector.events(seqs: unique)
        return unique.compactMap { map[$0]?.ledgerEvent() }
    }

    /// 本 ISO 周的自动修订预算是否已满（只取本周 `growth` 事件窗口）。
    private func autoRevisionOverBudget(now: Date) throws -> Bool {
        let window = ISOWeek.window(containing: now, timeZone: .current)
        let events = try projector.events(from: window.start, to: window.end, types: [.growth])
            .compactMap { $0.ledgerEvent() }
        return GrowthGate.autoRevisionOverBudget(events: events, now: now)
    }

    /// 问题是否问过（只查提问卡事件 + 对应 `tool_call`，语义同 `QuestionLedger.hasAsked(_:events:)`）。
    private func hasAskedQuestion(_ question: String) throws -> Bool {
        let askEvents = try projector.askApprovalEvents().compactMap { $0.ledgerEvent() }
        guard !askEvents.isEmpty else { return false }
        let callSeqs = askEvents.map { ApprovalPayload(json: $0.payload).callSeq }.filter { $0 > 0 }
        let callEvents = try projector.events(seqs: callSeqs).values.compactMap { $0.ledgerEvent() }
        let asked = QuestionLedger.askedQuestions(events: askEvents + callEvents)
        return asked.contains(QuestionLedger.normalize(question))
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
                message: "成长已冻结：先到设置「成长」页解冻才能修订"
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
        case "style_note":
            return "记下一条默契：\(args.string("trait"))"
        case "procedural_learn":
            return "学到一个做法：\(args.string("name"))"
        case "prospective_add":
            return "记住承诺：\(args.string("title"))"
        case "relationship_propose":
            return "记住关系：\(args.string("name"))"
        case "user_model_propose":
            return "记下关于你：\(args.string("topic"))"
        case "memory_merge":
            let count = (args["ids"]?.arrayValue ?? []).count
            return "合并了 \(count) 条关于你的记忆：\(args.string("topic"))"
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
        tool: String, args: JSONValue, evidence: [Int64], oldStatements: [String] = []
    ) -> ApprovalPreview {
        switch tool {
        case "prospective_add":
            let title = args.string("title")
            let due = Self.displayTime(args.string("due_at"))
            let expire = Self.displayTime(args.string("expire_at"))
            return ApprovalPreview(
                title: "我想记住这个承诺：\(title)",
                lines: ["时间：\(due)", "到期作废：\(expire)"],
                effect: "write",
                note: "确认后不衰减、到期触发；30 分钟不点默认拒"
            )
        case "relationship_propose":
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
        case "user_model_propose":
            let topic = args.string("topic")
            let statement = args.string("statement")
            let evidenceText = evidence.map { "seq \($0)" }.joined(separator: "、")
            return ApprovalPreview(
                title: "我想记下关于你的：\(topic)",
                lines: [statement, "证据：\(evidenceText)"],
                effect: "write",
                note: "确认后记为事实；推断不会自动升格，除非你明说；30 分钟不点默认拒"
            )
        case "memory_merge":
            let topic = args.string("topic")
            let statement = args.string("statement")
            let evidenceText = evidence.map { "seq \($0)" }.joined(separator: "、")
            var lines = oldStatements.map { "· \($0)" }
            lines.append("→ \(statement)")
            lines.append("证据：\(evidenceText)")
            return ApprovalPreview(
                title: "我想把关于你的 \(oldStatements.count) 条合并成一条：\(topic)",
                lines: lines,
                effect: "write",
                note: "确认后旧的几条不再记得（原文仍在账本）；30 分钟不点默认拒"
            )
        default:
            return ApprovalPreview(
                title: tool, lines: [], effect: "write", note: "30 分钟不点默认拒"
            )
        }
    }

    /// 自动修订（`style_note` / `procedural_learn`）：校验 → 共用 3 条/ISO 周预算 → 写 `propose` + `apply`
    /// （超预算写 `propose` + `reject(reason:"budget")`，不生效）。
    private func performAutoRevision(
        tool: String, args: JSONValue, callID: String, callSeq: Int64, turn: String?
    ) async throws -> ToolOutcome {
        // P10.5 补（M3）：只查所需事件（最新 user_message + 证据 seq + 本周 growth），不再全量读账本
        let evidence: [Int64]
        if tool == "style_note" {
            evidence = args.int64Array("evidence")
        } else if let seq = try projector.lastEvent(type: .userMessage)?.seq {
            evidence = [seq]
        } else {
            evidence = []
        }
        if let error = GrowthGate.validateProposal(
            tool: tool, args: args, evidence: evidence, events: try evidenceEvents(for: evidence)
        ) {
            return Self.revisionOutcome(for: error)
        }
        if tool == "style_note" {
            let trait = args.string("trait")
            let note = args.string("note")
            if let duplicate = try duplicateFactOutcome(
                topic: trait, statement: note.isEmpty ? trait : note
            ) {
                return duplicate
            }
        }
        let proposalID = GrowthGate.proposalID(callSeq: callSeq)
        let allowed: Bool
        if try autoRevisionOverBudget(now: clock.now()) {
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

    /// `question_ask`：历史同题（含 `ask`）归一化去重 → 与 `ask` 共用 ≤2 次/天预算 →
    /// 落 `tool_result(pending_answer)` + `approval(requested, tool:"ask")`；不写 growth。
    private func performQuestionAsk(
        args: JSONValue, callID: String, callSeq: Int64
    ) async throws -> ToolOutcome {
        let question = args.string("question")
        if try hasAskedQuestion(question) {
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

    /// 确认型修订工具（`prospective_add` / `relationship_propose` / `user_model_propose`）：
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
        let evidence: [Int64]
        if tool == "user_model_propose" || tool == "memory_merge" {
            evidence = args.int64Array("evidence")
        } else if let seq = try projector.lastEvent(type: .userMessage)?.seq {
            evidence = [seq]
        } else {
            evidence = []
        }
        if let error = GrowthGate.validateProposal(
            tool: tool, args: args, evidence: evidence, events: try evidenceEvents(for: evidence)
        ) {
            return Self.revisionOutcome(for: error)
        }
        if let precheck = try revisionPrecheck(tool: tool, args: args) { return precheck }
        let oldStatements: [String]
        if tool == "memory_merge" {
            oldStatements = try mergeFactsLookup(args).facts.map(\.statement)
        } else {
            oldStatements = []
        }
        let proposalID = GrowthGate.proposalID(callSeq: callSeq)
        let proposeEvent = try await writer.appendGrowth(
            op: "propose", tool: tool, proposalID: proposalID,
            args: args, evidence: evidence, source: .assistant
        )
        try projector.apply(proposeEvent)
        let preview = Self.confirmPreview(
            tool: tool, args: args, evidence: evidence, oldStatements: oldStatements
        )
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

    /// 完全访问模式下的确认型修订（`prospective_add` / `relationship_propose` / `user_model_propose`）：
    /// 不走确认卡，仍先过证据 / 参数校验，再按当前 `callSeq` 落 `growth(propose)` + `growth(apply)`（来源 `.assistant`）。
    private func autoApplyConfirmRevision(
        tool: String, args: JSONValue, callSeq: Int64
    ) async throws -> ToolOutcome {
        // P10.5 补（M3）：只查所需事件（最新 user_message + 证据 seq），不再全量读账本
        let evidence: [Int64]
        if tool == "user_model_propose" || tool == "memory_merge" {
            evidence = args.int64Array("evidence")
        } else if let seq = try projector.lastEvent(type: .userMessage)?.seq {
            evidence = [seq]
        } else {
            evidence = []
        }
        if let error = GrowthGate.validateProposal(
            tool: tool, args: args, evidence: evidence, events: try evidenceEvents(for: evidence)
        ) {
            return Self.revisionOutcome(for: error)
        }
        if let precheck = try revisionPrecheck(tool: tool, args: args) { return precheck }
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
        return try appliedRevisionOutcome(tool: tool, args: args, applySeq: applyEvent.seq)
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
        // 落账即投影出 `p_<growth apply seq>` / `f_<growth apply seq>`；回执带 id，模型随后 wake_schedule 用 prospective_id 绑定而不是再用 title 新建 / 记住新事实 id
        return try appliedRevisionOutcome(tool: tool, args: args, applySeq: applyEvent.seq)
    }

    /// 写 propose 前的额外校验（零写入）：
    /// C 写入端去重 —— `user_model_propose` 同 topic / 同 statement 已有活跃事实 → 拒并指向 `memory_merge`；
    /// A —— `memory_merge` 的 ids 必须全是活跃的 about=self 事实。
    private func revisionPrecheck(tool: String, args: JSONValue) throws -> ToolOutcome? {
        switch tool {
        case "user_model_propose":
            return try duplicateFactOutcome(
                topic: args.string("topic"), statement: args.string("statement")
            )
        case "memory_merge":
            return try mergeFactsLookup(args).failure
        default:
            return nil
        }
    }

    /// 写入端去重：同主题（归一化后）或同说法已有 active 事实 → 拒，提示模型改走 `memory_merge`。
    private func duplicateFactOutcome(topic: String, statement: String) throws -> ToolOutcome? {
        let normalizedTopic = topic.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedStatement = statement.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for fact in try projector.facts(about: "self") {
            let factTopic = (fact.topic ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let factStatement = fact.statement.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let sameTopic = !normalizedTopic.isEmpty && factTopic == normalizedTopic
            let sameStatement = !normalizedStatement.isEmpty && factStatement == normalizedStatement
            guard sameTopic || sameStatement else { continue }
            let snippet = fact.statement.count > 80
                ? String(fact.statement.prefix(80)) + "…"
                : fact.statement
            return ToolOutcome(
                status: .error, errorKind: .toolInvalidArgs,
                message: "已经有一条同类事实 \(fact.id)（\(snippet)）。别叠新的：要改写或合并已有记忆，用 memory_merge（ids 带上 \(fact.id)）"
            )
        }
        return nil
    }

    /// `memory_merge` 目标事实校验：每条 id 必须是存在的、active 的关于自己的事实；返回命中列表或失败结果。
    private func mergeFactsLookup(
        _ args: JSONValue
    ) throws -> (facts: [ProjectedFact], failure: ToolOutcome?) {
        let ids = (args["ids"]?.arrayValue ?? []).compactMap(\.stringValue)
        var facts: [ProjectedFact] = []
        for id in ids {
            guard let fact = try projector.fact(id: id) else {
                return ([], ToolOutcome(
                    status: .error, errorKind: .toolInvalidArgs,
                    message: "事实 \(id) 不存在（从 narrative_read table=facts 取 f_… 现存的 id）"
                ))
            }
            guard fact.status == "active" else {
                return ([], ToolOutcome(
                    status: .error, errorKind: .toolInvalidArgs,
                    message: "事实 \(id) 已不在活跃状态（\(fact.status)），不能合并"
                ))
            }
            guard fact.about == "self" else {
                return ([], ToolOutcome(
                    status: .error, errorKind: .toolInvalidArgs,
                    message: "memory_merge 只能合并关于你的模型事实（\(id) 的 about=\(fact.about)）"
                ))
            }
            facts.append(fact)
        }
        return (facts, nil)
    }

    /// 修订工具生效后的回执：`prospective_add` 带 `prospect_id`、`memory_merge` 带 `fact_id`。
    private func appliedRevisionOutcome(
        tool: String, args: JSONValue, applySeq: Int64
    ) throws -> ToolOutcome {
        let summary = Self.revisionAppliedSummary(tool: tool, args: args)
        switch tool {
        case "prospective_add":
            let prospectID = "p_\(applySeq)"
            return ToolOutcome(
                status: .ok,
                content: "\(summary)（承诺 \(prospectID)）",
                summary: summary,
                meta: .object(["prospect_id": .string(prospectID)])
            )
        case "memory_merge":
            let factID = "f_\(applySeq)"
            guard try projector.fact(id: factID) != nil else {
                return ToolOutcome(
                    status: .error, errorKind: .toolFailed,
                    message: "要合并的记忆已经不在，没合并"
                )
            }
            return ToolOutcome(
                status: .ok,
                content: "\(summary)（新事实 \(factID)）",
                summary: summary,
                meta: .object(["fact_id": .string(factID)])
            )
        default:
            return ToolOutcome(status: .ok, content: summary, summary: summary)
        }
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
                    content: "没有搜到结果（换个关键词，或直接 web_fetch 给定链接）",
                    summary: "没搜到", untrustedSource: "web_search"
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
                summary: "搜到 \(hits.count) 条结果", untrustedSource: "web_search"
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
                untrustedSource: "web_fetch"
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

    /// P9.1：可取消地跑只读 argv 直执行（多段按管道连接；取消杀整组）。
    static func runReadOnlyCancellable(
        segments: [[String]], cwd: URL, timeout: TimeInterval
    ) async throws -> ShellResult {
        let control = ShellCancelControl()
        let task = Task.detached(priority: .userInitiated) {
            ShellRunner.runArgv(
                segments, cwd: cwd, timeout: timeout,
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

/// 可取消 shell 的进程组开关：取消发生在 spawn 前 / 后都能立刻杀掉所有子进程组（管道多进程）。
private final class ShellCancelControl: @unchecked Sendable {
    private let lock = NSLock()
    private var pids: Set<pid_t> = []
    private var cancelled = false

    func spawned(_ pid: pid_t) {
        lock.lock()
        let alreadyCancelled = cancelled
        if !alreadyCancelled { pids.insert(pid) }
        lock.unlock()
        if alreadyCancelled {
            Self.terminate(pid)
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let all = pids
        pids.removeAll()
        lock.unlock()
        for pid in all {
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
