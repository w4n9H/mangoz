import Foundation

/// 工作台任务操作错误（`TaskBoard` 返回给工具层 / App）。
public enum WorkBoardError: Error, Equatable, CustomStringConvertible {
    case argsInvalid(String)
    case notFound(String)
    case stateConflict(String)
    case sandboxUnavailable(String)
    case modelUnavailable(String)
    case worktreeFailed(String)
    case mergeConflict([String])

    public var description: String {
        switch self {
        case .argsInvalid(let message), .notFound(let message), .stateConflict(let message),
             .sandboxUnavailable(let message), .modelUnavailable(let message),
             .worktreeFailed(let message):
            return message
        case .mergeConflict(let files):
            let list = files.joined(separator: ", ")
            return "合并有冲突，未执行（主分支未动）：\(list)"
        }
    }
}

/// 唤醒入队接口（`WakeScheduler` 实现；测试可注入记录桩）。
public protocol WorkerEventNotifying: Sendable {
    func enqueueWorkerEvent(taskID: String, kind: String) async
}

/// 运行中 worker 计数的线程安全镜像（App 退出确认需要同步读；`TaskBoard` actor 内更新）。
public final class RunningCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0

    public init() {}

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func increment() {
        lock.lock()
        current += 1
        lock.unlock()
    }

    func decrement() {
        lock.lock()
        current = max(0, current - 1)
        lock.unlock()
    }
}

