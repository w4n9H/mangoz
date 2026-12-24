import Foundation

/// 后台任务读模型（`job_status` 的内容，P3 §5.1）：只活在进程内，重启即失联。
public struct JobStatus: Equatable, Sendable {
    public var id: String
    /// `running` / `exited` / `cancelled` / `timeout`
    public var state: String
    public var exitCode: Int32
    public var output: String

    public init(id: String, state: String, exitCode: Int32 = -1, output: String = "") {
        self.id = id
        self.state = state
        self.exitCode = exitCode
        self.output = output
    }
}

/// 进程句柄的线程安全小盒：记 pid、记取消标志，取消 / 已取消后 spawn 都能立即杀掉进程组。
private final class JobControl: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var cancelled = false

    func spawned(_ pid: pid_t) {
        lock.lock()
        self.pid = pid
        let killNow = cancelled
        lock.unlock()
        if killNow { Self.terminate(pid) }
    }

    /// 返回是否首次取消（之前未取消过）。
    func cancel() -> Bool {
        lock.lock()
        let wasCancelled = cancelled
        cancelled = true
        let pid = self.pid
        lock.unlock()
        if pid > 0 { Self.terminate(pid) }
        return !wasCancelled
    }

    private static func terminate(_ pid: pid_t) {
        kill(-pid, SIGKILL)
        kill(pid, SIGKILL)
    }
}

/// 后台任务登记表（actor，内存）：`job_start` / `job_status` / `job_cancel` 共用的唯一状态。
///
/// `job_start` 真正起进程在批准后的 `runApproved`（P3.5）；这里提供 `start` 给批准后 / 测试用。
/// `ShellRunner.run` 在独立进程组里跑（`onSpawn` 拿 pid），取消时 `kill(-pid, SIGKILL)` 整组杀。
public actor JobRegistry {
    private let idGen: IDGen
    private var entries: [String: JobStatus] = [:]
    private var controls: [String: JobControl] = [:]
    /// 后台任务默认最长存活（秒）；到点按超时收口。
    private let timeout: TimeInterval
    private static let maxOutputChars = 16_000

    public init(idGen: IDGen = IDGen(), timeout: TimeInterval = 3600) {
        self.idGen = idGen
        self.timeout = timeout
    }

    /// 起一个后台任务，立即返回 `job_id`（`job_…`）。
    public func start(command: String, cwd: URL) throws -> String {
        let id = idGen.entityID(prefix: "job_")
        let control = JobControl()
        entries[id] = JobStatus(id: id, state: "running")
        controls[id] = control
        let box = self
        Task.detached(priority: .utility) {
            let result = ShellRunner.run(
                command: command,
                cwd: cwd,
                timeout: box.timeout,
                onSpawn: { pid in control.spawned(pid) }
            )
            await box.finish(id, result: result)
        }
        return id
    }

    public func status(_ id: String) -> JobStatus? {
        entries[id]
    }

    /// 终止一个还在跑的任务；不存在 / 已结束 / 已取消 → false。
    public func cancel(_ id: String) -> Bool {
        guard var current = entries[id], current.state == "running" else { return false }
        current.state = "cancelled"
        entries[id] = current
        controls[id]?.cancel()
        return true
    }

    public func count() -> Int {
        entries.count
    }

    // MARK: - 内部

    private func finish(_ id: String, result: ShellResult) {
        guard var current = entries[id] else { return }
        if current.state == "running" {
            current.state = result.timedOut ? "timeout" : "exited"
        }
        current.exitCode = result.exitCode
        let combined = Self.combine(result)
        current.output = combined.count > Self.maxOutputChars
            ? String(combined.prefix(Self.maxOutputChars)) + "…"
            : combined
        entries[id] = current
    }

    static func combine(_ result: ShellResult) -> String {
        var text = result.stdout
        if !result.stderr.isEmpty {
            if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
            text += result.stderr
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `job_status` / `job_cancel` 给模型看的一行摘要（nil = 任务不在了）。
    public static func statusText(for job: JobStatus?) -> String {
        guard let job else {
            return "任务不在了（后台任务只在本次运行的内存里；重启或结束后就查不到了，需要的话重新起一个）"
        }
        var lines = ["任务 \(job.id) · \(job.state) · exit \(job.exitCode)"]
        let output = job.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if !output.isEmpty { lines.append(output) }
        return lines.joined(separator: "\n")
    }
}
