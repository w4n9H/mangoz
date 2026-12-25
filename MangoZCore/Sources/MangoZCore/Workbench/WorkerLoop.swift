import Foundation

/// Worker 运行结果（P8 §5）：正常结束 → `needs_review`；被取消 → `paused` / `interrupted`；失败带 `error_code`。
public enum WorkerOutcome: Equatable, Sendable {
    case finished(note: String?)
    case cancelled
    case failed(code: String, reason: String)
}

/// Worker 进程内事件（只做内部回调 / 手测观测；不落账本、不进 M 上下文）。
public enum WorkerEvent: Equatable, Sendable {
    case step(Int)
    case tool(name: String)
    case finished(note: String?)
}

/// 一次 worker 运行的全部输入（`TaskBoard` / CLI 组装）。
public struct WorkerRunSpec: Equatable, Sendable {
    public var taskID: String
    public var worktree: URL
    public var taskTmp: URL
    /// 任务单（新任务）或交底 prompt（继续 / 返工）。
    public var prompt: String
    /// 模型稳定 id：`deepseek-flash` / `minimax-m3.1-flash` / `minimax-m4`。
    public var model: String
    /// 思考档（nil / 该模型不支持时用模型默认档）。
    public var thinking: ThinkingLevel?
    public var maxSteps: Int
    public var timeout: TimeInterval
    public var tokenLimit: Int
    public var sandboxProfileURL: URL
    /// 主仓库 `.git` 公共目录（shell 沙箱子进程写 `objects` / `refs/heads/mangoz` 用）。
    public var mainGitDir: URL
    public var home: URL
    /// 预留角色（P8.1 恒 `general`）。
    public var role: String

    public init(
        taskID: String,
        worktree: URL,
        taskTmp: URL,
        prompt: String,
        model: String,
        thinking: ThinkingLevel? = nil,
        maxSteps: Int = WorkConfig.defaultMaxSteps,
        timeout: TimeInterval = TimeInterval(WorkConfig.defaultTimeoutMin * 60),
        tokenLimit: Int = WorkConfig.tokenLimit,
        sandboxProfileURL: URL,
        mainGitDir: URL,
        home: URL = URL(fileURLWithPath: NSHomeDirectory()),
        role: String = WorkPrompt.generalRole
    ) {
        self.taskID = taskID
        self.worktree = worktree
        self.taskTmp = taskTmp
        self.prompt = prompt
        self.model = model
        self.thinking = thinking
        self.maxSteps = max(1, maxSteps)
        self.timeout = timeout
        self.tokenLimit = tokenLimit
        self.sandboxProfileURL = sandboxProfileURL
        self.mainGitDir = mainGitDir
        self.home = home
        self.role = role
    }
}

/// 取消令牌：置取消标志 + 取消运行 Task + 给当前 shell 进程组发 SIGTERM（ShellRunner 轮询到后走 TERM→KILL）。
public final class WorkerCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var shellPID: pid_t = 0
    private var runTask: Task<WorkerOutcome, Never>?

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(task: Task<WorkerOutcome, Never>) {
        lock.lock()
        runTask = task
        let already = cancelled
        lock.unlock()
        if already { task.cancel() }
    }

    func setShellPID(_ pid: pid_t) {
        lock.lock()
        shellPID = pid
        let already = cancelled
        lock.unlock()
        if already { Self.signalGroup(pid) }
    }

    func clearShellPID(_ pid: pid_t) {
        lock.lock()
        if shellPID == pid { shellPID = 0 }
        lock.unlock()
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        let pid = shellPID
        let task = runTask
        lock.unlock()
        task?.cancel()
        if pid > 0 { Self.signalGroup(pid) }
    }

    private static func signalGroup(_ pid: pid_t) {
        kill(-pid, SIGTERM)
        kill(pid, SIGTERM)
    }
}

