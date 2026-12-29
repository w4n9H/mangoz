import Foundation
import MangoZKit

/// `AgentRuntime` 的回合级错误（P3.4）。
public enum AgentRuntimeError: Error, Equatable, CustomStringConvertible {
    /// 用户点了停止（`cancelCurrentTurn`）：账本无 assistant_message / 无半条回复，不写 done。
    case cancelled
    /// `runApproved` 的 approval id 不存在 / 找不到对应的 `tool_call`（P3.5）
    case unknownApproval(String)
    /// 卡不是 `approved` 状态（被拒 / 过期 / 还在等 / 问询卡）不能执行
    case approvalNotApproved(String, ApprovalStatus)

    public var description: String {
        switch self {
        case .cancelled:
            return "已停止"
        case .unknownApproval(let id):
            return "找不到审批卡：\(id)"
        case .approvalNotApproved(let id, let status):
            return "审批卡 \(id) 状态是 \(status.rawValue)，不能执行"
        }
    }
}

/// 回合内的实时进度（P3.8）：只做 UI 通知，不改落账 / 上下文 / 快照口径。
/// 思考原文（`reasoningDelta`）只在内存里流过，**不落账、不进快照、不进历史**。
public enum AgentProgress: Equatable, Sendable {
    /// 开始一次模型请求（第 `step` 步；`思考 N 次` = 步数）
    case stepStarted(turn: String, step: Int)
    /// 模型思考（`reasoning_content`）增量
    case reasoningDelta(turn: String, text: String)
    /// 模型正文（`content`）增量
    case textDelta(turn: String, text: String)
    /// 一次工具调用已落账（`tool_call` / `tool_result` 或出卡）
    case toolSettled(turn: String)
    /// 回合收尾（正常回复 / 出卡即停 / 取消 / 失败；`reply == nil` 表示没有 assistant_message）
    case finished(turn: String, reply: String?, pendingApproval: Bool)
}

public typealias AgentProgressHandler = @Sendable (AgentProgress) -> Void

