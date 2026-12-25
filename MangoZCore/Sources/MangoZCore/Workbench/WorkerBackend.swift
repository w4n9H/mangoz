import Foundation

/// Worker 可选模型（稳定 id + 展示名 + 请求 id + 思考档 + 徽标短名）。
public struct WorkerModelOption: Equatable, Sendable {
    /// 账本任务行记录的稳定 id（`deepseek-flash` / `minimax-m3.1-flash` / `minimax-m4`）。
    public let id: String
    public let displayName: String
    /// 模型目录里的请求 id（`DeepSeek-Flash` / `MiniMax-M3.1-Flash` / `MiniMax-M4`）。
    public let requestID: String
    public let thinking: ThinkingLevel
    /// 界面模型徽标短名（`Flash` / `M3.1` / `M4`）。
    public let badge: String
    public let keyConfigured: Bool

    public init(
        id: String,
        displayName: String,
        requestID: String,
        thinking: ThinkingLevel,
        badge: String,
        keyConfigured: Bool
    ) {
        self.id = id
        self.displayName = displayName
        self.requestID = requestID
        self.thinking = thinking
        self.badge = badge
        self.keyConfigured = keyConfigured
    }

    public func with(keyConfigured: Bool) -> WorkerModelOption {
        WorkerModelOption(
            id: id, displayName: displayName, requestID: requestID,
            thinking: thinking, badge: badge, keyConfigured: keyConfigured
        )
    }

    public func with(thinking: ThinkingLevel) -> WorkerModelOption {
        WorkerModelOption(
            id: id, displayName: displayName, requestID: requestID,
            thinking: thinking, badge: badge, keyConfigured: keyConfigured
        )
    }

    public var json: JSONValue {
        .object([
            "id": .string(id),
            "name": .string(displayName),
            "model": .string(requestID),
            "thinking": .string(thinking.rawValue),
            "badge": .string(badge),
            "configured": .bool(keyConfigured),
        ])
    }
}

/// Worker 模型目录（三只都在 MiniMax 同一端点、同一把 key；默认取 `ModelRoutes.worker`）。
public enum WorkerModelCatalog {
    public static let defaultModelID = "deepseek-flash"

    /// 目录全量（`keyConfigured` 为静态占位 false；可用性由 `WorkerBackend.availableModels()` / 调用方注入）。
    public static let all: [WorkerModelOption] = [
        WorkerModelOption(
            id: "deepseek-flash",
            displayName: "DeepSeek-Flash",
            requestID: ModelCatalog.deepSeekFlash.requestID,
            thinking: ModelCatalog.deepSeekFlash.defaultThinking,
            badge: "Flash",
            keyConfigured: false
        ),
        WorkerModelOption(
            id: "minimax-m3.1-flash",
            displayName: "MiniMax-M3.1-Flash",
            requestID: ModelCatalog.m31Flash.requestID,
            thinking: ModelCatalog.m31Flash.defaultThinking,
            badge: "M3.1",
            keyConfigured: false
        ),
        WorkerModelOption(
            id: "minimax-m4",
            displayName: "MiniMax-M4",
            requestID: ModelCatalog.m4.requestID,
            thinking: ModelCatalog.m4.defaultThinking,
            badge: "M4",
            keyConfigured: false
        ),
    ]

    public static func option(forID id: String) -> WorkerModelOption? {
        all.first { $0.id == id }
    }

    public static func id(forRequestID requestID: String) -> String? {
        all.first { $0.requestID == requestID }?.id
    }

    /// 从 `ModelRoutes.worker` 读出默认 worker 模型：稳定 id + 思考档（未知模型回落默认）。
    public static func defaultSelection(from routes: ModelRoutes) -> (modelID: String, thinking: ThinkingLevel) {
        let route = routes.worker
        guard let id = id(forRequestID: route.model),
              let spec = ModelCatalog.spec(requestID: route.model),
              spec.supports(route.thinking) else {
            return (defaultModelID, option(forID: defaultModelID)?.thinking ?? .low)
        }
        return (id, route.thinking)
    }
}

/// Worker 后端协议（P8 §5）：默认 `NativeWorkerBackend`；外部 CLI 后端位留到 P8.4+。
public protocol WorkerBackend: Sendable {
    var kind: String { get }
    func availableModels() async -> [WorkerModelOption]
    func run(
        _ spec: WorkerRunSpec,
        onEvent: @escaping @Sendable (WorkerEvent) -> Void
    ) async -> WorkerOutcome
    func cancel(taskID: String) async
}

/// 默认后端：MangoZ 自家 worker loop + `ModelClient`（便宜模型）+ Seatbelt 沙箱（fail closed）。
public final class NativeWorkerBackend: WorkerBackend, @unchecked Sendable {
    public let kind = "native"