/// Worker 的轻量 agent 循环（P8 §5）：`system + prompt` → 模型 → 工具调用顺序执行并回灌 → 直到最终答复或触顶。
///
/// - 每步调一次模型（走 `ModelClient.stream`；流式 / 重试细节由客户端决定，循环内单步失败最多重试 1 次）；
/// - 步数 / 总时长 / token 每次迭代检查；取消在每个 await 点与 shell 轮询里检查；
/// - 工具结果单条截断，总上下文超阈值时压缩较早的工具结果；跑完只产出 `WorkerOutcome`，内部上下文丢弃。
public struct WorkerLoop: Sendable {
    public static let maxToolResultChars = 8_000
    public static let maxContextToolChars = 24_000
    public static let maxModelRetries = 1
    public static let compactedToolResultChars = 400
    public static let keepRecentToolResults = 2

    public let client: any ModelClient
    public let tools: WorkerTools
    public let modelRequestID: String
    public let thinking: ThinkingLevel?
    public let sampling: JSONValue
    public let role: String
    public let clock: Clock
    public let retryDelay: TimeInterval

    public init(
        client: any ModelClient,
        tools: WorkerTools,
        modelRequestID: String,
        thinking: ThinkingLevel? = nil,
        sampling: JSONValue = MiniMaxClient.defaultSampling,
        role: String = WorkPrompt.generalRole,
        clock: Clock = SystemClock(),
        retryDelay: TimeInterval = 1
    ) {
        self.client = client
        self.tools = tools
        self.modelRequestID = modelRequestID
        self.thinking = thinking
        self.sampling = sampling
        self.role = role
        self.clock = clock
        self.retryDelay = max(0, retryDelay)
    }

    private enum StepError: Error {
        case cancelled
        case model(code: String, reason: String)
    }

    public func run(
        spec: WorkerRunSpec,
        token: WorkerCancelToken = WorkerCancelToken(),
        onEvent: @escaping @Sendable (WorkerEvent) -> Void = { _ in }
    ) async -> WorkerOutcome {
        let startedAt = clock.now()
        var messages: [ChatMessage] = [
            ChatMessage(role: "system", content: WorkPrompt.systemPrompt(role: spec.role, webEnabled: tools.webEnabled)),
            ChatMessage(role: "user", content: spec.prompt),
        ]
        let definitions = tools.definitions()
        var steps = 0
        var totalTokens = 0
        var budgetWarned = false

        while true {
            if token.isCancelled || Task.isCancelled { return .cancelled }
            if clock.now().timeIntervalSince(startedAt) > spec.timeout {
                return .failed(
                    code: "timeout",
                    reason: "超过总超时（\(Int(spec.timeout)) 秒）"
                )
            }
            if steps >= spec.maxSteps {
                return .failed(code: "step_limit", reason: "达到最大步数 \(spec.maxSteps)")
            }
            steps += 1
            onEvent(.step(steps))

            let request = ModelRequest(
                model: modelRequestID,
                messages: messages,
                stream: true,
                thinking: thinking,
                sampling: sampling,
                tools: definitions
            )
            let response: ModelResponse
            do {
                response = try await callModel(request, token: token)
            } catch StepError.cancelled {
                return .cancelled
            } catch StepError.model(let code, let reason) {
                return .failed(code: code, reason: reason)
            } catch {
                if token.isCancelled || Task.isCancelled { return .cancelled }
                return .failed(code: "model_error", reason: error.localizedDescription)
            }

            totalTokens += response.usage.prompt + response.usage.completion
            if token.isCancelled || Task.isCancelled { return .cancelled }
            if totalTokens > spec.tokenLimit {
                return .failed(
                    code: "token_limit",
                    reason: "超过 token 上限 \(spec.tokenLimit)（已用 \(totalTokens)）"
                )
            }

            if response.toolCalls.isEmpty {
                let trimmed = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let note: String? = trimmed.isEmpty ? nil : trimmed
                onEvent(.finished(note: note))
                return .finished(note: note)
            }

            messages.append(ChatMessage(
                role: "assistant", content: response.text, toolCalls: response.toolCalls
            ))
            for call in response.toolCalls {
                if token.isCancelled || Task.isCancelled { return .cancelled }
                onEvent(.tool(name: call.name))
                let arguments: JSONValue?
                let trimmedArgs = call.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedArgs.isEmpty {
                    arguments = .object([:])
                } else if let data = call.arguments.data(using: .utf8),
                          let parsed = try? JSONDecoder().decode(JSONValue.self, from: data) {
                    arguments = parsed
                } else {
                    arguments = nil
                }
                let text: String
                if let arguments {
                    text = await runTool(name: call.name, arguments: arguments, token: token)
                } else {
                    text = "错误：工具参数不是合法 JSON：\(String(call.arguments.prefix(200)))"
                }
                if token.isCancelled || Task.isCancelled { return .cancelled }
                messages.append(ChatMessage(
                    role: "tool", content: truncateToolResult(text), toolCallID: call.id
                ))
                compactToolHistory(&messages)
            }
            // P8.3+：用掉 75% 预算时给模型一次收尾机会（先落盘再收尾，别等 100% 直接失败丢产出）
            if !budgetWarned, totalTokens * 4 >= spec.tokenLimit * 3,
               let index = messages.lastIndex(where: { $0.role == "tool" }) {
                budgetWarned = true
                let note = "\n\n[预算提醒] 已用 \(totalTokens)/\(spec.tokenLimit) tokens（已达 75%）。剩余预算不多：立即停止展开新检索 / 新探查，把已有发现写入目标文件，提交后收尾。"
                messages[index] = ChatMessage(
                    role: "tool", content: messages[index].content + note,
                    toolCallID: messages[index].toolCallID
                )
            }
        }
    }

