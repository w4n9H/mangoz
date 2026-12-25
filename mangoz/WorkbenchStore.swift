import SwiftUI
import Combine
import MangoZCore

/// P8.3 工作台窗口状态桥（ObservableObject）：把 `AppModel.workTasks` / 模型 / 配置桥到窗口；
/// 窗口动作（选任务、切页签、现算 diff、返工评论、合并 / 丢弃直接执行、新建、恢复横幅）转给 AppModel / TaskBoard。
/// 只展示 §9.5 里确定拿得到的信息（账本状态、本地 git、worker 结果、沙箱探测）；无花费 / 日志 / 活动流 / 测试结果。
@MainActor
final class WorkbenchStore: ObservableObject {
    enum Filter: String, CaseIterable, Identifiable {
        case all, active, review, ended

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return "全部"
            case .active: return "进行中"
            case .review: return "待确认"
            case .ended: return "已结束"
            }
        }

        func matches(_ task: WorkTask) -> Bool {
            switch self {
            case .all:
                return true
            case .active:
                return task.status == .running || task.status == .queued
                    || task.status == .paused || task.status == .interrupted
            case .review:
                return task.status == .needsReview
            case .ended:
                return task.status == .merged || task.status == .discarded
                    || task.status == .archived || task.status == .failed
            }
        }
    }

    enum Tab: String {
        case overview, diff
    }

    struct CommentAnchor: Equatable {
        let path: String
        let line: String
    }

    struct LineComment: Identifiable, Equatable {
        let id = UUID()
        let path: String
        let line: String
        let note: String
    }

    let model: AppModel

    @Published private(set) var tasks: [WorkTask] = []
    @Published var selectedTaskID: String?
    @Published var tab: Tab = .overview
    @Published var filter: Filter = .all

    /// 选中任务相对基线的 diff（概览的文件列表 / diff 页签共用；运行中也能看）。
    @Published private(set) var diff: DiffSummary?
    @Published private(set) var diffError: String?
    @Published private(set) var diffLoading = false

    /// 底部「返工 / 继续」的补充要求 + diff 行内评论。
    @Published var steerText = ""
    @Published var comments: [LineComment] = []
    @Published var commentAnchor: CommentAnchor?
    @Published var commentDraft = ""

    @Published private(set) var busy = false
    @Published var toast: String?

    /// 丢弃确认（工作台内一步确认，不再去对话里等审批卡）：记着要丢弃的 taskID / 恢复横幅是否已点第一次。
    @Published var discardConfirmTaskID: String?
    @Published var discardAllArmed = false

    // 新建任务弹窗
    @Published var showNewTask = false
    @Published var newTitle = ""
    @Published var newPrompt = ""
    @Published var newRepoPath = ""
    @Published var newModelID = ""
    @Published var newTaskError: String?
    @Published private(set) var creating = false

    @Published private(set) var sandbox: WorkTools.SandboxReport?
    @Published private(set) var models: [WorkerModelOption] = []
    @Published private(set) var config: WorkConfig = .defaults
    @Published private(set) var recoveryCount = 0

    private var cancellables = Set<AnyCancellable>()
    private var toastTask: Task<Void, Never>?
    private var diffTask: Task<Void, Never>?
    private var diffGeneration = 0
    private var lastDiffTaskID: String?
    private var lastDiffUpdatedAt: String?

    init(model: AppModel) {
        self.model = model
        tasks = model.workTasks
        models = model.workModels
        config = model.workConfig
        recoveryCount = model.workRecoveryCount
        model.$workTasks.sink { [weak self] next in
            DispatchQueue.main.async { [weak self] in self?.applyTasks(next) }
        }.store(in: &cancellables)
        model.$workModels.sink { [weak self] next in
            DispatchQueue.main.async { [weak self] in self?.models = next }
        }.store(in: &cancellables)
        model.$workConfig.sink { [weak self] next in
            DispatchQueue.main.async { [weak self] in self?.config = next }
        }.store(in: &cancellables)
        model.$workRecoveryCount.sink { [weak self] next in
            DispatchQueue.main.async { [weak self] in self?.recoveryCount = next }
        }.store(in: &cancellables)
        applyTasks(tasks)
    }

    // MARK: - 派生

    var selectedTask: WorkTask? {
        guard let id = selectedTaskID else { return nil }
        return tasks.first { $0.taskID == id }
    }

    var filteredTasks: [WorkTask] {
        tasks.filter { filter.matches($0) }
    }

    var repoOptions: [String] {
        model.workspaceRoots.map(\.path)
    }

    var selectedCanContinue: Bool {
        guard let status = selectedTask?.status else { return false }
        switch status {
        case .paused, .failed, .interrupted, .needsReview: return true
        default: return false
        }
    }

    var selectedCanDiscard: Bool {
        guard let status = selectedTask?.status else { return false }
        return Self.canDiscard(status)
    }

    var selectedCanArchive: Bool {
        guard let status = selectedTask?.status else { return false }
        switch status {
        case .merged, .discarded, .failed, .paused, .interrupted: return true
        default: return false
        }
    }

    static func canDiscard(_ status: WorkTaskStatus) -> Bool {
        switch status {
        case .queued, .needsReview, .paused, .failed, .interrupted: return true
        default: return false
        }
    }

    /// 等待用户确认的返工指令（补充要求 + 行内评论）。
    var composedInstruction: String {
        var parts: [String] = []
        let steer = steerText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !steer.isEmpty { parts.append(steer) }
        if !comments.isEmpty {
            var lines = ["对当前 diff 的评论："]
            for comment in comments {
                let excerpt = comment.line.count > 80
                    ? String(comment.line.prefix(80)) + "…"
                    : comment.line
                lines.append("- `\(comment.path)`「\(excerpt)」：\(comment.note)")
            }
            parts.append(lines.joined(separator: "\n"))
        }
        let text = parts.joined(separator: "\n\n")
        return text.count > 4_000 ? String(text.prefix(4_000)) : text
    }

    // MARK: - 任务变化

    private func applyTasks(_ next: [WorkTask]) {
        let ordered = Self.newestFirst(next)
        tasks = ordered
        if let id = selectedTaskID, ordered.contains(where: { $0.taskID == id }) {
            syncSelectedTask()
        } else {
            selectedTaskID = ordered.first(where: { $0.status == .needsReview })?.taskID
                ?? ordered.first?.taskID
            resetSelectionTransient()
            loadDiffIfNeeded(force: true)
        }
    }

    /// 队列顺序：最新创建的在最上面（同刻按 task_id 倒序，保证稳定）。
    private static func newestFirst(_ tasks: [WorkTask]) -> [WorkTask] {
        tasks.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.taskID > rhs.taskID
        }
    }

    private func syncSelectedTask() {
        guard let task = selectedTask else { return }
        if let id = discardConfirmTaskID, id != task.taskID || !Self.canDiscard(task.status) {
            discardConfirmTaskID = nil
        }
        if lastDiffTaskID != task.taskID || lastDiffUpdatedAt != task.updatedAt {
            loadDiffIfNeeded(force: true)
        }
    }

    private func resetSelectionTransient() {
        diff = nil
        diffError = nil
        diffLoading = false
        discardConfirmTaskID = nil
        steerText = ""
        comments = []
        commentAnchor = nil
        commentDraft = ""
        lastDiffTaskID = nil
        lastDiffUpdatedAt = nil
    }

    // MARK: - 选择 / 页签

    func select(_ id: String, tab: Tab? = nil) {
        guard tasks.contains(where: { $0.taskID == id }) else { return }
        if selectedTaskID != id {
            selectedTaskID = id
            resetSelectionTransient()
        }
        if let tab { self.tab = tab }
        loadDiffIfNeeded(force: true)
    }

    func setTab(_ next: Tab) {
        guard tab != next else { return }
        tab = next
        if next == .diff, let task = selectedTask,
           lastDiffTaskID != task.taskID || lastDiffUpdatedAt != task.updatedAt {
            loadDiffIfNeeded(force: true)
        }
    }

    // MARK: - Diff（本地 git 现算）

    func loadDiffIfNeeded(force: Bool = false) {
        guard let task = selectedTask else {
            diff = nil
            diffError = nil
            diffLoading = false
            return
        }
        let id = task.taskID
        if !force, lastDiffTaskID == id, lastDiffUpdatedAt == task.updatedAt { return }
        guard !task.worktree.isEmpty else {
            diff = nil
            diffError = "这个任务没有 worktree 路径"
            diffLoading = false
            return
        }
        lastDiffTaskID = id
        lastDiffUpdatedAt = task.updatedAt
        diffGeneration += 1
        let generation = diffGeneration
        diffTask?.cancel()
        diffLoading = true
        diffTask = Task { [weak self] in
            guard let self else { return }
            let result = await self.model.workDiffSummary(taskID: id)
            guard !Task.isCancelled, self.diffGeneration == generation else { return }
            self.diffLoading = false
            switch result {
            case .success(let summary):
                self.diff = summary
                self.diffError = nil
            case .failure(let error):
                self.diff = nil
                self.diffError = error.description
            }
        }
    }

    // MARK: - 合并 / 丢弃（工作台内直接执行，不弹审批卡）

    /// 合并当前待确认任务：dry-run 判冲突 → `--no-ff` 合并到当前分支（不 push；worktree 与分支保留）。
    /// 人在工作台亲自点的动作，git 有提交、账本有 `merged` 事件，不再绕去对话里批审批卡。
    func mergeSelected() {
        guard let task = selectedTask, task.status == .needsReview, !busy else { return }
        busy = true
        discardConfirmTaskID = nil
        Task { [weak self] in
            guard let self else { return }
            let result = await self.model.workMerge(taskID: task.taskID)
            self.busy = false
            switch result {
            case .success(let commit):
                self.showToast("已合并 \(task.taskID)：\(String(commit.prefix(8)))（--no-ff，未 push；worktree 保留）")
            case .failure(let error):
                self.showToast("没能合并：\(error.description)")
            }
            self.loadDiffIfNeeded(force: true)
        }
    }

    /// 「合并全部」：把所有待确认任务按创建顺序逐条合并；冲突 / 失败的单条留在待确认。
    func mergeAllReviewable() {
        guard !busy else { return }
        guard tasks.contains(where: { $0.status == .needsReview }) else { return }
        busy = true
        Task { [weak self] in
            guard let self else { return }
            let result = await self.model.workMergeAllReviewable()
            self.busy = false
            switch result {
            case .success(let outcome):
                self.showToast(Self.batchMergeSummary(outcome))
            case .failure(let error):
                self.showToast("没能合并：\(error.description)")
            }
            self.loadDiffIfNeeded(force: true)
        }
    }

    private static func batchMergeSummary(_ outcome: TaskBoard.BatchMergeOutcome) -> String {
        var parts: [String] = []
        if !outcome.merged.isEmpty { parts.append("已合并 \(outcome.merged.count) 条") }
        if !outcome.conflicts.isEmpty { parts.append("\(outcome.conflicts.count) 条有冲突未动") }
        if !outcome.failed.isEmpty { parts.append("\(outcome.failed.count) 条失败") }
        return parts.isEmpty ? "没有可合并的任务" : parts.joined(separator: " · ") + "（--no-ff，未 push）"
    }

    // MARK: - 动作

    func stopSelected() {
        guard let task = selectedTask, task.status == .running, !busy else { return }
        busy = true
        Task { [weak self] in
            guard let self else { return }
            let result = await self.model.workStop(taskID: task.taskID)
            self.busy = false
            switch result {
            case .success:
                self.showToast("已停止 \(task.taskID)（worktree 与改动保留）")
            case .failure(let error):
                self.showToast("没能停止：\(error.description)")
            }
            self.loadDiffIfNeeded(force: true)
        }
    }

    func continueSelected() {
        guard let task = selectedTask, !busy, selectedCanContinue else { return }
        let instruction = composedInstruction
        let wasReview = task.status == .needsReview
        busy = true
        Task { [weak self] in
            guard let self else { return }
            let result = await self.model.workContinue(
                taskID: task.taskID, instruction: instruction.isEmpty ? nil : instruction
            )
            self.busy = false
            switch result {
            case .success:
                self.steerText = ""
                self.comments = []
                self.commentAnchor = nil
                self.commentDraft = ""
                self.tab = .overview
                self.showToast(wasReview
                    ? "已返工：新会话已附任务单与当前 diff 摘要"
                    : "已继续：新会话已附任务单与当前 diff 摘要")
                self.loadDiffIfNeeded(force: true)
            case .failure(let error):
                self.showToast("没能继续：\(error.description)")
            }
        }
    }

    /// 丢弃第一次点击：展开工作台内确认条（再点「确认丢弃」才删 worktree 与分支）。
    func beginDiscardConfirm() {
        guard let task = selectedTask, !busy else { return }
        guard Self.canDiscard(task.status) else {
            showToast("任务状态是「\(task.status.displayName)」，不能丢弃")
            return
        }
        discardConfirmTaskID = task.taskID
    }

    func cancelDiscardConfirm() {
        discardConfirmTaskID = nil
    }

    /// 丢弃确认：直接删 worktree 与分支并写账本 `discarded`（任务记录保留）。
    func confirmDiscard() {
        guard let id = discardConfirmTaskID, !busy,
              let task = tasks.first(where: { $0.taskID == id }),
              Self.canDiscard(task.status) else { return }
        busy = true
        discardConfirmTaskID = nil
        Task { [weak self] in
            guard let self else { return }
            let result = await self.model.workDiscard(taskID: id)
            self.busy = false
            switch result {
            case .success:
                self.showToast("已丢弃 \(id)（worktree 与分支已删除，任务记录保留）")
            case .failure(let error):
                self.showToast("没能丢弃：\(error.description)")
            }
            self.loadDiffIfNeeded(force: true)
        }
    }

    func archiveSelected() {
        guard let task = selectedTask, !busy, selectedCanArchive else { return }
        busy = true
        Task { [weak self] in
            guard let self else { return }
            let result = await self.model.workArchive(taskID: task.taskID)
            self.busy = false
            switch result {
            case .success:
                self.showToast("已归档 \(task.taskID)（worktree 保留）")
            case .failure(let error):
                self.showToast("没能归档：\(error.description)")
            }
        }
    }

    // MARK: - Diff 行内评论

    func beginComment(path: String, line: String) {
        commentAnchor = CommentAnchor(path: path, line: line)
        commentDraft = ""
    }

    func cancelComment() {
        commentAnchor = nil
        commentDraft = ""
    }

    func addComment() {
        guard let anchor = commentAnchor else { return }
        let note = commentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return }
        comments.append(LineComment(path: anchor.path, line: anchor.line, note: note))
        commentAnchor = nil
        commentDraft = ""
    }

    func removeComment(_ id: UUID) {
        comments.removeAll { $0.id == id }
    }

    // MARK: - 重启恢复横幅

    func resumeAll() {
        guard !busy else { return }
        busy = true
        Task { [weak self] in
            guard let self else { return }
            let count = await self.model.workResumeAll()
            self.busy = false
            self.showToast("已全部接上：\(count) 个任务继续")
            if let first = self.tasks.first(where: { $0.status == .running || $0.status == .queued }) {
                self.select(first.taskID)
            }
        }
    }

    func handleOneByOne() {
        discardAllArmed = false
        let first = tasks.first(where: { $0.status == .interrupted || $0.status == .queued })
        model.clearWorkRecovery()
        if let first {
            select(first.taskID, tab: .overview)
        }
    }

    /// 恢复横幅「全部丢弃」：第一次点先变成「确认全部丢弃」，再点才直接丢弃 interrupted / queued
    /// （工作台内确认，不再去对话里逐张批审批卡）。
    func requestDiscardAll() {
        guard !busy else { return }
        if !discardAllArmed {
            discardAllArmed = true
            showToast("再点一次「确认全部丢弃」：会删除 worktree 与分支")
            return
        }
        discardAllArmed = false
        let targets = tasks.filter { $0.status == .interrupted || $0.status == .queued }
        guard !targets.isEmpty else {
            model.clearWorkRecovery()
            return
        }
        busy = true
        Task { [weak self] in
            guard let self else { return }
            var discarded = 0
            for task in targets {
                if case .success = await self.model.workDiscard(taskID: task.taskID) {
                    discarded += 1
                }
            }
            self.busy = false
            self.model.clearWorkRecovery()
            self.showToast(discarded > 0
                ? "已丢弃 \(discarded) 个未完成任务（worktree 与分支已删除）"
                : "没能丢弃未完成任务")
        }
    }

    // MARK: - 元数据 / 新建任务

    func refreshMeta() {
        Task { [weak self] in
            guard let self else { return }
            await self.model.refreshWorkMeta()
            self.sandbox = await self.model.workSandboxReport()
        }
    }

    func openNewTask() {
        newTitle = ""
        newPrompt = ""
        newTaskError = nil
        let repos = repoOptions
        if newRepoPath.isEmpty || !repos.contains(newRepoPath) {
            newRepoPath = repos.first ?? ""
        }
        if newModelID.isEmpty || !models.contains(where: { $0.id == newModelID }) {
            let preferred = WorkerModelCatalog.defaultSelection(from: model.routes).modelID
            if models.contains(where: { $0.id == preferred }) {
                newModelID = preferred
            } else {
                newModelID = models.first?.id ?? preferred
            }
        }
        refreshMeta()
        showNewTask = true
    }

    func closeNewTask() {
        showNewTask = false
        newTaskError = nil
    }

    func createTask() {
        guard !creating else { return }
        let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = newPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            newTaskError = "任务标题不能为空"
            return
        }
        guard !prompt.isEmpty else {
            newTaskError = "任务目标不能为空"
            return
        }
        guard !newRepoPath.isEmpty else {
            newTaskError = "先在设置 → 工作区授权根里添加一个 git 仓库"
            return
        }
        guard !newModelID.isEmpty else {
            newTaskError = "还没有可用的 worker 模型（先在设置 → 模型与思考 → 工作台配置）"
            return
        }
        creating = true
        newTaskError = nil
        let repo = URL(fileURLWithPath: newRepoPath, isDirectory: true)
        let modelID = newModelID
        Task { [weak self] in
            guard let self else { return }
            let result = await self.model.workDelegate(
                title: title, prompt: prompt, repo: repo, modelID: modelID
            )
            self.creating = false
            switch result {
            case .success(let task):
                self.showNewTask = false
                self.filter = .all
                self.selectedTaskID = task.taskID
                self.resetSelectionTransient()
                self.loadDiffIfNeeded(force: true)
                self.showToast("已创建 \(task.taskID) · \(WorkTools.modelLabel(task.model)) 在 worktree 里开始跑了")
            case .failure(let error):
                self.newTaskError = error.description
            }
        }
    }

    // MARK: - Toast

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        let value = text
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled else { return }
            if self?.toast == value { self?.toast = nil }
        }
    }
}