    private let client: any ModelClient
    private let keyAvailable: @Sendable () -> Bool
    private let webKeyProvider: @Sendable () -> String?
    private let probe: @Sendable () -> SandboxStatus
    private let allowNoSandbox: Bool
    private let clock: Clock
    private let retryDelay: TimeInterval
    private let lock = NSLock()
    private var tokens: [String: WorkerCancelToken] = [:]

    public init(
        client: any ModelClient,
        keyAvailable: @escaping @Sendable () -> Bool = { MiniMaxKeychain.readAPIKey() != nil },
        webKeyProvider: @escaping @Sendable () -> String? = { nil },
        probe: @escaping @Sendable () -> SandboxStatus = { SandboxProbe.check() },
        allowNoSandbox: Bool = ProcessInfo.processInfo.environment["MANGOZ_WORK_NO_SANDBOX"] == "1",
        clock: Clock = SystemClock(),
        retryDelay: TimeInterval = 1
    ) {
        self.client = client
        self.keyAvailable = keyAvailable
        self.webKeyProvider = webKeyProvider
        self.probe = probe
        self.allowNoSandbox = allowNoSandbox
        self.clock = clock
        self.retryDelay = retryDelay
    }

    /// 可用模型：有已配置 key → 目录三只；没 key → 空列表（`work_delegate` 据此报 `model_unavailable`）。
    public func availableModels() async -> [WorkerModelOption] {
        guard keyAvailable() else { return [] }
        return WorkerModelCatalog.all.map { $0.with(keyConfigured: true) }
    }

    public func cancel(taskID: String) async {
        token(for: taskID)?.cancel()
    }

    public func run(
        _ spec: WorkerRunSpec,
        onEvent: @escaping @Sendable (WorkerEvent) -> Void
    ) async -> WorkerOutcome {
        guard let option = WorkerModelCatalog.option(forID: spec.model) else {
            return .failed(code: "model_unavailable", reason: "未知 worker 模型：\(spec.model)")
        }
        guard keyAvailable() else {
            return .failed(code: "model_unavailable", reason: "还没有配置模型 key")
        }

        // 沙箱 fail closed：不可用就不跑（MANGOZ_WORK_NO_SANDBOX=1 仅本地调试）
        let sandboxed = !allowNoSandbox
        if sandboxed {
            let status = probe()
            guard status.available else {
                return .failed(
                    code: "sandbox_unavailable",
                    reason: "沙箱不可用：\(status.reason ?? "sandbox-exec 自检失败")"
                )
            }
        }

        let paths = WorkSandboxPaths(
            taskID: spec.taskID,
            worktree: spec.worktree,
            taskTmp: spec.taskTmp,
            mainGitDir: spec.mainGitDir,
            home: spec.home
        )
        if sandboxed {
            do {
                try WorkSandbox.writeProfile(paths, to: spec.sandboxProfileURL)
            } catch {
                return .failed(
                    code: "sandbox_unavailable",
                    reason: "写沙箱 profile 失败：\(error.localizedDescription)"
                )
            }
        } else {
            try? FileManager.default.createDirectory(at: spec.taskTmp, withIntermediateDirectories: true)
        }

        let token = WorkerCancelToken()
        storeToken(token, for: spec.taskID)
        defer { removeToken(token, for: spec.taskID) }

        let tools = WorkerTools(
            worktree: spec.worktree,
            sandboxPaths: paths,
            profileURL: sandboxed ? spec.sandboxProfileURL : nil,
            sandboxed: sandboxed,
            home: spec.home,
            onShellSpawn: { pid in token.setShellPID(pid) },
            webKey: webKeyProvider()
        )
        let loop = WorkerLoop(
            client: client,
            tools: tools,
            modelRequestID: option.requestID,
            thinking: resolveThinking(spec: spec, option: option),
            role: spec.role,
            clock: clock,
            retryDelay: retryDelay
        )
        let task = Task { () -> WorkerOutcome in
            await loop.run(spec: spec, token: token, onEvent: onEvent)
        }
        token.attach(task: task)
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            token.cancel()
        }
    }

    private func resolveThinking(spec: WorkerRunSpec, option: WorkerModelOption) -> ThinkingLevel {
        if let raw = spec.thinking,
           let catalog = ModelCatalog.spec(requestID: option.requestID),
           catalog.supports(raw) {
            return raw
        }
        return option.thinking
    }

    private func token(for taskID: String) -> WorkerCancelToken? {
        lock.lock()
        defer { lock.unlock() }
        return tokens[taskID]
    }

    private func storeToken(_ token: WorkerCancelToken, for taskID: String) {
        lock.lock()
        tokens[taskID] = token
        lock.unlock()
    }

    private func removeToken(_ token: WorkerCancelToken, for taskID: String) {
        lock.lock()
        if let existing = tokens[taskID], existing === token {
            tokens.removeValue(forKey: taskID)
        }
        lock.unlock()
    }
}