/// 工作台任务板（actor，P8 §4 / §10 P8.2）：
///
/// - 异步队列：默认并发 3（`meta.work.config` 1–5 可配）、同仓库允许多任务并行（各 worktree / 分支）、FIFO 排队；
/// - 状态机：`queued → running → needs_review | failed | paused | interrupted`；`needs_review → merged | discarded | archived`；
///   `paused / failed / interrupted → running`（`work_continue` 新会话）；`queued → discarded`；
/// - 幂等：同仓库 + 同标题 + 5 min 内未终态 → 返回既有任务；
/// - 恢复：启动扫 `meta.work.tasks`，`running → interrupted`；`queued` 保持 `queued` 但不自动起，等 `resumeAll()`；
/// - 每任务独立 Swift `Task` + 独立 worktree；停止 / 退出取消时调 `backend.cancel` 杀 shell 进程组。
public actor TaskBoard {
    public let root: URL
    public let home: URL
    private let writer: LedgerWriter
    private let projector: Projector
    private let store: WorkStore
    private let clock: Clock
    private let backend: any WorkerBackend
    private let wake: (any WorkerEventNotifying)?
    private let probe: @Sendable () -> SandboxStatus
    private let allowNoSandbox: Bool
    private let onChange: (@Sendable () -> Void)?
    private let usageMeter: UsageMeter

    private var tasks: [String: WorkTask] = [:]
    /// 等待起 worker 的任务（FIFO）：新 `queued` 与并发满时排队的 `continue`。
    private var queue: [String] = []
    /// 排队中的 `continue` 交底 prompt（起 worker 时取走）。
    private var pendingPrompts: [String: String] = [:]
    /// `delegate` / `continue` 选定的模型思考档（起 worker 时取走；缺省按模型默认）。
    private var pendingThinking: [String: ThinkingLevel] = [:]
    private var runningTasks: [String: Task<Void, Never>] = [:]
    private var startedAt: [String: Date] = [:]
    private var cancelRequested: Set<String> = []
    private var quitCancelling = false
    private var didRecover = false
    private var draining = false
    private var drainAgain = false

    /// 真正在跑 worker 的数量（App 退出确认同步读）。
    public nonisolated let runningCounter = RunningCounter()
    public nonisolated var runningCount: Int { runningCounter.count }

    public init(
        root: URL,
        writer: LedgerWriter,
        projector: Projector,
        clock: Clock = SystemClock(),
        backend: any WorkerBackend,
        wake: (any WorkerEventNotifying)? = nil,
        home: URL = URL(fileURLWithPath: NSHomeDirectory()),
        probe: @escaping @Sendable () -> SandboxStatus = { SandboxProbe.check() },
        allowNoSandbox: Bool = ProcessInfo.processInfo.environment["MANGOZ_WORK_NO_SANDBOX"] == "1",
        onChange: (@Sendable () -> Void)? = nil,
        usageMeter: UsageMeter? = nil
    ) {
        self.root = root
        self.home = home
        self.writer = writer
        self.projector = projector
        self.store = WorkStore(writer: writer)
        self.clock = clock
        self.backend = backend
        self.wake = wake
        self.probe = probe
        self.allowNoSandbox = allowNoSandbox
        self.onChange = onChange
        self.usageMeter = usageMeter ?? UsageMeter(clock: clock)
        self.tasks = (try? projector.workState().tasks) ?? [:]
    }

    // MARK: - 启动恢复 / 退出

    /// 启动扫描：`running → interrupted`（写事件 + 唤醒）；`queued` 保持 `queued` 但不自动起。
    /// 返回未完成任务数（`interrupted + queued`），供重启横幅显示。
    @discardableResult
    public func recoverOnStartup() async -> Int {
        guard !didRecover else {
            return tasks.values.filter { $0.status == .interrupted || $0.status == .queued }.count
        }
        didRecover = true
        let state = (try? projector.workState()) ?? .empty
        tasks = state.tasks
        for task in state.sortedTasks where task.status == .running {
            _ = try? await persist(WorkTaskEvent(
                taskID: task.taskID, action: "interrupted", status: .interrupted,
                durationSeconds: task.durationSeconds, lastResult: "上次被中断"
            ))
            await notifyWake(taskID: task.taskID, kind: "interrupted")
        }
        return tasks.values.filter { $0.status == .interrupted || $0.status == .queued }.count
    }

    /// 退出确认后调用：取消全部 running worker（杀 shell 进程组）并全部写 `interrupted`；
    /// `queued` 留 `queued`（重启后也不自动起）。返回被中断的任务数。
    @discardableResult
    public func cancelAllForQuit() async -> Int {
        quitCancelling = true
        let ids = Array(runningTasks.keys)
        for id in ids {
            cancelRequested.insert(id)
            await backend.cancel(taskID: id)
        }
        for id in ids {
            runningTasks[id]?.cancel()
        }
        for id in ids {
            if let runner = runningTasks[id] { await runner.value }
        }
        queue.removeAll()
        pendingPrompts.removeAll()
        pendingThinking.removeAll()
        cancelRequested.removeAll()
        quitCancelling = false
        return ids.count
    }

    /// 重启横幅「全部接上」：`interrupted → work_continue`（新会话）、`queued` 恢复排队；返回处理数量。
    @discardableResult
    public func resumeAll() async -> Int {
        var count = 0
        let snapshot = sortedTasks()
        var interruptedIDs: [String] = []
        for task in snapshot {
            switch task.status {
            case .interrupted:
                interruptedIDs.append(task.taskID)
            case .queued:
                if !queue.contains(task.taskID) { queue.append(task.taskID) }
                count += 1
            default:
                break
            }
        }
        for id in interruptedIDs {
            if case .success = await continueTask(taskID: id, instruction: nil) {
                count += 1
            }
        }
        await drain()
        return count
    }

    // MARK: - 读

    public func task(id: String) -> WorkTask? { tasks[id] }

    public func allTasks() -> [WorkTask] { sortedTasks() }

    public func availableModels() async -> [WorkerModelOption] {
        await backend.availableModels()
    }

    public func currentConfig() -> WorkConfig {
        (try? projector.workState().config) ?? .defaults
    }

    public func sandboxReport() -> WorkTools.SandboxReport {
        let status = probe()
        return WorkTools.SandboxReport(
            available: status.available, reason: status.reason, sandboxed: !allowNoSandbox
        )
    }

    /// 任务 diff（相对基线现算；运行中也可看）。
    public func diffSummary(taskID: String) async -> Result<DiffSummary, WorkBoardError> {
        guard let task = tasks[taskID] else { return .failure(.notFound("找不到任务：\(taskID)")) }
        guard !task.worktree.isEmpty,
              FileManager.default.fileExists(atPath: task.worktree) else {
            return .failure(.worktreeFailed("任务 \(taskID) 的 worktree 不存在：\(task.worktree)"))
        }
        let manager = manager(for: task)
        let worktree = URL(fileURLWithPath: task.worktree, isDirectory: true)
        do {
            let summary = try await retryGit {
                try manager.diffSummary(worktree: worktree, baseline: task.baseline)
            }
            return .success(summary)
        } catch {
            return .failure(.worktreeFailed(describe(error)))
        }
    }

    // MARK: - 派活（work_delegate）

    /// 派一条活：幂等检查 → 模型 / 沙箱可用性 → 建 worktree / 分支 + push guard → 写 `created` → FIFO 入队即返回。
    public func delegate(
        title: String,
        prompt: String,
        repo: URL,
        modelID: String? = nil,
        thinking: ThinkingLevel? = nil
    ) async -> Result<WorkTask, WorkBoardError> {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return .failure(.argsInvalid("任务标题不能为空")) }
        guard !trimmedPrompt.isEmpty else { return .failure(.argsInvalid("任务单不能为空")) }
        let repoURL = repo.standardizedFileURL

        // 幂等：同仓库 + 同标题 + 5 min 内存在未终态任务 → 返回既有 task_id
        let now = clock.now()
        let existing = tasks.values
            .filter { task in
                guard task.repo == repoURL.path, task.title == trimmedTitle, !task.status.isTerminal else {
                    return false
                }
                guard let created = Timestamp.parse(task.createdAt) else { return false }
                let age = now.timeIntervalSince(created)
                return age >= 0 && age <= 300
            }
            .max { $0.createdAt < $1.createdAt }
        if let existing {
            await drain()
            return .success(existing)
        }

        // 模型：缺省用「模型与思考 → 工作台」（`ModelRoutes.worker`）
        let routes = ModelRoutes.load(projector: projector)
        let selection = WorkerModelCatalog.defaultSelection(from: routes)
        let chosenID = (modelID?.isEmpty == false ? modelID! : selection.modelID)
        guard let option = WorkerModelCatalog.option(forID: chosenID) else {
            return .failure(.modelUnavailable("未知 worker 模型：\(chosenID)"))
        }
        let available = await backend.availableModels()
        guard !available.isEmpty else {
            return .failure(.modelUnavailable("还没有可用的 worker 模型（请先在设置里配置模型 key）"))
        }
        guard available.contains(where: { $0.id == chosenID }) else {
            return .failure(.modelUnavailable("模型 \(chosenID) 当前不可用"))
        }
        let chosenThinking = thinking ?? (chosenID == selection.modelID ? selection.thinking : option.thinking)

        // 沙箱 fail closed：不可用不建任务、不裸跑
        if !allowNoSandbox {
            let status = probe()
            guard status.available else {
                return .failure(.sandboxUnavailable("沙箱不可用：\(status.reason ?? "sandbox-exec 自检失败")"))
            }
        }

        let manager = WorktreeManager(repo: repoURL, worktreesRoot: AppPaths.worktreesRoot(root: root))
        guard manager.isGitRepository() else {
            return .failure(.worktreeFailed("\(repoURL.path) 不是 git 仓库"))
        }
        do {
            let baseline = try await retryGit { try manager.baselineSHA() }
            let taskID = makeTaskID(manager: manager)
            let worktree = try await retryGit { try manager.add(taskID: taskID, baseline: baseline) }
            let branch = manager.branchName(taskID: taskID)
            let pushGuard = manager.installPushGuard()
            let created = try await persist(WorkTaskEvent(
                taskID: taskID,
                action: "created",
                status: .queued,
                title: trimmedTitle,
                prompt: trimmedPrompt,
                role: WorkPrompt.generalRole,
                model: chosenID,
                repo: repoURL.path,
                branch: branch,
                worktree: worktree.path,
                baseline: baseline,
                durationSeconds: 0,
                filesChanged: 0,
                pushGuard: pushGuard
            ))
            pendingThinking[taskID] = chosenThinking
            queue.append(taskID)
            await drain()
            return .success(tasks[taskID] ?? created)
        } catch {
            return .failure(.worktreeFailed(describe(error)))
        }
    }

    // MARK: - 停止 / 继续

    /// 停止：`running` → 取消 worker（杀 shell 进程组）→ `paused`；`queued` → 移出队列 → `paused`。
    /// worktree / 改动 / 分支全部保留。
    public func stop(taskID: String) async -> Result<WorkTask, WorkBoardError> {
        guard let task = tasks[taskID] else { return .failure(.notFound("找不到任务：\(taskID)")) }
        switch task.status {
        case .running:
            if let runner = runningTasks[taskID] {
                cancelRequested.insert(taskID)
                await backend.cancel(taskID: taskID)
                runner.cancel()
                await runner.value
                if let updated = tasks[taskID] { return .success(updated) }
                return .failure(.notFound("找不到任务：\(taskID)"))
            }
            // 已写 resumed/instructed 但还在等并发空位
            queue.removeAll { $0 == taskID }
            pendingPrompts.removeValue(forKey: taskID)
            pendingThinking.removeValue(forKey: taskID)
            guard let updated = try? await persist(WorkTaskEvent(
                taskID: taskID, action: "stopped", status: .paused,
                durationSeconds: task.durationSeconds, filesChanged: task.filesChanged,
                errorCode: "", lastResult: "被停止"
            )) else { return .failure(.notFound("找不到任务：\(taskID)")) }
            return .success(updated)
        case .queued:
            queue.removeAll { $0 == taskID }
            pendingPrompts.removeValue(forKey: taskID)
            pendingThinking.removeValue(forKey: taskID)
            guard let updated = try? await persist(WorkTaskEvent(
                taskID: taskID, action: "stopped", status: .paused,
                durationSeconds: task.durationSeconds, filesChanged: task.filesChanged,
                errorCode: "", lastResult: "被停止"
            )) else { return .failure(.notFound("找不到任务：\(taskID)")) }
            return .success(updated)
        default:
            return .failure(.stateConflict("任务状态是「\(task.status.displayName)」，不需要停止"))
        }
    }

    /// 继续 / 返工（`work_continue`）：同一 worktree 起全新会话，交底 prompt = 原任务单 + 当前 diff stat + 上次结果 + 新指令。
    /// `paused / failed / interrupted → resumed`；`needs_review → instructed`；`running / queued` 返回冲突。
    public func continueTask(
        taskID: String,
        instruction: String? = nil
    ) async -> Result<WorkTask, WorkBoardError> {
        guard let task = tasks[taskID] else { return .failure(.notFound("找不到任务：\(taskID)")) }
        let trimmedInstruction = instruction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let instructionValue: String? = trimmedInstruction.isEmpty ? nil : trimmedInstruction
        let action: String
        switch task.status {
        case .paused, .failed, .interrupted:
            action = "resumed"
        case .needsReview:
            action = "instructed"
        case .running, .queued:
            return .failure(.stateConflict(
                "任务状态是「\(task.status.displayName)」，请先 work_stop 或等它跑完再继续"
            ))
        case .merged, .discarded, .archived:
            return .failure(.stateConflict("任务已结束（\(task.status.displayName)），不能再继续"))
        }

        let worktree = URL(fileURLWithPath: task.worktree, isDirectory: true)
        guard !task.worktree.isEmpty, FileManager.default.fileExists(atPath: worktree.path) else {
            return .failure(.worktreeFailed("任务 \(taskID) 的 worktree 不存在，无法继续：\(task.worktree)"))
        }
        let manager = manager(for: task)
        let summary = try? await retryGit {
            try manager.diffSummary(worktree: worktree, baseline: task.baseline)
        }
        let diffStat = summary.map { HandoffPrompt.diffStatText($0) } ?? HandoffPrompt.emptyChangesText
        let handoff = HandoffPrompt.build(
            prompt: task.prompt, diffStat: diffStat,
            lastResult: task.lastResult ?? "", instruction: instructionValue
        )

        do {
            let updated = try await persist(WorkTaskEvent(
                taskID: taskID, action: action, status: .running,
                instruction: instructionValue, model: task.model,
                errorCode: ""
            ))
            pendingThinking[taskID] = resolvedThinking(modelID: task.model)
            if !quitCancelling, runningTasks.count < currentConfig().concurrency {
                await launch(taskID: taskID, prompt: handoff)
            } else {
                pendingPrompts[taskID] = handoff
                queue.append(taskID)
            }
            return .success(tasks[taskID] ?? updated)
        } catch {
            return .failure(.worktreeFailed(describe(error)))
        }
    }

    // MARK: - 合并 / 丢弃 / 归档

    /// 合并干跑（`work_merge` 第一段卡前）：无冲突返回 dry-run；有冲突写 `merge_conflict` 并返回冲突文件。
    public func previewMerge(taskID: String) async -> Result<MergeDryRun, WorkBoardError> {
        guard let task = tasks[taskID] else { return .failure(.notFound("找不到任务：\(taskID)")) }
        guard task.status == .needsReview else {
            return .failure(.stateConflict(mergeConflictStateMessage(task)))
        }
        let manager = manager(for: task)
        do {
            let dryRun = try await retryGit { try manager.mergeDryRun(taskID: taskID) }
            if dryRun.hasConflicts {
                try? await markMergeConflict(taskID: taskID, files: dryRun.conflictFiles)
                return .failure(.mergeConflict(dryRun.conflictFiles))
            }
            return .success(dryRun)
        } catch {
            return .failure(.worktreeFailed(describe(error)))
        }
    }

    /// 「全部合并」结果：每条独立合并（--no-ff、不 push）；冲突 / 失败的留在待确认，不阻塞其他任务。
    public struct BatchMergeOutcome: Equatable, Sendable {
        public var merged: [String: String] = [:]
        public var conflicts: [String: [String]] = [:]
        public var failed: [String: String] = [:]

        public init() {}
    }

    /// 执行合并：dry-run 判冲突 →（兜底提交未提交改动）→ `merge --no-ff` → 写 `merged` + `merge_commit`。
    /// 两条调用方：① 工作台人类直接点「合并」（不带 approvalID / receiptID，工作台内即确认）；
    /// ② `ToolExecutor` 的 `work_merge`（单次审批卡通过后带 approvalID / receiptID）。
    /// 幂等：已 `merged` 直接返回既有 `merge_commit`。
    public func merge(
        taskID: String, approvalID: String? = nil, receiptID: String? = nil
    ) async -> Result<String, WorkBoardError> {
        guard let task = tasks[taskID] else { return .failure(.notFound("找不到任务：\(taskID)")) }
        if task.status == .merged { return .success(task.mergeCommit ?? "") }
        guard task.status == .needsReview else {
            return .failure(.stateConflict(mergeConflictStateMessage(task)))
        }
        let manager = manager(for: task)
        do {
            let dryRun = try await retryGit { try manager.mergeDryRun(taskID: taskID) }
            if dryRun.hasConflicts {
                try? await markMergeConflict(taskID: taskID, files: dryRun.conflictFiles)
                return .failure(.mergeConflict(dryRun.conflictFiles))
            }
            _ = try? await retryGit { try manager.commitPendingChanges(taskID: taskID) }
            let commit: String
            do {
                commit = try await retryGit { try manager.merge(taskID: taskID) }
            } catch let error as WorktreeError {
                if case .mergeConflict(let files) = error {
                    try? await markMergeConflict(taskID: taskID, files: files)
                    return .failure(.mergeConflict(files))
                }
                throw error
            }
            _ = try? await persist(WorkTaskEvent(
                taskID: taskID, action: "merged", status: .merged,
                errorCode: "", approvalID: approvalID, receiptID: receiptID,
                mergeCommit: commit
            ))
            return .success(commit)
        } catch {
            return .failure(.worktreeFailed(describe(error)))
        }
    }

    /// 工作台「合并全部」：把当前所有待确认任务按创建顺序逐条合并到当前分支（不 push）。
    /// 人在工作台亲自点的动作不弹审批卡（git + 账本留痕）；冲突 / 失败的单条保留待确认，不影响其他条。
    public func mergeAllNeedsReview() async -> BatchMergeOutcome {
        let ids = tasks.values
            .filter { $0.status == .needsReview }
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.taskID < rhs.taskID
            }
            .map(\.taskID)
        var outcome = BatchMergeOutcome()
        for id in ids {
            switch await merge(taskID: id) {
            case .success(let commit):
                outcome.merged[id] = commit
            case .failure(.mergeConflict(let files)):
                outcome.conflicts[id] = files
            case .failure(let error):
                outcome.failed[id] = error.description
            }
        }
        return outcome
    }

    /// 丢弃（确认后）：删 worktree + 删分支 → 写 `discarded`（幂等：已 `discarded` 直接返回）。
    public func discard(
        taskID: String, approvalID: String? = nil, receiptID: String? = nil
    ) async -> Result<WorkTask, WorkBoardError> {
        guard let task = tasks[taskID] else { return .failure(.notFound("找不到任务：\(taskID)")) }
        if task.status == .discarded { return .success(task) }
        switch task.status {
        case .merged, .archived, .discarded:
            return .failure(.stateConflict("任务状态是「\(task.status.displayName)」，不能丢弃"))
        case .running:
            return .failure(.stateConflict("任务还在运行，请先 work_stop 再丢弃"))
        default:
            break
        }
        queue.removeAll { $0 == taskID }
        pendingPrompts.removeValue(forKey: taskID)
        pendingThinking.removeValue(forKey: taskID)
        let manager = manager(for: task)
        do {
            try await retryGit { try manager.discard(taskID: taskID) }
            let updated = try await persist(WorkTaskEvent(
                taskID: taskID, action: "discarded", status: .discarded,
                errorCode: "", approvalID: approvalID, receiptID: receiptID
            ))
            return .success(updated)
        } catch {
            return .failure(.worktreeFailed(describe(error)))
        }
    }

    /// 归档：只从队列隐藏，worktree 保留（`merged / discarded / failed / paused / interrupted`）。
    public func archive(taskID: String) async -> Result<WorkTask, WorkBoardError> {
        guard let task = tasks[taskID] else { return .failure(.notFound("找不到任务：\(taskID)")) }
        switch task.status {
        case .merged, .discarded, .failed, .paused, .interrupted:
            break
        default:
            return .failure(.stateConflict("任务状态是「\(task.status.displayName)」，不能归档"))
        }
        do {
            let updated = try await persist(WorkTaskEvent(
                taskID: taskID, action: "archived", status: .archived
            ))
            return .success(updated)
        } catch {
            return .failure(.worktreeFailed(describe(error)))
        }
    }

    // MARK: - 调度（FIFO / 并发）

    private func drain() async {
        if draining {
            drainAgain = true
            return
        }
        draining = true
        defer { draining = false }
        repeat {
            drainAgain = false
            while !quitCancelling, runningTasks.count < currentConfig().concurrency, !queue.isEmpty {
                let id = queue.removeFirst()
                guard let task = tasks[id] else { continue }
                switch task.status {
                case .queued:
                    guard let started = try? await persist(WorkTaskEvent(
                        taskID: id, action: "started", status: .running, errorCode: ""
                    )) else { continue }
                    await launch(
                        taskID: id,
                        prompt: WorkPrompt.taskPrompt(title: started.title, prompt: started.prompt)
                    )
                case .running:
                    let prompt = pendingPrompts.removeValue(forKey: id)
                        ?? HandoffPrompt.build(
                            prompt: task.prompt,
                            diffStat: HandoffPrompt.emptyChangesText,
                            lastResult: task.lastResult ?? ""
                        )
                    await launch(taskID: id, prompt: prompt)
                default:
                    continue
                }
            }
        } while drainAgain && !quitCancelling
    }

    private func launch(taskID: String, prompt: String) async {
        guard let task = tasks[taskID] else { return }
        let worktree = URL(fileURLWithPath: task.worktree, isDirectory: true)
        guard !task.worktree.isEmpty, FileManager.default.fileExists(atPath: worktree.path) else {
            await failBeforeStart(taskID: taskID, code: "worktree_failed", reason: "worktree 不存在：\(task.worktree)")
            return
        }
        let manager = manager(for: task)
        let gitCommonDir: URL
        do {
            gitCommonDir = try await retryGit { try manager.gitCommonDir() }
        } catch {
            await failBeforeStart(
                taskID: taskID, code: "worktree_failed",
                reason: "读取 git 公共目录失败：\(describe(error))"
            )
            return
        }
        let config = currentConfig()
        let taskTmp = WorktreeManager.taskTmpPath(
            workbenchTmpRoot: AppPaths.workbenchTmpDirectory(root: root), taskID: taskID
        )
        let profileURL = AppPaths.workbenchSandboxDirectory(root: root).appending(path: "\(taskID).sb")
        var runModel = task.model
        var thinking = pendingThinking.removeValue(forKey: taskID) ?? resolvedThinking(modelID: task.model)
        // P10.1 预算闸（后台 / 非常驻）：超限先降便宜 Flash 档；已是 Flash 低档则本次跳过（任务记失败，明天可续）
        let usageConfig = UsageConfig.load(projector: projector)
        let currentRoute = WorkerModelCatalog.option(forID: runModel).map {
            ModelRoute(model: $0.requestID, thinking: thinking)
        }
        let budgetAction = UsageBudget.action(
            scene: .background,
            todayTokens: await usageMeter.todayTokens(),
            budget: usageConfig.effectiveBudget,
            current: currentRoute
        )
        switch budgetAction {
        case .allow:
            break
        case .degrade(let cheaper):
            if let cheaperID = WorkerModelCatalog.id(forRequestID: cheaper.model) {
                runModel = cheaperID
                thinking = cheaper.thinking
                try? await UsageDegradeMarker.markIfNeeded(
                    writer: writer, projector: projector, now: clock.now()
                )
            }
        case .skip:
            try? await UsageDegradeMarker.markIfNeeded(
                writer: writer, projector: projector, now: clock.now()
            )
            await failBeforeStart(
                taskID: taskID, code: "budget_exceeded",
                reason: "今天用量已到预算，工作台后台任务先暂停（明天再试）"
            )
            return
        }
        let spec = WorkerRunSpec(
            taskID: taskID,
            worktree: worktree,
            taskTmp: taskTmp,
            prompt: prompt,
            model: runModel,
            thinking: thinking,
            maxSteps: config.maxSteps,
            timeout: config.timeoutSeconds,
            tokenLimit: WorkConfig.tokenLimit,
            sandboxProfileURL: profileURL,
            mainGitDir: gitCommonDir,
            home: home,
            role: task.role.isEmpty ? WorkPrompt.generalRole : task.role
        )
        startedAt[taskID] = clock.now()
        runningCounter.increment()
        let backend = self.backend
        let runner = Task { [weak self] in
            let outcome = await backend.run(spec) { _ in }
            await self?.finishWorker(taskID: taskID, outcome: outcome)
        }
        runningTasks[taskID] = runner
    }

    private func failBeforeStart(taskID: String, code: String, reason: String) async {
        _ = try? await persist(WorkTaskEvent(
            taskID: taskID, action: "failed", status: .failed,
            durationSeconds: 0, filesChanged: 0, errorCode: code, lastResult: reason
        ))
        await notifyWake(taskID: taskID, kind: "failed")
    }

    private func finishWorker(taskID: String, outcome: WorkerOutcome) async {
        runningTasks.removeValue(forKey: taskID)
        runningCounter.decrement()
        let started = startedAt.removeValue(forKey: taskID) ?? clock.now()
        let duration = max(0, Int(clock.now().timeIntervalSince(started)))
        let wasStopped = cancelRequested.remove(taskID) != nil
        let wasQuit = quitCancelling
        guard let task = tasks[taskID] ?? (try? projector.workTask(id: taskID)) else {
            await drain()
            return
        }
        let manager = manager(for: task)
        let worktree = URL(fileURLWithPath: task.worktree, isDirectory: true)
        var final = outcome
        if wasQuit || wasStopped || Task.isCancelled { final = .cancelled }

        switch final {
        case .finished(let note):
            if FileManager.default.fileExists(atPath: worktree.path) {
                _ = try? await retryGit { try manager.commitPendingChanges(taskID: taskID) }
            }
            let summary = try? await retryGit {
                try manager.diffSummary(worktree: worktree, baseline: task.baseline)
            }
            let filesChanged = summary?.filesChanged ?? 0
            _ = try? await persist(WorkTaskEvent(
                taskID: taskID, action: "finished", status: .needsReview,
                durationSeconds: duration, filesChanged: filesChanged,
                errorCode: "", lastResult: note ?? ""
            ))
            if filesChanged > 0 {
                await notifyWake(taskID: taskID, kind: "needs_review")
            }
        case .cancelled:
            if wasQuit || quitCancelling {
                _ = try? await persist(WorkTaskEvent(
                    taskID: taskID, action: "interrupted", status: .interrupted,
                    durationSeconds: duration, errorCode: "", lastResult: "上次被中断"
                ))
                await notifyWake(taskID: taskID, kind: "interrupted")
            } else {
                _ = try? await persist(WorkTaskEvent(
                    taskID: taskID, action: "stopped", status: .paused,
                    durationSeconds: duration, errorCode: "", lastResult: "被停止"
                ))
            }
        case .failed(let code, let reason):
            let summary = try? await retryGit {
                try manager.diffSummary(worktree: worktree, baseline: task.baseline)
            }
            let filesChanged = summary?.filesChanged ?? 0
            _ = try? await persist(WorkTaskEvent(
                taskID: taskID, action: "failed", status: .failed,
                durationSeconds: duration, filesChanged: filesChanged,
                errorCode: code, lastResult: reason
            ))
            await notifyWake(taskID: taskID, kind: "failed")
        }
        await drain()
    }

    // MARK: - 内部

    private func markMergeConflict(taskID: String, files: [String]) async throws {
        _ = try await persist(WorkTaskEvent(
            taskID: taskID, action: "needs_review", status: .needsReview,
            errorCode: "merge_conflict",
            lastResult: "合并冲突：\(files.joined(separator: ", "))"
        ))
    }

    private func mergeConflictStateMessage(_ task: WorkTask) -> String {
        switch task.status {
        case .paused: return "任务已暂停，先继续跑完再合并"
        case .failed, .interrupted: return "任务状态是「\(task.status.displayName)」，先继续跑完再合并"
        case .running, .queued: return "任务还在「\(task.status.displayName)」，等跑完再合并"
        case .merged: return "任务已合并"
        case .discarded, .archived: return "任务已结束（\(task.status.displayName)），不能合并"
        case .needsReview: return "任务状态不对，不能合并"
        }
    }

    private func manager(for task: WorkTask) -> WorktreeManager {
        WorktreeManager(
            repo: URL(fileURLWithPath: task.repo, isDirectory: true),
            worktreesRoot: AppPaths.worktreesRoot(root: root)
        )
    }

    private func sortedTasks() -> [WorkTask] {
        tasks.values.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.taskID < rhs.taskID
        }
    }

    private func makeTaskID(manager: WorktreeManager) -> String {
        for _ in 0..<64 {
            let id = "wt_" + String(format: "%04x", UInt16.random(in: UInt16.min...UInt16.max))
            if tasks[id] == nil,
               !FileManager.default.fileExists(atPath: manager.worktreePath(taskID: id).path) {
                return id
            }
        }
        return "wt_" + String(format: "%04x", UInt16.random(in: UInt16.min...UInt16.max))
    }

    private func resolvedThinking(modelID: String) -> ThinkingLevel {
        let routes = ModelRoutes.load(projector: projector)
        let selection = WorkerModelCatalog.defaultSelection(from: routes)
        if modelID == selection.modelID { return selection.thinking }
        return WorkerModelCatalog.option(forID: modelID)?.thinking ?? .low
    }

    @discardableResult
    private func persist(_ event: WorkTaskEvent) async throws -> WorkTask {
        let ledgerEvent = try await store.appendTask(event)
        try projector.apply(ledgerEvent)
        let task = (try? projector.workTask(id: event.taskID))
            ?? tasks[event.taskID]
            ?? WorkTask(taskID: event.taskID)
        tasks[task.taskID] = task
        onChange?()
        return task
    }

    private func notifyWake(taskID: String, kind: String) async {
        await wake?.enqueueWorkerEvent(taskID: taskID, kind: kind)
    }

    /// git 短暂锁冲突（同仓库并发）自动重试：最多 3 次尝试。
    private func retryGit<T>(_ body: () throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try body()
            } catch {
                attempt += 1
                guard attempt < 3, WorktreeManager.isGitLockConflict(error) else { throw error }
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    private func describe(_ error: Error) -> String {
        if let error = error as? WorktreeError { return error.description }
        return String(describing: error)
    }
}

extension WakeScheduler: WorkerEventNotifying {}
