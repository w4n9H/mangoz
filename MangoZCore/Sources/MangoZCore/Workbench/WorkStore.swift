import Foundation

/// P8 工作台任务状态（`meta.work.tasks[tid].status`）。
public enum WorkTaskStatus: String, Codable, CaseIterable, Equatable, Sendable {
    case queued
    case running
    case needsReview = "needs_review"
    case failed
    case paused
    case interrupted
    case merged
    case discarded
    case archived

    /// 终态（合并 / 丢弃 / 归档）：`meta.work` 只保留最近 50 条终态任务。
    public var isTerminal: Bool {
        switch self {
        case .merged, .discarded, .archived: return true
        default: return false
        }
    }

    public var displayName: String {
        switch self {
        case .queued: return "排队中"
        case .running: return "运行中"
        case .needsReview: return "待你确认"
        case .failed: return "失败"
        case .paused: return "已暂停"
        case .interrupted: return "已中断"
        case .merged: return "已合并"
        case .discarded: return "已丢弃"
        case .archived: return "已归档"
        }
    }
}

/// 工作台全局配置（`meta.work.config`；v3.1：默认模型走 `meta.models.worker`，这里只留三个数字）。
public struct WorkConfig: Equatable, Sendable {
    public var concurrency: Int
    public var timeoutMin: Int
    public var maxSteps: Int

    public static let defaultConcurrency = 3
    public static let defaultTimeoutMin = 90
    public static let defaultMaxSteps = 60
    public static let minConcurrency = 1
    public static let maxConcurrency = 5
    /// 单任务 token 上限（安全阀，prompt + completion 累计；不可在 UI 改）。
    /// 2026-12-25 由 40 万调到 50 万：与 maxSteps=60 配套，仍靠派活拆细 + 75% 预算提醒兜底。
    public static let tokenLimit = 500_000

    public static let defaults = WorkConfig(
        concurrency: defaultConcurrency,
        timeoutMin: defaultTimeoutMin,
        maxSteps: defaultMaxSteps
    )

    public init(concurrency: Int = defaultConcurrency, timeoutMin: Int = defaultTimeoutMin, maxSteps: Int = defaultMaxSteps) {
        self.concurrency = min(max(concurrency, Self.minConcurrency), Self.maxConcurrency)
        self.timeoutMin = min(max(timeoutMin, 1), 1_440)
        self.maxSteps = min(max(maxSteps, 1), 1_000)
    }

    /// 宽松读：缺字段 / 坏值用默认，越界夹到范围内。
    public init(json: JSONValue) {
        let concurrency = json.optionalInt("concurrency") ?? Self.defaultConcurrency
        let timeoutMin = json.optionalInt("timeout_min") ?? Self.defaultTimeoutMin
        let maxSteps = json.optionalInt("max_steps") ?? Self.defaultMaxSteps
        self.init(concurrency: concurrency, timeoutMin: timeoutMin, maxSteps: maxSteps)
    }

    public var json: JSONValue {
        .object([
            "concurrency": .int(Int64(concurrency)),
            "timeout_min": .int(Int64(timeoutMin)),
            "max_steps": .int(Int64(maxSteps)),
        ])
    }

    public var timeoutSeconds: TimeInterval { TimeInterval(timeoutMin * 60) }

    /// 确定性 JSON 文本（键序固定）。
    public var canonicalText: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(json),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}

