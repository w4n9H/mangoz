import Foundation
import Darwin
import MangoZKit

/// `sandbox-exec` 自检结果（P8 §6：不可用则 fail closed，不降级裸跑）。
public struct SandboxStatus: Equatable, Sendable {
    public let available: Bool
    public let reason: String?

    public init(available: Bool, reason: String? = nil) {
        self.available = available
        self.reason = reason
    }

    /// 「可用」/「不可用（原因）」
    public var summary: String {
        if available { return "可用" }
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "不可用" : "不可用（\(trimmed)）"
    }
}

/// 启动自检：跑 `sandbox-exec -p '(version 1)(allow default)' /usr/bin/true`，退出码 0 才算可用。
public enum SandboxProbe {
    public static let executable = "/usr/bin/sandbox-exec"
    public static let probeProfile = "(version 1)(allow default)"

    public static func check() -> SandboxStatus {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: executable) else {
            return SandboxStatus(available: false, reason: "找不到或无法执行 \(executable)")
        }
        let result = ShellRunner.run(
            command: "/usr/bin/true",
            cwd: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true),
            timeout: 5,
            maxOutputBytes: 2_048,
            spawnPrefix: [executable, "-p", probeProfile]
        )
        if result.timedOut {
            return SandboxStatus(available: false, reason: "自检超时")
        }
        if result.exitCode != 0 {
            let first = result.stderr
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty }
            return SandboxStatus(available: false, reason: first ?? "退出码 \(result.exitCode)")
        }
        return SandboxStatus(available: true)
    }
}

/// 一个任务的沙箱路径（生成 SBPL profile 与环境白名单用）。
public struct WorkSandboxPaths: Equatable, Sendable {
    public var taskID: String
    public var worktree: URL
    public var taskTmp: URL
    /// 主仓库的 `.git`（`git rev-parse --git-common-dir` 的绝对路径）。
    public var mainGitDir: URL
    public var home: URL

    public init(taskID: String, worktree: URL, taskTmp: URL, mainGitDir: URL, home: URL) {
        self.taskID = taskID
        self.worktree = worktree
        self.taskTmp = taskTmp
        self.mainGitDir = mainGitDir
        self.home = home
    }

    public var resolvedWorktree: URL { worktree.resolvingSymlinksInPath() }
    public var resolvedTaskTmp: URL { taskTmp.resolvingSymlinksInPath() }
    public var resolvedMainGitDir: URL { mainGitDir.resolvingSymlinksInPath() }
    public var resolvedHome: URL { home.resolvingSymlinksInPath() }

    /// 列给模型 / 错误文案用的简短描述。
    public var summary: String {
        "worktree=\(worktree.path) tmp=\(taskTmp.path)"
    }
}

/// 硬限制工作目录的 Seatbelt 沙箱（P8 §6）。
///
/// 语义：`(allow default)` 起手；写只放行任务 worktree / 任务 TMPDIR / 主仓库 `.git` 里该任务必需子路径
/// （`worktrees/<task_id>`、`objects`、`refs/heads/mangoz`、`logs/refs/heads/mangoz`）与 `/dev/*`；
/// 读禁 `~/.mangoz` 其余与 `~/.ssh`，再显式放行 worktree 与任务 TMPDIR（SBPL 后匹配规则优先）。
/// 网络不拦（worker 可能要装依赖 / 跑测试）。**不传任何 MangoZ 密钥 / 模型 key / 账本路径**。
public enum WorkSandbox {
    /// shell 环境白名单里从父进程继承的变量（其余一律不传）。
    public static let inheritedEnvironmentKeys = [
        "PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "TZ",
    ]

    /// 任务专用 TMPDIR 下的绝对路径集合（profile 文本用）。
    ///
    /// Seatbelt 的路径匹配按字面量做，不会自动把 `/var/...` 折算成 `/private/var/...`：
    /// 临时目录（`/var/folders/...`）这类经过符号链接的路径若只写解析后的形式，
    /// worktree 内写入会被拒、`home/.mangoz` 的 deny 也能被未解析别名绕过。
    /// 因此每个路径同时列出「标准化原样」与「解析符号链接后」两种写法。
    public static func profileText(_ paths: WorkSandboxPaths) -> String {
        let worktree = subpathRules(paths.worktree)
        let taskTmp = subpathRules(paths.taskTmp)
        let git = paths.mainGitDir
        let taskID = paths.taskID
        let worktreeMeta = subpathRules(git.appending(path: "worktrees").appending(path: taskID))
        let objects = subpathRules(git.appending(path: "objects"))
        let mangozRefs = subpathRules(
            git.appending(path: "refs").appending(path: "heads").appending(path: "mangoz")
        )
        let mangozLogs = subpathRules(
            git.appending(path: "logs").appending(path: "refs").appending(path: "heads").appending(path: "mangoz")
        )
        let homeMangoz = subpathRules(paths.home.appending(path: ".mangoz"))
        let homeSSH = subpathRules(paths.home.appending(path: ".ssh"))
        return """
        (version 1)
        (allow default)
        (deny file-write*)
        (allow file-write*
          \(worktree)
          \(taskTmp)
          \(worktreeMeta)
          \(objects)
          \(mangozRefs)
          \(mangozLogs)
          (literal "/dev/null")
          (literal "/dev/tty")
          (subpath "/dev/fd"))
        (deny file-read* \(homeMangoz) \(homeSSH))
        (allow file-read* \(worktree) \(taskTmp))
        """
    }