/// 手写 loop 回合（P3.4）：
///
/// ```
/// user 输入 → append(user_message) → 投影
///   → 装配（稳定层含工具约定 + 每轮层最近工具结果 / 挂着的卡）→ append(context_snapshot) + snapshots/<hash>.json.gz
///   → while true（≤ maxSteps=200 步 / 10 分钟墙钟）:
///        stream(messages, tools) → 纯文字: append(assistant_message) → 结束
///                               → tool_calls: 只读类 ≤4 并发 / 写类串行
///                                    先落 tool_call → 执行 → 落 tool_result → role:"tool" 回传
///                                    出卡（pending_approval / pending_answer）→ 即停回合（不再请求下一步、不写 assistant）
///                                    连续 3 次同名同参 → 不执行，写收口句
/// ```
///
/// 取消（`cancelCurrentTurn`）：置取消标志 + 取消当前回合 Task；执行中的工具杀进程组并写 `tool_result(cancelled)`；
/// 取消后账本无 assistant_message。
public actor AgentRuntime: WakeRunning {
    /// 回合步数上限（P3.4 拍板：200，不照旧文档的 12）。
    public static let defaultMaxSteps = 200
    /// 回合墙钟上限（秒）：10 分钟。
    public static let defaultTurnTimeout: TimeInterval = 600
    /// 单条工具结果的上限（字符；执行器截断，账本 / 上下文都是这份）。
    public static let maxToolResultChars = 4_000
    /// 整轮工具结果进上下文总量上限（字符）。
    public static let maxTurnToolChars = 12_000
    /// 连续同名同参绕圈上限。
    public static let loopRepeatLimit = 3

    public struct TurnResult: Equatable, Sendable {
        public let turn: String
        public let userSeq: Int64
        public let snapshotSeq: Int64
        /// 出卡即停（pending_approval / pending_answer）时为 nil
        public let assistantSeq: Int64?
        public let reply: String?
        public let usage: TokenUsage
        public let ctxHash: String
        /// 出卡即停时的卡 id（`appr_…` / `ask_…`）
        public let pendingApprovalID: String?
    }

    private let writer: LedgerWriter
    private let reader: LedgerReader
    private let projector: Projector
    private let model: any ModelClient
    private let clock: Clock
    private let snapshots: SnapshotStore
    private let assembler: ContextAssembler
    private let narrative: Narrative
    private let recall: (any RecallIndex)?
    private let blobs: BlobStore
    private let tools: any ToolRunning
    private let deepSeekKeyProvider: @Sendable () -> String?
    private let approvals: ApprovalCenter
    private let usageMeter: UsageMeter
    private let maxSteps: Int
    private let turnTimeout: TimeInterval
    private let onProgress: AgentProgressHandler?

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var currentTurnTask: Task<TurnResult?, Error>?
    private var currentWakeTask: Task<WakeRunOutcome, Error>?
    private var cancelRequested = false

    /// 醒来回合跑完 loop 后的产物（带 gate 3 结论；普通 / 批准回合的 wake 为 nil）。
    private struct LoopOutcome {
        let turnResult: TurnResult
        let wake: WakeRunOutcome?
    }

    public init(
        root: URL,
        writer: LedgerWriter,
        projector: Projector,
        model: any ModelClient,
        clock: Clock = SystemClock(),
        persona: PersonaSpec,
        recall: (any RecallIndex)? = nil,
        assembler: ContextAssembler? = nil,
        snapshotStore: SnapshotStore? = nil,
        tools: (any ToolRunning)? = nil,
        deepSeekKeyProvider: @escaping @Sendable () -> String? = { DeepSeekKeychain.readAPIKey() },
        approvalCenter: ApprovalCenter? = nil,
        usageMeter: UsageMeter? = nil,
        maxSteps: Int = AgentRuntime.defaultMaxSteps,
        turnTimeout: TimeInterval = AgentRuntime.defaultTurnTimeout,
        onProgress: AgentProgressHandler? = nil
    ) {
        let reader = LedgerReader(log: EventLog(directory: AppPaths.ledgerDirectory(root: root)))
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let center = approvalCenter ?? ApprovalCenter(
            writer: writer, reader: reader, projector: projector, clock: clock
        )
        let meter = usageMeter ?? UsageMeter(clock: clock)
        let blobStore = BlobStore(root: root)
        self.writer = writer
        self.reader = reader
        self.projector = projector
        self.model = model
        self.clock = clock
        self.assembler = assembler ?? ContextAssembler(persona: persona)
        self.narrative = Narrative(projector: projector)
        self.recall = recall
        self.snapshots = snapshotStore ?? SnapshotStore(directory: AppPaths.snapshotsDirectory(root: root))
        self.blobs = blobStore
        self.tools = tools ?? ToolExecutor(
            writer: writer,
            reader: reader,
            projector: projector,
            clock: clock,
            home: home,
            workspaceRoots: WorkspaceConfig.load(projector: projector, home: home).roots,
            deepSeekKeyProvider: deepSeekKeyProvider,
            approvals: center,
            usageMeter: meter,
            blobs: blobStore
        )
        self.deepSeekKeyProvider = deepSeekKeyProvider
        self.approvals = center
        self.usageMeter = meter
        self.maxSteps = max(1, maxSteps)
        self.turnTimeout = turnTimeout
        self.onProgress = onProgress
    }

    // MARK: - 回合

    /// `onUserAppended` 在 `user_message` 落账并折进投影之后、发请求之前回调（UI 用它先显示用户那句）。
    /// `image` 非空时先把原图写进 `blobs/<sha256>`，再带 `blob` 引用落账（P2a §5）。
    ///
    /// 取消：抛 `AgentRuntimeError.cancelled`（账本只到 `user_message` / `context_snapshot` / 已执行工具的 cancelled 结果）。
    public func send(
        _ text: String,
        channel: String = "s",
        image: PendingImage? = nil,
        answeringAsk: String? = nil,
        onUserAppended: (@MainActor @Sendable () async -> Void)? = nil
    ) async throws -> TurnResult {
        await acquire()
        cancelRequested = false
        let task = Task { () -> TurnResult? in
            try await self.runTurn(
                text: text, channel: channel, image: image,
                answeringAsk: answeringAsk, onUserAppended: onUserAppended
            )
        }
        currentTurnTask = task
        do {
            let value = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            currentTurnTask = nil
            release()
            guard let result = value else { throw AgentRuntimeError.cancelled }
            return result
        } catch {
            currentTurnTask = nil
            let requested = cancelRequested
            release()
            if error is CancellationError || requested {
                throw AgentRuntimeError.cancelled
            }
            throw error
        }
    }

    /// 停止当前回合（P3.4）：置取消标志 + 取消当前回合的 Task。
    /// 立即打断模型 await（网络 / 重试退避 / mock sleep）；执行中的工具（shell）杀掉进程组并写 `tool_result(cancelled)`。
    public func cancelCurrentTurn() {
        cancelRequested = true
        currentTurnTask?.cancel()
        currentWakeTask?.cancel()
    }

    // MARK: - 醒来回合（P4.5 runWake）

    /// 醒来回合（P4.5 §9.1）：不写 `user_message`；每轮层注入 `wake`；工具只放行 read 档 + `wake_schedule`；
    /// 开口前过门 3，不过不写半条 `assistant_message`（写 `decision(gate:"evidence")`）。
    public func runWake(_ request: WakeRunRequest) async throws -> WakeRunOutcome {
        await acquire()
        cancelRequested = false
        let task = Task { try await self.performWake(request) }
        currentWakeTask = task
        do {
            let value = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            currentWakeTask = nil
            release()
            return value
        } catch {
            currentWakeTask = nil
            let requested = cancelRequested
            release()
            if error is CancellationError || requested {
                throw AgentRuntimeError.cancelled
            }
            throw error
        }
    }

    public func cancelWake() async {
        cancelCurrentTurn()
    }

    /// 当前工作区授权根（每轮现读投影；写进稳定层「工具约定」，模型才知道有几个根、相对路径以哪个根为基准）。
    private func workspaceRootPaths() -> [String] {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        return WorkspaceConfig.load(projector: projector, home: home).roots.map(\.path)
    }

    private func performWake(_ request: WakeRunRequest) async throws -> WakeRunOutcome {
        try Task.checkCancellation()
        let startedAt = clock.now()
        let turn = request.turn
        let route = ModelRoutes.load(projector: projector).chat
        let sampling = MiniMaxClient.defaultSampling
        let wireParams = try ThinkingEncoding.wireParams(
            requestID: route.model, thinking: route.thinking, sampling: sampling
        )
        let webEnabled = deepSeekKeyProvider() != nil
        // P8.2：醒来回合工具表 = 常驻 + 只读 `work_status` / `work_diff`（防递归派活）
        let toolWires = ToolRegistry.wakeSpecs(webEnabled: webEnabled).map(\.wire)
        let workspaceRoots = workspaceRootPaths()
        let toolsContext = ToolsContext(
            conventions: ToolRegistry.conventions(
                webEnabled: webEnabled, workspaceRoots: workspaceRoots, wakeTurn: true
            ),
            digest: ToolRegistry.digest(webEnabled: webEnabled, workspaceRoots: workspaceRoots, wakeTurn: true)
        )
        let profile = try narrative.profile()
        let now = clock.now()
        let prior = try projector.messages()
        let history = historyContext(excludingTurn: turn, now: now)
        let context = assembler.build(
            input: "", channel: request.channel, history: prior, profile: profile,
            recalled: [], image: nil, now: now, tools: toolsContext,
            recent: history.recent, cards: history.cards,
            wake: request.injection,
            selfNotes: (try? projector.openSelfNotes(now: now)) ?? [],
            pronoun: SelfProfileConfig.load(projector: projector).pronoun
        )
        let snapshotEvent = try await writer.appendContextSnapshot(
            hash: context.hash, systemVersion: context.systemVersion,
            blocks: context.blocks, turn: turn, originSeq: request.wakeSeq
        )
        try projector.apply(snapshotEvent)
        _ = try snapshots.write(SnapshotDocument(
            hash: context.hash, systemVersion: context.systemVersion,
            model: route.model, messages: context.messages, blocks: context.blocks,
            thinking: route.thinking.rawValue, requestParams: wireParams,
            toolsDigest: toolsContext.digest
        ))

        let outgoingMessages = Self.materializeRequestMessages(
            context.messages, outgoing: nil, blobs: blobs
        )
        let outcome = try await runLoop(
            messages: outgoingMessages, toolWires: toolWires, route: route, sampling: sampling,
            turn: turn, userSeq: request.wakeSeq, snapshotSeq: snapshotEvent.seq,
            ctxHash: context.hash, recalled: [],
            toolSeqs: [], toolChars: 0, usage: TokenUsage(),
            lastSignature: nil, repeatCount: 0, startedAt: startedAt,
            wakeRequest: request
        )
        guard let wake = outcome.wake else {
            throw ModelClientError.invalidResponse("醒来回合缺少结果")
        }
        return wake
    }

    /// 批准后新回合（P3.5 `runApproved`）：按 `approvalID` 找已批准卡、重新校验参数 / 边界、执行并留回执，
    /// 再请求模型说一句带回执的话（同一套 ≤ 200 步 loop）。已经执行过 / 已取消的 approval 不再执行，返回 nil。
    /// 卡不存在 / 不是 `approved` 状态 → 抛 `AgentRuntimeError`。取消 → 抛 `.cancelled`。
    public func runApproved(approvalID: String) async throws -> TurnResult? {
        await acquire()
        cancelRequested = false
        let task = Task { try await self.performApproved(approvalID: approvalID) }
        currentTurnTask = task
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            currentTurnTask = nil
            release()
            return result
        } catch {
            currentTurnTask = nil
            let requested = cancelRequested
            release()
            if error is CancellationError || requested {
                throw AgentRuntimeError.cancelled
            }
            throw error
        }
    }

    /// P8.3：工作台窗口直接发起合并 / 丢弃审批卡（不经模型回合）。
    /// 走同一个 `ToolExecutor`（参数校验、幂等、单次确认、24h 拒绝记忆），
    /// 返回 `.pendingApproval` 的 `ToolExecution`（`approvalID` 非空，卡已写进账本与投影）。
    public func requestWorkApproval(tool: String, taskID: String) async throws -> ToolExecution {
        let callID = IDGen().entityID(prefix: "call_")
        return try await tools.execute(
            callID: callID, tool: tool,
            arguments: .object(["task_id": .string(taskID)]), turn: nil
        )
    }

    private func runTurn(
        text: String,
        channel: String,
        image: PendingImage?,
        answeringAsk: String?,
        onUserAppended: (@MainActor @Sendable () async -> Void)?
    ) async throws -> TurnResult {
        try Task.checkCancellation()
        let turn = await writer.newTurnID()
        // P2b：按投影里最新的 models 配置走（缺省回落 defaults）；参数与请求体同源，不合法在落账前就失败
        let route = ModelRoutes.load(projector: projector).chat
        let sampling = MiniMaxClient.defaultSampling
        let wireParams = try ThinkingEncoding.wireParams(
            requestID: route.model, thinking: route.thinking, sampling: sampling
        )

        // 0. 有图：写 blobs/<sha256> 并派生发送字节（失败不落账）
        var blobRef: BlobRef?
        var outgoing: (data: Data, mime: String)?
        if let image {
            let ref = try blobs.put(data: image.data, mime: image.mime)
            guard let original = blobs.read(ref),
                  let derived = ImageNormalizer.outgoingPayload(data: original, mime: ref.mime)
            else {
                throw BlobStoreError.writeFailed("图片编码失败")
            }
            blobRef = ref
            outgoing = derived
        }

        // 1. 输入落账 + 投影（P3.5：回答问询卡时带 ask_id，随后把那张 ask 卡记 answered）
        let userEvent = try await writer.appendUserMessage(
            text: text, channel: channel, turn: turn, blob: blobRef, askId: answeringAsk
        )
        try projector.apply(userEvent)
        var answeredAsk: AnsweredAsk?
        if let answeringAsk {
            if let card = try await approvals.answer(answeringAsk) {
                answeredAsk = AnsweredAsk(question: card.preview.title, answer: text)
            }
        }
        if let onUserAppended {
            await onUserAppended()
        }
        try Task.checkCancellation()

        // 2. 当轮工具表（回合开始取一次，loop 每步同一份；中途改 key 从下一回合生效）
        let webEnabled = deepSeekKeyProvider() != nil
        let specs = ToolRegistry.userTurnSpecs(webEnabled: webEnabled)
        let toolWires = specs.map(\.wire)
        let workspaceRoots = workspaceRootPaths()
        let workConfig = (try? projector.workState())?.config
        let toolsContext = ToolsContext(
            conventions: ToolRegistry.conventions(
                webEnabled: webEnabled, workspaceRoots: workspaceRoots, workConfig: workConfig
            ),
            digest: ToolRegistry.digest(
                webEnabled: webEnabled, workspaceRoots: workspaceRoots, workConfig: workConfig
            )
        )

        // 3. 画像现读投影、召回带 seq（剔除本轮自己刚落的那条）；每轮层带最近工具结果 / 挂着的卡
        let profile = try narrative.profile()
        let recalled: [RecallHit]
        if let recall {
            let hits = try await recall.plan(RecallQuery(query: text))
            recalled = hits.filter { !($0.kind == .message && $0.seq == userEvent.seq) }
        } else {
            recalled = []
        }
        try Task.checkCancellation()
        let prior = try projector.messages().filter { $0.seq != userEvent.seq }
        let now = clock.now()
        let history = historyContext(excludingTurn: turn, now: now)
        let context = assembler.build(
            input: text, channel: channel, history: prior,
            profile: profile, recalled: recalled, image: blobRef, now: now,
            tools: toolsContext, recent: history.recent, cards: history.cards,
            answeredAsk: answeredAsk,
            selfNotes: (try? projector.openSelfNotes(now: now)) ?? [],
            pronoun: SelfProfileConfig.load(projector: projector).pronoun
        )

        // 4. 发请求前写 context_snapshot，全文进 snapshots/<hash16>.json.gz（快照仍是回合起点那份）
        let snapshotEvent = try await writer.appendContextSnapshot(
            hash: context.hash,
            systemVersion: context.systemVersion,
            blocks: context.blocks,
            turn: turn
        )
        try projector.apply(snapshotEvent)
        let document = SnapshotDocument(
            hash: context.hash,
            systemVersion: context.systemVersion,
            model: route.model,
            messages: context.messages,
            blocks: context.blocks,
            thinking: route.thinking.rawValue,
            requestParams: wireParams,
            toolsDigest: toolsContext.digest
        )
        _ = try snapshots.write(document)

        // 5. 手写 loop
        let outgoingMessages = Self.materializeRequestMessages(
            context.messages, outgoing: outgoing, blobs: blobs
        )
        do {
            let outcome = try await runLoop(
                messages: outgoingMessages, toolWires: toolWires, route: route, sampling: sampling,
                turn: turn, userSeq: userEvent.seq, snapshotSeq: snapshotEvent.seq,
                ctxHash: context.hash, recalled: recalled,
                toolSeqs: [], toolChars: 0, usage: TokenUsage(),
                lastSignature: nil, repeatCount: 0, startedAt: clock.now()
            )
            let result = outcome.turnResult
            onProgress?(.finished(
                turn: turn, reply: result.reply, pendingApproval: result.pendingApprovalID != nil
            ))
            return result
        } catch {
            onProgress?(.finished(turn: turn, reply: nil, pendingApproval: false))
            throw error
        }
    }

    /// 手写 loop 主体（`send` / `runApproved` / `runWake` 共用；调用前已完成装配 / 快照与首条消息准备）。
    private func runLoop(
        messages initialMessages: [ChatMessage],
        toolWires: [JSONValue],
        route: ModelRoute,
        sampling: JSONValue,
        turn: String,
        userSeq: Int64,
        snapshotSeq: Int64,
        ctxHash: String,
        recalled: [RecallHit],
        toolSeqs initialToolSeqs: [Int64],
        toolChars initialToolChars: Int,
        usage initialUsage: TokenUsage,
        lastSignature initialLastSignature: String?,
        repeatCount initialRepeatCount: Int,
        startedAt: Date,
        wakeRequest: WakeRunRequest? = nil
    ) async throws -> LoopOutcome {
        var messages = initialMessages
        var step = 0
        var usage = initialUsage
        var toolSeqs = initialToolSeqs
        var toolChars = initialToolChars
        var lastSignature = initialLastSignature
        var repeatCount = initialRepeatCount
        let timeoutMinutes = max(1, Int(turnTimeout / 60))
        let latencyProbe = FirstTokenProbe(startedAt: startedAt, clock: clock)

        while true {
            try Task.checkCancellation()
            if step >= maxSteps {
                return try await finishReply(
                    reply: "这件事我绕了 \(maxSteps) 步还没做完，先停。",
                    wakeRequest: wakeRequest,
                    turn: turn, userSeq: userSeq, snapshotSeq: snapshotSeq,
                    ctxHash: ctxHash, usage: usage, recalled: recalled, toolSeqs: toolSeqs,
                    thinkingSteps: step, firstTokenMs: latencyProbe.value
                )
            }
            if clock.now().timeIntervalSince(startedAt) >= turnTimeout {
                return try await finishReply(
                    reply: "这件事超过 \(timeoutMinutes) 分钟了，先停。",
                    wakeRequest: wakeRequest,
                    turn: turn, userSeq: userSeq, snapshotSeq: snapshotSeq,
                    ctxHash: ctxHash, usage: usage, recalled: recalled, toolSeqs: toolSeqs,
                    thinkingSteps: step, firstTokenMs: latencyProbe.value
                )
            }
            step += 1
            onProgress?(.stepStarted(turn: turn, step: step))

            let request = ModelRequest(
                model: route.model, messages: messages, stream: true,
                thinking: route.thinking, sampling: sampling, tools: toolWires
            )
            let progress = onProgress
            let response = try await model.stream(
                request,
                onDelta: { delta in
                    latencyProbe.mark()
                    progress?(.textDelta(turn: turn, text: delta))
                },
                onReasoning: { piece in
                    progress?(.reasoningDelta(turn: turn, text: piece))
                }
            )
            try Task.checkCancellation()
            usage.prompt += response.usage.prompt
            usage.completion += response.usage.completion

            if response.toolCalls.isEmpty {
                let reply = response.text
                guard !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ModelClientError.emptyReply
                }
                return try await finishReply(
                    reply: reply, wakeRequest: wakeRequest,
                    turn: turn, userSeq: userSeq, snapshotSeq: snapshotSeq,
                    ctxHash: ctxHash, usage: usage, recalled: recalled, toolSeqs: toolSeqs,
                    thinkingSteps: step, firstTokenMs: latencyProbe.value
                )
            }

            // 本步的 assistant(tool_calls + reasoning) 进内存历史（不进账本 / 快照；Codable 只写旧键）
            messages.append(ChatMessage(
                role: "assistant", content: response.text,
                toolCalls: response.toolCalls, reasoning: response.reasoning
            ))

            let calls = response.toolCalls
            var index = 0
            while index < calls.count {
                try Task.checkCancellation()

                // 醒来回合（P4.5）：只放行 read 档 + wake_schedule，其余落 tool_result(error) 不执行；串行
                if wakeRequest != nil {
                    let call = calls[index]
                    let args = Self.parseArguments(call.arguments)
                    if let wrap = Self.noteCall(
                        call, lastSignature: &lastSignature, repeatCount: &repeatCount
                    ) {
                        return try await finishReply(
                            reply: wrap, wakeRequest: wakeRequest,
                            turn: turn, userSeq: userSeq, snapshotSeq: snapshotSeq,
                            ctxHash: ctxHash, usage: usage, recalled: recalled, toolSeqs: toolSeqs,
                            thinkingSteps: step, firstTokenMs: latencyProbe.value
                        )
                    }
                    // 醒来回合只读闸：默认只放行 read 档 + wake_schedule + self_note + wake_manage（P11：自记与闹钟是内部写，只写她自己的账本）；
                    // 完全访问 / 时间盒有效期内（`meta.access`）放开，写 / 外部照常执行；不可逆仍需确认卡。
                    // P8.2：工作台写类（派活 / 继续 / 停止 / 合并 / 丢弃）醒来回合永不执行（完全访问也不放开，防递归派活）
                    let isWorkWrite = ToolRegistry.workToolNames.contains(call.name)
                        && !WorkTools.readOnlyNames.contains(call.name)
                    let allowed = !isWorkWrite && (
                        tools.allowsElevatedAccess()
                            || tools.isReadOnly(tool: call.name, arguments: args)
                            || call.name == "wake_schedule"
                            || call.name == "self_note"
                            || call.name == "wake_manage"
                    )
                    let execution: ToolExecution
                    if allowed {
                        execution = try await tools.execute(
                            callID: call.id, tool: call.name, arguments: args, turn: turn
                        )
                    } else {
                        execution = try await tools.rejectWakeTool(
                            callID: call.id, tool: call.name, arguments: args, turn: turn
                        )
                    }
                    try Task.checkCancellation()
                    let pending = processExecution(
                        execution, callID: call.id,
                        toolSeqs: &toolSeqs, toolChars: &toolChars,
                        messages: &messages
                    )
                    onProgress?(.toolSettled(turn: turn))
                    if pending {
                        return pendingCardOutcome(
                            turn: turn, userSeq: userSeq, snapshotSeq: snapshotSeq,
                            ctxHash: ctxHash, usage: usage, approvalID: execution.approvalID,
                            wakeRequest: wakeRequest, toolSeqs: toolSeqs
                        )
                    }
                    index += 1
                    continue
                }

                // 收集从 index 起连续的只读调用（同一批 ≤4 并发）；绕圈检测逐条来
                var run: [(offset: Int, call: ModelToolCall, args: JSONValue)] = []
                var wrapUp: String?
                var next = index
                while next < calls.count {
                    let call = calls[next]
                    let args = Self.parseArguments(call.arguments)
                    guard tools.isReadOnly(tool: call.name, arguments: args) else { break }
                    if let wrap = Self.noteCall(
                        call, lastSignature: &lastSignature, repeatCount: &repeatCount
                    ) {
                        wrapUp = wrap
                        break
                    }
                    run.append((next, call, args))
                    next += 1
                }

                if !run.isEmpty {
                    let results = try await executeReadRun(run, turn: turn)
                    for item in run {
                        guard let execution = results[item.offset] else { continue }
                        let pending = processExecution(
                            execution, callID: item.call.id,
                            toolSeqs: &toolSeqs, toolChars: &toolChars,
                            messages: &messages
                        )
                        onProgress?(.toolSettled(turn: turn))
                        if pending {
                            return pendingCardOutcome(
                                turn: turn, userSeq: userSeq,
                                snapshotSeq: snapshotSeq, ctxHash: ctxHash,
                                usage: usage, approvalID: execution.approvalID,
                                wakeRequest: wakeRequest, toolSeqs: toolSeqs
                            )
                        }
                    }
                    if let wrapUp {
                        return try await finishReply(
                            reply: wrapUp, wakeRequest: wakeRequest,
                            turn: turn, userSeq: userSeq, snapshotSeq: snapshotSeq,
                            ctxHash: ctxHash, usage: usage, recalled: recalled, toolSeqs: toolSeqs,
                            thinkingSteps: step, firstTokenMs: latencyProbe.value
                        )
                    }
                    try Task.checkCancellation()
                    index = next
                    continue
                }
                if let wrapUp {
                    return try await finishReply(
                        reply: wrapUp, wakeRequest: wakeRequest,
                        turn: turn, userSeq: userSeq, snapshotSeq: snapshotSeq,
                        ctxHash: ctxHash, usage: usage, recalled: recalled, toolSeqs: toolSeqs,
                        thinkingSteps: step, firstTokenMs: latencyProbe.value
                    )
                }

                // 非只读（write / shell / external / irreversible）：串行，先跑完这一条再下一条
                let call = calls[index]
                let args = Self.parseArguments(call.arguments)
                if let wrap = Self.noteCall(
                    call, lastSignature: &lastSignature, repeatCount: &repeatCount
                ) {
                    return try await finishReply(
                        reply: wrap, wakeRequest: wakeRequest,
                        turn: turn, userSeq: userSeq, snapshotSeq: snapshotSeq,
                        ctxHash: ctxHash, usage: usage, recalled: recalled, toolSeqs: toolSeqs,
                        thinkingSteps: step, firstTokenMs: latencyProbe.value
                    )
                }
                let execution = try await tools.execute(
                    callID: call.id, tool: call.name, arguments: args, turn: turn
                )
                try Task.checkCancellation()
                let pending = processExecution(
                    execution, callID: call.id,
                    toolSeqs: &toolSeqs, toolChars: &toolChars,
                    messages: &messages
                )
                onProgress?(.toolSettled(turn: turn))
                if pending {
                    return pendingCardOutcome(
                        turn: turn, userSeq: userSeq,
                        snapshotSeq: snapshotSeq, ctxHash: ctxHash,
                        usage: usage, approvalID: execution.approvalID,
                        wakeRequest: wakeRequest, toolSeqs: toolSeqs
                    )
                }
                index += 1
            }
        }
    }

    // MARK: - 批准后回合（P3.5 runApproved）

    private func performApproved(approvalID: String) async throws -> TurnResult? {
        try Task.checkCancellation()
        guard let approval = try await approvals.approval(id: approvalID) else {
            throw AgentRuntimeError.unknownApproval(approvalID)
        }
        guard let status = ApprovalStatus(rawValue: approval.status), status == .approved else {
            throw AgentRuntimeError.approvalNotApproved(
                approvalID, ApprovalStatus(rawValue: approval.status) ?? .requested
            )
        }
        let events = try reader.readAll()
        let approvalSeq = events.last {
            $0.type == .approval && ApprovalPayload(json: $0.payload).id == approvalID
        }?.seq ?? approval.requestedSeq
        guard let callEvent = events.first(where: { $0.seq == approval.callSeq && $0.type == .toolCall }) else {
            throw AgentRuntimeError.unknownApproval(approvalID)
        }
        let call = ToolCallPayload(json: callEvent.payload)
        if try await approvals.hasExecuted(approvalID: approvalID) {
            return nil
        }
        try Task.checkCancellation()

        let startedAt = clock.now()
        let turn = await writer.newTurnID()
        let route = ModelRoutes.load(projector: projector).chat
        let sampling = MiniMaxClient.defaultSampling
        let wireParams = try ThinkingEncoding.wireParams(
            requestID: route.model, thinking: route.thinking, sampling: sampling
        )
        let webEnabled = deepSeekKeyProvider() != nil
        let toolWires = ToolRegistry.userTurnSpecs(webEnabled: webEnabled).map(\.wire)
        let workspaceRoots = workspaceRootPaths()
        let workConfig = (try? projector.workState())?.config
        let toolsContext = ToolsContext(
            conventions: ToolRegistry.conventions(
                webEnabled: webEnabled, workspaceRoots: workspaceRoots, workConfig: workConfig
            ),
            digest: ToolRegistry.digest(
                webEnabled: webEnabled, workspaceRoots: workspaceRoots, workConfig: workConfig
            )
        )
        let profile = try narrative.profile()
        let now = clock.now()
        let prior = try projector.messages()
        let history = historyContext(excludingTurn: turn, now: now)
        let context = assembler.build(
            input: "（已批准：\(approval.preview.title)）",
            channel: "s", history: prior, profile: profile,
            recalled: [], image: nil, now: now,
            tools: toolsContext, recent: history.recent, cards: history.cards,
            selfNotes: (try? projector.openSelfNotes(now: now)) ?? [],
            pronoun: SelfProfileConfig.load(projector: projector).pronoun
        )
        let snapshotEvent = try await writer.appendContextSnapshot(
            hash: context.hash,
            systemVersion: context.systemVersion,
            blocks: context.blocks,
            turn: turn,
            originSeq: approvalSeq
        )
        try projector.apply(snapshotEvent)
        _ = try snapshots.write(SnapshotDocument(
            hash: context.hash,
            systemVersion: context.systemVersion,
            model: route.model,
            messages: context.messages,
            blocks: context.blocks,
            thinking: route.thinking.rawValue,
            requestParams: wireParams,
            toolsDigest: toolsContext.digest
        ))

        let execution = try await tools.executeApproved(
            approvalID: approvalID, callID: call.callID, tool: approval.tool,
            arguments: call.args, turn: turn, approvalSeq: approvalSeq
        )
        try Task.checkCancellation()
        onProgress?(.toolSettled(turn: turn))
        if execution.status == .pendingApproval || execution.status == .pendingAnswer {
            onProgress?(.finished(turn: turn, reply: nil, pendingApproval: true))
            return pendingCardResult(
                turn: turn, userSeq: approvalSeq, snapshotSeq: snapshotEvent.seq,
                ctxHash: context.hash, usage: TokenUsage(), approvalID: execution.approvalID
            )
        }

        // 把批准的那次调用与结果喂给模型，再走同一套 ≤200 步 loop 说一句带回执的话
        // 历史里带图的消息只存 blob 引用：和 runTurn / performWake 一样先 materialize 成字节
        // （缺 blob 降级为文本标记），否则 encodeBody 见 image.data == nil 直接抛 missingImage
        var messages = Self.materializeRequestMessages(
            context.messages, outgoing: nil, blobs: blobs
        )
        let argsText = (try? LedgerCodec.encodePayloadText(call.args)) ?? "{}"
        messages.append(ChatMessage(
            role: "assistant", content: "",
            toolCalls: [ModelToolCall(id: call.callID, name: approval.tool, arguments: argsText)]
        ))
        var toolSeqs: [Int64] = []
        if let seq = execution.resultSeq, !toolSeqs.contains(seq) {
            toolSeqs.append(seq)
        }
        let fed = Self.budgetedToolContent(
            execution.modelContent, remaining: Self.maxTurnToolChars
        )
        messages.append(ChatMessage(role: "tool", content: fed, toolCallID: call.callID))
        do {
            let outcome = try await runLoop(
                messages: messages, toolWires: toolWires, route: route, sampling: sampling,
                turn: turn, userSeq: approvalSeq, snapshotSeq: snapshotEvent.seq,
                ctxHash: context.hash, recalled: [],
                toolSeqs: toolSeqs, toolChars: fed.count, usage: TokenUsage(),
                lastSignature: nil, repeatCount: 0, startedAt: startedAt
            )
            let result = outcome.turnResult
            onProgress?(.finished(
                turn: turn, reply: result.reply, pendingApproval: result.pendingApprovalID != nil
            ))
            return result
        } catch {
            onProgress?(.finished(turn: turn, reply: nil, pendingApproval: false))
            throw error
        }
    }

    // MARK: - 结果处理

    /// 把一条工具结果放进上下文：出卡返回 true（不回传 tool 消息、即停）；否则按本轮总预算截断后追加 `role:"tool"`。
    private func processExecution(
        _ execution: ToolExecution,
        callID: String,
        toolSeqs: inout [Int64],
        toolChars: inout Int,
        messages: inout [ChatMessage]
    ) -> Bool {
        if execution.status == .pendingApproval || execution.status == .pendingAnswer {
            return true
        }
        let remaining = max(0, Self.maxTurnToolChars - toolChars)
        let fed = Self.budgetedToolContent(execution.modelContent, remaining: remaining)
        toolChars += fed.count
        if let seq = execution.resultSeq, !toolSeqs.contains(seq) {
            toolSeqs.append(seq)
        }
        messages.append(ChatMessage(role: "tool", content: fed, toolCallID: callID))
        return false
    }

    /// 一轮里连续只读调用：最多 4 个并发（滑动窗口）；返回按调用 offset 索引的结果（未启动的被取消则缺省）。
    private func executeReadRun(
        _ run: [(offset: Int, call: ModelToolCall, args: JSONValue)],
        turn: String
    ) async throws -> [Int: ToolExecution] {
        guard !run.isEmpty else { return [:] }
        let runner = tools
        let limit = 4
        return try await withThrowingTaskGroup(of: (Int, ToolExecution?).self) { group in
            var iterator = run.makeIterator()
            for _ in 0..<limit {
                guard let item = iterator.next() else { break }
                group.addTask {
                    if Task.isCancelled { return (item.offset, nil) }
                    let execution = try await runner.execute(
                        callID: item.call.id, tool: item.call.name, arguments: item.args, turn: turn
                    )
                    return (item.offset, execution)
                }
            }
            var results: [Int: ToolExecution] = [:]
            while let (offset, execution) = try await group.next() {
                if let execution { results[offset] = execution }
                if let item = iterator.next() {
                    group.addTask {
                        if Task.isCancelled { return (item.offset, nil) }
                        let execution = try await runner.execute(
                            callID: item.call.id, tool: item.call.name, arguments: item.args, turn: turn
                        )
                        return (item.offset, execution)
                    }
                }
            }
            return results
        }
    }

    /// 绕圈检测：连续同名同参第 3 次返回收口句（调用方不执行这一次）。
    static func noteCall(
        _ call: ModelToolCall,
        lastSignature: inout String?,
        repeatCount: inout Int
    ) -> String? {
        let signature = call.name + "\u{0}" + call.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        if signature == lastSignature {
            repeatCount += 1
        } else {
            lastSignature = signature
            repeatCount = 1
        }
        return repeatCount >= loopRepeatLimit
            ? "这件事我绕了 \(loopRepeatLimit) 圈还卡在同一个调用上，先停。"
            : nil
    }

    /// 本轮工具结果进上下文的总量预算（≤ 12k 字）；超了截断带「截断」字样。
    static func budgetedToolContent(_ content: String, remaining: Int) -> String {
        guard remaining > 0 else {
            return "…（本轮工具结果已到 \(maxTurnToolChars) 字上限，截断）"
        }
        guard content.count > remaining else { return content }
        return String(content.prefix(remaining)) + "…（截断，原长 \(content.count) 字）"
    }

    static func parseArguments(_ raw: String) -> JSONValue {
        guard let data = raw.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return .object([:])
        }
        return value
    }

    private func finishTurn(
        reply: String,
        turn: String,
        userSeq: Int64,
        snapshotSeq: Int64,
        ctxHash: String,
        usage: TokenUsage,
        recalled: [RecallHit],
        toolSeqs: [Int64],
        thinkingSteps: Int,
        firstTokenMs: Int? = nil
    ) async throws -> TurnResult {
        try Task.checkCancellation()
        let assistantEvent = try await writer.appendAssistantMessage(
            text: reply,
            ctxHash: ctxHash,
            usage: usage,
            turn: turn,
            grounding: Self.groundingJSON(recalled: recalled, toolSeqs: toolSeqs),
            thinkingCount: thinkingSteps > 0 ? thinkingSteps : nil,
            latencyMs: firstTokenMs
        )
        try projector.apply(assistantEvent)
        // P10.1：入账的 token 记进共享用量计（预算判定与账本读模型同口径）
        await usageMeter.recordTokens(usage)
        _ = try? snapshots.prune(now: clock.now())
        return TurnResult(
            turn: turn,
            userSeq: userSeq,
            snapshotSeq: snapshotSeq,
            assistantSeq: assistantEvent.seq,
            reply: reply,
            usage: usage,
            ctxHash: ctxHash,
            pendingApprovalID: nil
        )
    }

    private func pendingCardResult(
        turn: String,
        userSeq: Int64,
        snapshotSeq: Int64,
        ctxHash: String,
        usage: TokenUsage,
        approvalID: String?
    ) -> TurnResult {
        TurnResult(
            turn: turn,
            userSeq: userSeq,
            snapshotSeq: snapshotSeq,
            assistantSeq: nil,
            reply: nil,
            usage: usage,
            ctxHash: ctxHash,
            pendingApprovalID: approvalID
        )
    }

    // MARK: - 醒来回合收尾（P4.5：门 3）

    /// 普通回合 → `finishTurn`；醒来回合 → `finishWake`（门 3 校验后决定是否写 `assistant_message`）。
    private func finishReply(
        reply: String,
        wakeRequest: WakeRunRequest?,
        turn: String,
        userSeq: Int64,
        snapshotSeq: Int64,
        ctxHash: String,
        usage: TokenUsage,
        recalled: [RecallHit],
        toolSeqs: [Int64],
        thinkingSteps: Int,
        firstTokenMs: Int? = nil
    ) async throws -> LoopOutcome {
        if let wakeRequest {
            return try await finishWake(
                reply: reply, request: wakeRequest, turn: turn,
                snapshotSeq: snapshotSeq, ctxHash: ctxHash, usage: usage, toolSeqs: toolSeqs
            )
        }
        let result = try await finishTurn(
            reply: reply, turn: turn, userSeq: userSeq, snapshotSeq: snapshotSeq,
            ctxHash: ctxHash, usage: usage, recalled: recalled, toolSeqs: toolSeqs,
            thinkingSteps: thinkingSteps, firstTokenMs: firstTokenMs
        )
        return LoopOutcome(turnResult: result, wake: nil)
    }

    /// 门 3：主动开口必须说得出处（evidence = 候选 + 本轮 tool_result seq，都在账本上）。
    /// 不过 → 不写 `assistant_message`，写 `decision(gate:"evidence", passed:false, reason:"no_source")`。
    /// `quietOnly` → 不写 `assistant_message`，结果文本交回调度器写 `wake(result)`。
    private func finishWake(
        reply: String,
        request: WakeRunRequest,
        turn: String,
        snapshotSeq: Int64,
        ctxHash: String,
        usage: TokenUsage,
        toolSeqs: [Int64]
    ) async throws -> LoopOutcome {
        try Task.checkCancellation()
        let events = (try? reader.readAll()) ?? []
        let existing = Set(events.map(\.seq))
        // P11.3：自记驱动的开口写 `assistant_message(kind:"share")`（随口说，不占事务开口额度）
        let messageKind = request.injection.ownerKind == .selfNote ? "share" : request.kind
        // 只把成功的 tool_result 当证据（被拒 / 出错的不算「查到了」）
        let okTools = Set(events.filter {
            $0.type == .toolResult && ToolResultPayload(json: $0.payload).status == .ok
        }.map(\.seq))
        let successfulTools = toolSeqs.filter { okTools.contains($0) }
        var evidence: [Int64] = []
        for seq in request.injection.evidenceSeqs + successfulTools where !evidence.contains(seq) {
            evidence.append(seq)
        }
        let allowed = Set(evidence.filter { existing.contains($0) })
        let gate3 = WakeGate.evidence(evidenceSeqs: evidence, allowedSeqs: allowed)
        let grounding: JSONValue = .object([
            "recall_seqs": .array([]),
            "evidence_seqs": .array(evidence.map { .int($0) }),
            "tool_seqs": .array(successfulTools.map { .int($0) }),
        ])

        if !gate3.passed {
            let decision = try await writer.appendDecision(
                DecisionPayload(
                    gate: "evidence", passed: false, reason: "no_source",
                    wakeID: request.wakeID, evidence: evidence
                ),
                source: .assistant, turn: turn, originSeq: request.wakeSeq
            )
            try projector.apply(decision)
            _ = try? snapshots.prune(now: clock.now())
            let turnResult = TurnResult(
                turn: turn, userSeq: request.wakeSeq, snapshotSeq: snapshotSeq,
                assistantSeq: nil, reply: nil, usage: usage,
                ctxHash: ctxHash, pendingApprovalID: nil
            )
            let wake = WakeRunOutcome(
                turn: turn, snapshotSeq: snapshotSeq, ctxHash: ctxHash,
                reply: reply, assistantSeq: nil, kind: nil, resultText: reply,
                evidenceSeqs: evidence, toolSeqs: toolSeqs, usage: usage,
                evidenceRejected: true, decisionSeq: decision.seq,
                selfNoteID: request.injection.selfNoteID
            )
            return LoopOutcome(turnResult: turnResult, wake: wake)
        }

        var assistantSeq: Int64?
        if !request.injection.quietOnly && !request.shadow {
            let event = try await writer.appendAssistantMessage(
                text: reply, ctxHash: ctxHash, usage: usage, turn: turn,
                originSeq: request.wakeSeq, kind: messageKind, grounding: grounding
            )
            try projector.apply(event)
            await usageMeter.recordTokens(usage)
            assistantSeq = event.seq
        }
        _ = try? snapshots.prune(now: clock.now())
        let turnResult = TurnResult(
            turn: turn, userSeq: request.wakeSeq, snapshotSeq: snapshotSeq,
            assistantSeq: assistantSeq,
            reply: assistantSeq == nil ? nil : reply,
            usage: usage, ctxHash: ctxHash, pendingApprovalID: nil
        )
        let wake = WakeRunOutcome(
            turn: turn, snapshotSeq: snapshotSeq, ctxHash: ctxHash,
            reply: reply, assistantSeq: assistantSeq,
            kind: assistantSeq == nil ? nil : messageKind,
            resultText: reply, evidenceSeqs: evidence, toolSeqs: toolSeqs, usage: usage,
            selfNoteID: request.injection.selfNoteID
        )
        return LoopOutcome(turnResult: turnResult, wake: wake)
    }

    private func pendingCardOutcome(
        turn: String,
        userSeq: Int64,
        snapshotSeq: Int64,
        ctxHash: String,
        usage: TokenUsage,
        approvalID: String?,
        wakeRequest: WakeRunRequest?,
        toolSeqs: [Int64]
    ) -> LoopOutcome {
        let result = pendingCardResult(
            turn: turn, userSeq: userSeq, snapshotSeq: snapshotSeq,
            ctxHash: ctxHash, usage: usage, approvalID: approvalID
        )
        guard let wakeRequest else {
            return LoopOutcome(turnResult: result, wake: nil)
        }
        let wake = WakeRunOutcome(
            turn: turn, snapshotSeq: snapshotSeq, ctxHash: ctxHash,
            reply: nil, assistantSeq: nil, kind: nil, resultText: nil,
            evidenceSeqs: [], toolSeqs: toolSeqs, usage: usage,
            pendingApprovalID: approvalID,
            selfNoteID: wakeRequest.injection.selfNoteID
        )
        return LoopOutcome(turnResult: result, wake: wake)
    }

    // MARK: - 每轮层的历史摘要（最近工具结果 / 挂着的卡）

    private func historyContext(
        excludingTurn turn: String,
        now: Date
    ) -> (recent: [RecentToolResult], cards: [OpenCardSummary]) {
        // P10.5 补（M2）：不再全量读账本——最近 turn / tool_result / 审批时间戳都走投影定点查询
        let turns = (try? projector.recentTurns(excluding: turn, limit: 10)) ?? []
        let resultEvents = (try? projector.toolResults(turns: turns)) ?? []

        // 本回合之外最近 10 轮里的 tool_result 摘要（每条 ≤1 行、带 seq）
        var recent: [RecentToolResult] = []
        for event in resultEvents {
            let payload = ToolResultPayload(json: event.payload)
            recent.append(RecentToolResult(
                seq: event.seq, tool: payload.tool, status: payload.status,
                summary: payload.summary
            ))
        }
        if recent.count > 20 {
            recent = Array(recent.suffix(20))
        }

        // 挂着的卡：未决全部；刚过期（1 小时内）最新 1 条；24h 内被拒最新 1 条
        let approvals = (try? projector.approvals()) ?? []
        var latestDecision: [String: Date] = [:]
        for (id, ts) in (try? projector.approvalLatestTimestamps()) ?? [:] {
            guard let date = Timestamp.parse(ts) else { continue }
            latestDecision[id] = date
        }
        var cards: [OpenCardSummary] = []
        for approval in approvals where approval.status == ApprovalStatus.requested.rawValue {
            cards.append(OpenCardSummary(
                id: approval.id, tool: approval.tool, status: .requested,
                title: approval.preview.title, expiresAt: approval.expiresAt
            ))
        }
        var latestExpired: (ProjectedApproval, Date)?
        var latestRejected: (ProjectedApproval, Date)?
        for approval in approvals {
            guard let status = ApprovalStatus(rawValue: approval.status) else { continue }
            let decidedAt = latestDecision[approval.id]
                ?? Timestamp.parse(approval.expiresAt)
                ?? .distantPast
            switch status {
            case .expired:
                let age = now.timeIntervalSince(decidedAt)
                if age >= -60, age <= 3_600 {
                    if latestExpired == nil || decidedAt > latestExpired!.1 {
                        latestExpired = (approval, decidedAt)
                    }
                }
            case .rejected:
                let age = now.timeIntervalSince(decidedAt)
                if age >= -60, age <= 86_400 {
                    if latestRejected == nil || decidedAt > latestRejected!.1 {
                        latestRejected = (approval, decidedAt)
                    }
                }
            default:
                break
            }
        }
        if let (approval, _) = latestExpired {
            cards.append(OpenCardSummary(
                id: approval.id, tool: approval.tool, status: .expired,
                title: approval.preview.title, expiresAt: approval.expiresAt
            ))
        }
        if let (approval, _) = latestRejected {
            cards.append(OpenCardSummary(
                id: approval.id, tool: approval.tool, status: .rejected,
                title: approval.preview.title, expiresAt: approval.expiresAt
            ))
        }
        return (recent, cards)
    }

    // MARK: - 图片字节装配（P2a §5）

    /// 把消息里的 blob 引用换成内存派生字节；当前轮用预派生结果，历史缺 blob 降级为文本 +「图已不在」。
    static func materializeRequestMessages(
        _ messages: [ChatMessage],
        outgoing: (data: Data, mime: String)?,
        blobs: BlobStore
    ) -> [ChatMessage] {
        var result: [ChatMessage] = []
        result.reserveCapacity(messages.count)
        for (index, message) in messages.enumerated() {
            guard let image = message.image else {
                result.append(message)
                continue
            }
            if index == messages.count - 1, let outgoing {
                result.append(message.withImageData(outgoing.data, mime: outgoing.mime))
                continue
            }
            let ref = BlobRef(sha256: image.ref.sha256, bytes: image.ref.bytes, mime: image.ref.mime)
            if let original = blobs.read(ref),
               let derived = ImageNormalizer.outgoingPayload(data: original, mime: ref.mime) {
                result.append(message.withImageData(derived.data, mime: derived.mime))
            } else {
                let marker = "\n（图已不在：\(image.ref.sha256.prefix(8))）"
                result.append(ChatMessage(role: message.role, content: message.content + marker))
            }
        }
        return result
    }

    // MARK: - grounding（P2 §8.4 + P3.4）

    /// `{recall_seqs, evidence_seqs, tool_seqs}`：本轮真实给出的召回 seq、其中 evidence=true 的 seq、
    /// 以及本轮执行过的 `tool_result` seq（`tool_output` 在 P2 已是 evidence=true 的来源）。
    public static func groundingJSON(recalled: [RecallHit], toolSeqs: [Int64] = []) -> JSONValue {
        var recallSeqs: [Int64] = []
        var evidenceSeqs: [Int64] = []
        for hit in recalled {
            if !recallSeqs.contains(hit.seq) { recallSeqs.append(hit.seq) }
            if hit.evidence, !evidenceSeqs.contains(hit.seq) { evidenceSeqs.append(hit.seq) }
        }
        var uniqueToolSeqs: [Int64] = []
        for seq in toolSeqs where !uniqueToolSeqs.contains(seq) {
            uniqueToolSeqs.append(seq)
        }
        return .object([
            "recall_seqs": .array(recallSeqs.map { .int($0) }),
            "evidence_seqs": .array(evidenceSeqs.map { .int($0) }),
            "tool_seqs": .array(uniqueToolSeqs.map { .int($0) }),
        ])
    }

    // MARK: - 串行闸（actor 可重入，model.stream 的 await 期间不许别的回合插进来）

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            // 所有权直接转给下一个等着的回合，busy 保持 true
            waiters.removeFirst().resume()
        }
    }
}


/// P7.3：首 token 延迟探针（流式首个 text delta 到达时间；非流式 / 未收到 delta → nil）。
private final class FirstTokenProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let startedAt: Date
    private let clock: Clock
    private var ms: Int?

    init(startedAt: Date, clock: Clock) {
        self.startedAt = startedAt
        self.clock = clock
    }

    func mark() {
        lock.lock()
        defer { lock.unlock() }
        guard ms == nil else { return }
        ms = max(0, Int(clock.now().timeIntervalSince(startedAt) * 1000))
    }

    var value: Int? {
        lock.lock()
        defer { lock.unlock() }
        return ms
    }
}