/// 一条工作台任务的读模型（`meta.work.tasks[tid]`）。
public struct WorkTask: Equatable, Sendable {
    public var taskID: String
    public var title: String
    public var prompt: String
    /// 每次返工 / 继续时用户新增的原文（按时间顺序；对应账本事件里的 `instruction`）。
    public var instructions: [String]
    /// 预留角色（P8.1 恒 `general`；P8.4+ 才可能有内置角色）。
    public var role: String
    /// 模型稳定 id（`deepseek-flash` / `minimax-m3.1-flash` / `minimax-m4`）。
    public var model: String
    /// 仓库绝对路径。
    public var repo: String
    public var branch: String
    public var worktree: String
    public var baseline: String
    public var status: WorkTaskStatus
    public var durationSeconds: Int
    public var filesChanged: Int
    public var errorCode: String?
    public var lastResult: String?
    public var lastAction: String?
    public var mergeCommit: String?
    /// 创建任务时是否装上 `mangoz-push-guard` pre-push hook（P8 §6）。
    public var pushGuard: Bool?
    public var createdAt: String
    public var updatedAt: String

    public init(
        taskID: String,
        title: String = "",
        prompt: String = "",
        instructions: [String] = [],
        role: String = "general",
        model: String = "",
        repo: String = "",
        branch: String = "",
        worktree: String = "",
        baseline: String = "",
        status: WorkTaskStatus = .queued,
        durationSeconds: Int = 0,
        filesChanged: Int = 0,
        errorCode: String? = nil,
        lastResult: String? = nil,
        lastAction: String? = nil,
        mergeCommit: String? = nil,
        pushGuard: Bool? = nil,
        createdAt: String = "",
        updatedAt: String = ""
    ) {
        self.taskID = taskID
        self.title = title
        self.prompt = prompt
        self.instructions = instructions
        self.role = role
        self.model = model
        self.repo = repo
        self.branch = branch
        self.worktree = worktree
        self.baseline = baseline
        self.status = status
        self.durationSeconds = durationSeconds
        self.filesChanged = filesChanged
        self.errorCode = errorCode
        self.lastResult = lastResult
        self.lastAction = lastAction
        self.mergeCommit = mergeCommit
        self.pushGuard = pushGuard
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public init(json: JSONValue) {
        taskID = json.string("task_id")
        title = json.string("title")
        prompt = json.string("prompt")
        instructions = (json["instructions"]?.arrayValue ?? []).compactMap(\.stringValue)
        let rawRole = json.string("role")
        role = rawRole.isEmpty ? "general" : rawRole
        model = json.string("model")
        repo = json.string("repo")
        branch = json.string("branch")
        worktree = json.string("worktree")
        baseline = json.string("baseline")
        status = WorkTaskStatus(rawValue: json.string("status")) ?? .queued
        durationSeconds = json.int("duration_s")
        filesChanged = json.int("files_changed")
        errorCode = json.optionalString("error_code")
        lastResult = json.optionalString("last_result")
        lastAction = json.optionalString("last_action")
        mergeCommit = json.optionalString("merge_commit")
        pushGuard = json["push_guard"]?.boolValue
        createdAt = json.string("created_at")
        updatedAt = json.string("updated_at")
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "task_id": .string(taskID),
            "title": .string(title),
            "prompt": .string(prompt),
            "role": .string(role),
            "model": .string(model),
            "repo": .string(repo),
            "branch": .string(branch),
            "worktree": .string(worktree),
            "baseline": .string(baseline),
            "status": .string(status.rawValue),
            "duration_s": .int(Int64(durationSeconds)),
            "files_changed": .int(Int64(filesChanged)),
            "created_at": .string(createdAt),
            "updated_at": .string(updatedAt),
        ]
        if !instructions.isEmpty {
            object["instructions"] = .array(instructions.map { .string($0) })
        }
        if let errorCode { object["error_code"] = .string(errorCode) }
        if let lastResult { object["last_result"] = .string(lastResult) }
        if let lastAction { object["last_action"] = .string(lastAction) }
        if let mergeCommit { object["merge_commit"] = .string(mergeCommit) }
        if let pushGuard { object["push_guard"] = .bool(pushGuard) }
        return .object(object)
    }
}