    /// 写 profile 到 `profileURL`（父目录不存在会建；顺带确保任务 TMPDIR 存在）。
    public static func writeProfile(_ paths: WorkSandboxPaths, to profileURL: URL) throws {
        try FileManager.default.createDirectory(at: paths.taskTmp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: profileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try profileText(paths).write(to: profileURL, atomically: true, encoding: .utf8)
    }

    /// shell 子进程环境白名单（P8 §6）：继承少数变量 + `TERM=dumb` + 任务 TMPDIR + `MANGOZ_*` 注入。
    public static func environment(
        for paths: WorkSandboxPaths,
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env: [String: String] = [:]
        for key in inheritedEnvironmentKeys {
            if let value = base[key], !value.isEmpty { env[key] = value }
        }
        env["TERM"] = "dumb"
        env["TMPDIR"] = paths.taskTmp.path
        env["TMP"] = paths.taskTmp.path
        env["TEMP"] = paths.taskTmp.path
        env["MANGOZ_WORKER"] = "1"
        env["MANGOZ_TASK_ID"] = paths.taskID
        env["MANGOZ_WORKTREE"] = paths.worktree.path
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["MANGOZ_ALLOW_PUSH"] = "0"
        return env
    }

    /// 跑一条 worker shell 命令：`sandbox-exec -f <profile> /bin/zsh -lc <command>`（`sandboxed == false` 仅调试钩子），
    /// cwd = worktree，独立进程组，超时 / 取消杀整组（SIGTERM → 5 s → SIGKILL），输出各截断到 `maxOutputBytes`。
    public static func runShell(
        command: String,
        paths: WorkSandboxPaths,
        profileURL: URL?,
        sandboxed: Bool,
        timeout: TimeInterval = 300,
        maxOutputBytes: Int = 8_192,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        onSpawn: (@Sendable (pid_t) -> Void)? = nil,
        shouldCancel: (@Sendable () -> Bool)? = nil
    ) -> ShellResult {
        var prefix: [String] = []
        if sandboxed {
            guard let profileURL else {
                return ShellResult(
                    exitCode: -1, stdout: "", stderr: "沙箱未就绪（缺 profile 路径）", timedOut: false
                )
            }
            prefix = [SandboxProbe.executable, "-f", profileURL.path]
        }
        return ShellRunner.run(
            command: command,
            cwd: paths.worktree,
            timeout: timeout,
            maxOutputBytes: maxOutputBytes,
            environment: environment(for: paths, base: baseEnvironment),
            onSpawn: onSpawn,
            spawnPrefix: prefix,
            shouldCancel: shouldCancel
        )
    }

    /// Seatbelt 的路径匹配按**内核看到的真实路径**做：`/var/folders/...` 在内核里是
    /// `/private/var/folders/...`。`URL.resolvingSymlinksInPath()` 偏偏不展开 `/var`
    /// （实测仍返回 `/var/...`），于是 profile 若只写 `/var/...`，worktree 内写入会被拒、
    /// `home/.mangoz` 的 deny 也能被未解析路径绕过。这里用 POSIX `realpath` 取真实路径
    /// （路径尚未存在的，逐段沿最近存在的祖先解析后把尾巴拼回），两种写法都写进 profile。
    private static func subpathRules(_ url: URL) -> String {
        let standardized = url.standardizedFileURL.path
        var forms = [standardized]
        if let canonical = canonicalPath(standardized), canonical != standardized {
            forms.append(canonical)
        }
        return forms.map { "(subpath \(quote($0)))" }.joined(separator: " ")
    }

    /// POSIX realpath，支持尚不存在的尾部路径（逐段向上找已存在的祖先再拼回）。
    private static func canonicalPath(_ path: String) -> String? {
        if let pointer = realpath(path, nil) {
            defer { free(pointer) }
            return String(cString: pointer)
        }
        var suffix: [String] = []
        var current = URL(fileURLWithPath: path)
        while current.path != "/" {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            suffix.insert(current.lastPathComponent, at: 0)
            current = parent
            if let pointer = realpath(current.path, nil) {
                defer { free(pointer) }
                var full = String(cString: pointer)
                for part in suffix {
                    full += full.hasSuffix("/") ? part : "/" + part
                }
                return full
            }
        }
        return nil
    }

    /// SBPL 字符串字面量（转义 `\` 与 `"`）。
    private static func quote(_ path: String) -> String {
        let escaped = path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