/// 剧本化假后端（单测 / `mangozctl work run --fake` / `MANGOZ_WORK_FAKE=1` 手测）：不调真模型、不联网。
public final class FakeWorkerBackend: WorkerBackend, @unchecked Sendable {
    public enum Script: Equatable, Sendable {
        /// 什么都不做，正常结束
        case noop
        /// 写一个 worktree 内文件后正常结束
        case writeFile(path: String, content: String, note: String?)
        /// 直接失败
        case fail(code: String, reason: String)
        /// 一直等到被取消
        case hang
    }

    public let kind = "fake"

    private let lock = NSLock()
    private var scripts: [Script]
    private var cancelledTasks: Set<String> = []
    private var recorded: [WorkerRunSpec] = []

    public static let defaultScript = Script.writeFile(
        path: "WORKER_FAKE.md",
        content: "# fake worker\n\n由假 worker 写入，用来验证 worktree / diff / 合并链路。\n",
        note: "假 worker 完成"
    )

    public init(script: Script = FakeWorkerBackend.defaultScript) {
        self.scripts = [script]
    }

    public init(scripts: [Script]) {
        self.scripts = scripts
    }

    /// 供测试断言：按顺序记录每次 `run` 的入参（prompt / model / taskID …）。
    public var recordedSpecs: [WorkerRunSpec] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    public func availableModels() async -> [WorkerModelOption] {
        WorkerModelCatalog.all.map { $0.with(keyConfigured: true) }
    }

    public func cancel(taskID: String) async {
        recordCancelled(taskID: taskID)
    }

    private func recordCancelled(taskID: String) {
        lock.lock()
        cancelledTasks.insert(taskID)
        lock.unlock()
    }

    public func run(
        _ spec: WorkerRunSpec,
        onEvent: @escaping @Sendable (WorkerEvent) -> Void
    ) async -> WorkerOutcome {
        let script: Script = {
            lock.lock()
            defer { lock.unlock() }
            recorded.append(spec)
            if scripts.count > 1 {
                return scripts.removeFirst()
            }
            return scripts.first ?? .noop
        }()
        // 取消只针对当前这一次 run（与 NativeWorkerBackend 的 per-run token 同口径）：
        // 起跑前已取消 → 本次直接 cancelled；否则本次结束后清掉标记，后续 continue 新会话可重新跑。
        if consumeCancelled(taskID: spec.taskID) { return .cancelled }
        defer { clearCancelled(taskID: spec.taskID) }
        onEvent(.step(1))

        switch script {
        case .noop:
            onEvent(.finished(note: nil))
            return .finished(note: nil)
        case .writeFile(let path, let content, let note):
            let root = spec.worktree.standardizedFileURL
            let target = root.appendingPathComponent(path).standardizedFileURL
            let rejected = path.isEmpty || path.hasPrefix("/") || path.hasPrefix("~")
                || path.contains("..") || !PathGateLike.isInside(target, root: root)
            guard !rejected else {
                return .failed(code: "worktree_failed", reason: "假 worker 目标路径越界：\(path)")
            }
            onEvent(.tool(name: "write"))
            do {
                try FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try content.write(to: target, atomically: true, encoding: .utf8)
            } catch {
                return .failed(code: "worktree_failed", reason: "假 worker 写文件失败：\(error.localizedDescription)")
            }
            onEvent(.finished(note: note))
            return .finished(note: note)
        case .fail(let code, let reason):
            return .failed(code: code, reason: reason)
        case .hang:
            while !isCancelled(taskID: spec.taskID) && !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(20))
                } catch {
                    break
                }
            }
            return .cancelled
        }
    }

    private func isCancelled(taskID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelledTasks.contains(taskID)
    }

    private func consumeCancelled(taskID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelledTasks.remove(taskID) != nil
    }

    private func clearCancelled(taskID: String) {
        lock.lock()
        cancelledTasks.remove(taskID)
        lock.unlock()
    }
}

/// 小工具：路径包含判断（不引 PathGate 依赖，供假后端校验路径）。
private enum PathGateLike {
    static func isInside(_ url: URL, root: URL) -> Bool {
        let child = url.standardizedFileURL.path
        let base = root.standardizedFileURL.path
        return child == base || child.hasPrefix(base + "/")
    }
}