/// 写账本用的任务事件（`system(op:"work", key:"task", value:…)`）：只带本次变了的字段。
public struct WorkTaskEvent: Equatable, Sendable {
    public var taskID: String
    public var action: String
    public var status: WorkTaskStatus?
    public var title: String?
    public var prompt: String?
    public var instruction: String?
    public var role: String?
    public var model: String?
    public var repo: String?
    public var branch: String?
    public var worktree: String?
    public var baseline: String?
    public var durationSeconds: Int?
    public var filesChanged: Int?
    public var errorCode: String?
    public var lastResult: String?
    public var approvalID: String?
    public var receiptID: String?
    public var mergeCommit: String?
    /// 是否装上 `mangoz-push-guard` pre-push hook（仅创建事件写；P8 §6）。
    public var pushGuard: Bool?

    public init(
        taskID: String,
        action: String,
        status: WorkTaskStatus? = nil,
        title: String? = nil,
        prompt: String? = nil,
        instruction: String? = nil,
        role: String? = nil,
        model: String? = nil,
        repo: String? = nil,
        branch: String? = nil,
        worktree: String? = nil,
        baseline: String? = nil,
        durationSeconds: Int? = nil,
        filesChanged: Int? = nil,
        errorCode: String? = nil,
        lastResult: String? = nil,
        approvalID: String? = nil,
        receiptID: String? = nil,
        mergeCommit: String? = nil,
        pushGuard: Bool? = nil
    ) {
        self.taskID = taskID
        self.action = action
        self.status = status
        self.title = title
        self.prompt = prompt
        self.instruction = instruction
        self.role = role
        self.model = model
        self.repo = repo
        self.branch = branch
        self.worktree = worktree
        self.baseline = baseline
        self.durationSeconds = durationSeconds
        self.filesChanged = filesChanged
        self.errorCode = errorCode
        self.lastResult = lastResult
        self.approvalID = approvalID
        self.receiptID = receiptID
        self.mergeCommit = mergeCommit
        self.pushGuard = pushGuard
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = [
            "task_id": .string(taskID),
            "action": .string(action),
        ]
        if let status { object["status"] = .string(status.rawValue) }
        if let title, !title.isEmpty { object["title"] = .string(title) }
        if let prompt, !prompt.isEmpty { object["prompt"] = .string(prompt) }
        if let instruction, !instruction.isEmpty { object["instruction"] = .string(instruction) }
        if let role, !role.isEmpty { object["role"] = .string(role) }
        if let model, !model.isEmpty { object["model"] = .string(model) }
        if let repo, !repo.isEmpty { object["repo"] = .string(repo) }
        if let branch, !branch.isEmpty { object["branch"] = .string(branch) }
        if let worktree, !worktree.isEmpty { object["worktree"] = .string(worktree) }
        if let baseline, !baseline.isEmpty { object["baseline"] = .string(baseline) }
        if let durationSeconds { object["duration_s"] = .int(Int64(durationSeconds)) }
        if let filesChanged { object["files_changed"] = .int(Int64(filesChanged)) }
        if let errorCode { object["error_code"] = .string(errorCode) }
        if let lastResult, !lastResult.isEmpty { object["last_result"] = .string(lastResult) }
        if let approvalID, !approvalID.isEmpty { object["approval_id"] = .string(approvalID) }
        if let receiptID, !receiptID.isEmpty { object["rcpt_id"] = .string(receiptID) }
        if let mergeCommit, !mergeCommit.isEmpty { object["merge_commit"] = .string(mergeCommit) }
        if let pushGuard { object["push_guard"] = .bool(pushGuard) }
        return .object(object)
    }
}

/// 工作台读模型（整份 `meta.work` 折出来的状态）。
public struct WorkState: Equatable, Sendable {
    public var tasks: [String: WorkTask]
    public var config: WorkConfig
    public var seen: [String]

    public static let empty = WorkState(tasks: [:], config: .defaults, seen: [])

    public init(tasks: [String: WorkTask] = [:], config: WorkConfig = .defaults, seen: [String] = []) {
        self.tasks = tasks
        self.config = config
        self.seen = seen
    }