    // MARK: - 模型调用（失败重试 1 次）

    private func callModel(_ request: ModelRequest, token: WorkerCancelToken) async throws -> ModelResponse {
        var attempt = 0
        while true {
            if token.isCancelled || Task.isCancelled { throw StepError.cancelled }
            do {
                return try await client.stream(
                    request, onDelta: { _ in }, onReasoning: { _ in }
                )
            } catch is CancellationError {
                throw StepError.cancelled
            } catch {
                if token.isCancelled || Task.isCancelled { throw StepError.cancelled }
                // 没配 key 重试也没用 → 直接报 model_unavailable
                if let clientError = error as? ModelClientError, clientError == .missingKey {
                    throw StepError.model(code: "model_unavailable", reason: clientError.description)
                }
                guard attempt < Self.maxModelRetries else {
                    if let clientError = error as? ModelClientError {
                        throw StepError.model(code: "model_error", reason: clientError.description)
                    }
                    throw StepError.model(code: "model_error", reason: "\(error)")
                }
                attempt += 1
                if retryDelay > 0 {
                    do {
                        try await Task.sleep(for: .seconds(retryDelay))
                    } catch {
                        throw StepError.cancelled
                    }
                }
            }
        }
    }

    // MARK: - 工具执行与上下文压缩

    private func runTool(name: String, arguments: JSONValue, token: WorkerCancelToken) async -> String {
        let tools = self.tools
        return await Task.detached(priority: .utility) {
            await tools.executeAsync(name: name, arguments: arguments, shouldCancel: { token.isCancelled })
        }.value
    }

    private func truncateToolResult(_ text: String) -> String {
        guard text.count > Self.maxToolResultChars else { return text }
        return String(text.prefix(Self.maxToolResultChars)) + "\n…（工具结果过长，已截断）"
    }

    /// 工具结果总字符超阈值时，把较早的结果压成短摘要（保留最近 2 条完整）。
    private func compactToolHistory(_ messages: inout [ChatMessage]) {
        let indices = messages.indices.filter { messages[$0].role == "tool" }
        guard indices.count > Self.keepRecentToolResults else { return }
        let total = indices.reduce(0) { $0 + messages[$1].content.count }
        guard total > Self.maxContextToolChars else { return }
        var runningTotal = total
        for index in indices.dropLast(Self.keepRecentToolResults) {
            let content = messages[index].content
            guard content.count > Self.compactedToolResultChars else { continue }
            let shortened = String(content.prefix(Self.compactedToolResultChars))
                + "\n…（较早的工具结果已压缩）"
            runningTotal -= content.count - shortened.count
            messages[index] = ChatMessage(
                role: "tool", content: shortened, toolCallID: messages[index].toolCallID
            )
            if runningTotal <= Self.maxContextToolChars { break }
        }
    }
}