    /// 按创建时间升序、同刻按 task_id（队列 / 列表展示用）。
    public var sortedTasks: [WorkTask] {
        tasks.values.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.taskID < rhs.taskID
        }
    }

    public func task(id: String) -> WorkTask? { tasks[id] }

    public static func decode(canonicalJSON: String) -> WorkState? {
        guard let data = canonicalJSON.data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        return WorkMetaFold(json: json).state
    }
}

/// `meta.work` 的折叠器（`tasks` / `config` / `seen`）：`Projector` 用它增量折账本里的 `system(op:"work")` 事件。
///
/// 规则（P8 §4）：
/// - `task`：按 `task_id` 合并字段；`instruction` 追加进 `instructions`；活跃任务全量，终态（merged / discarded / archived）只留最近 50 条；
/// - `config`：`concurrency` / `timeout_min` / `max_steps`（坏值忽略）；
/// - `seen`：`keys` 去重追加，只留最近 200。
public struct WorkMetaFold: Equatable, Sendable {
    public static let maxTerminalTasks = 50
    public static let maxSeenKeys = 200

    private static let taskScalarKeys: [String] = [
        "title", "prompt", "model", "repo", "branch", "worktree", "baseline",
        "error_code", "last_result", "approval_id", "rcpt_id", "merge_commit", "role",
        "push_guard",
    ]

    public private(set) var taskObjects: [String: JSONValue]
    public private(set) var configObject: [String: JSONValue]
    public private(set) var seen: [String]

    public init() {
        taskObjects = [:]
        configObject = WorkConfig.defaults.json.objectValue ?? [:]
        seen = []
    }

    public init(tasks: [String: JSONValue], config: JSONValue?, seen: [String]) {
        self.taskObjects = tasks
        var configObject = WorkConfig.defaults.json.objectValue ?? [:]
        if let raw = config?.objectValue {
            for key in ["concurrency", "timeout_min", "max_steps"] {
                if let value = raw[key] { configObject[key] = value }
            }
        }
        self.configObject = configObject
        self.seen = Array(seen.filter { !$0.isEmpty }.suffix(Self.maxSeenKeys))
    }

    /// 从已有 `meta.work` JSON 构造（宽松：非对象 → 空）。
    public init(json: JSONValue?) {
        let tasks = (json?["tasks"]?.objectValue ?? [:]).filter { !$0.key.isEmpty }
        let config = json?["config"]
        let seen = (json?["seen"]?.arrayValue ?? []).compactMap(\.stringValue)
        self.init(tasks: tasks, config: config, seen: seen)
    }

    public mutating func apply(key: String, value: JSONValue, ts: String) {
        switch key {
        case "task": applyTask(value, ts: ts)
        case "config": applyConfig(value)
        case "seen": applySeen(value)
        default: break
        }
    }

    public var meta: JSONValue {
        .object([
            "tasks": .object(taskObjects),
            "config": .object(configObject),
            "seen": .array(seen.map { .string($0) }),
        ])
    }

    public var state: WorkState {
        var tasks: [String: WorkTask] = [:]
        for (id, value) in taskObjects {
            var task = WorkTask(json: value)
            if task.taskID.isEmpty { task.taskID = id }
            guard !task.taskID.isEmpty else { continue }
            tasks[task.taskID] = task
        }
        return WorkState(tasks: tasks, config: WorkConfig(json: .object(configObject)), seen: seen)
    }

    // MARK: - 折

    private mutating func applyTask(_ value: JSONValue, ts: String) {
        guard case .object(let event) = value else { return }
        let taskID = event["task_id"]?.stringValue ?? ""
        guard !taskID.isEmpty else { return }
        var task = taskObjects[taskID]?.objectValue ?? [:]
        let existingCreated = task["created_at"]?.stringValue

        for key in Self.taskScalarKeys {
            guard let field = event[key], field != .null else { continue }
            if case .string(let text) = field, text.isEmpty {
                // P8.2：`error_code: ""` 是显式清除（继续 / 成功合并后清掉上次失败原因）；其余空串忽略
                if key == "error_code" { task.removeValue(forKey: key) }
                continue
            }
            task[key] = field
        }
        if let rawStatus = event["status"]?.stringValue, WorkTaskStatus(rawValue: rawStatus) != nil {
            task["status"] = .string(rawStatus)
        }
        if let action = event["action"]?.stringValue, !action.isEmpty {
            task["last_action"] = .string(action)
        }
        if let duration = event["duration_s"]?.intValue {
            task["duration_s"] = .int(duration)
        }
        if let files = event["files_changed"]?.intValue {
            task["files_changed"] = .int(files)
        }
        if let instruction = event["instruction"]?.stringValue, !instruction.isEmpty {
            var list = task["instructions"]?.arrayValue ?? []
            list.append(.string(instruction))
            task["instructions"] = .array(list)
        }
        task["task_id"] = .string(taskID)
        task["created_at"] = .string(existingCreated ?? ts)
        task["updated_at"] = .string(ts)
        taskObjects[taskID] = .object(task)
        trimTerminalTasks()
    }

    private mutating func trimTerminalTasks() {
        var terminal: [(id: String, updated: String)] = []
        for (id, value) in taskObjects {
            let raw = value.string("status")
            guard let status = WorkTaskStatus(rawValue: raw), status.isTerminal else { continue }
            terminal.append((id, value.string("updated_at")))
        }
        guard terminal.count > Self.maxTerminalTasks else { return }
        terminal.sort { lhs, rhs in
            if lhs.updated != rhs.updated { return lhs.updated < rhs.updated }
            return lhs.id < rhs.id
        }
        let dropCount = terminal.count - Self.maxTerminalTasks
        for item in terminal.prefix(dropCount) {
            taskObjects.removeValue(forKey: item.id)
        }
    }

    private mutating func applyConfig(_ value: JSONValue) {
        guard case .object(let patch) = value else { return }
        if let raw = patch["concurrency"]?.intValue {
            let clamped = min(max(Int(raw), WorkConfig.minConcurrency), WorkConfig.maxConcurrency)
            configObject["concurrency"] = .int(Int64(clamped))
        }
        if let raw = patch["timeout_min"]?.intValue {
            let clamped = min(max(Int(raw), 1), 1_440)
            configObject["timeout_min"] = .int(Int64(clamped))
        }
        if let raw = patch["max_steps"]?.intValue {
            let clamped = min(max(Int(raw), 1), 1_000)
            configObject["max_steps"] = .int(Int64(clamped))
        }
    }

    private mutating func applySeen(_ value: JSONValue) {
        let keys = (value["keys"]?.arrayValue ?? []).compactMap(\.stringValue)
        for key in keys where !key.isEmpty && !seen.contains(key) {
            seen.append(key)
        }
        if seen.count > Self.maxSeenKeys {
            seen = Array(seen.suffix(Self.maxSeenKeys))
        }
    }
}

/// 工作台事件写入口（`system(op:"work")`；schema 仍 v4）。
public actor WorkStore {
    private let writer: LedgerWriter

    public init(writer: LedgerWriter) {
        self.writer = writer
    }

    @discardableResult
    public func appendTask(_ event: WorkTaskEvent, source: EventSource = .system) async throws -> LedgerEvent {
        try await writer.appendWork(key: "task", value: event.json, source: source)
    }

    @discardableResult
    public func appendConfig(_ config: WorkConfig, source: EventSource = .system) async throws -> LedgerEvent {
        try await writer.appendWork(key: "config", value: config.json, source: source)
    }

    @discardableResult
    public func appendSeen(_ keys: [String], source: EventSource = .system) async throws -> LedgerEvent {
        try await writer.appendWork(
            key: "seen",
            value: .object(["keys": .array(keys.map { .string($0) })]),
            source: source
        )
    }
}
