import Foundation

/// `shell_run` 的 effect 判定结果（`P3 §5.4`）。
///
/// 四档：只读白名单 → `read` 自动；不可逆模式 → `irreversible` 双确认；
/// `sudo` → 直接 denied；其余一律 `write` 确认（默认 deny 的姿态：不认识的命令从不自动）。
public enum ShellVerdict: Equatable, Sendable {
    case read
    case write
    case irreversible
    case denied(reason: String)
}

/// shell 命令分类器：逐 token 精确白名单 + 不可逆模式识别。
public enum ShellClassifier {
    /// 只读白名单（管道里每一段都要在白名单内才自动）。
    public static let readOnlyCommands: Set<String> = [
        "ls", "cat", "head", "tail", "wc", "pwd", "stat", "file", "date", "which",
        "echo", "printf", "sort", "uniq", "cut", "tr", "grep", "rg", "find", "git", "swift",
    ]

    public static func classify(_ command: String) -> ShellVerdict {
        let parsed = tokenize(command)
        let segments = parsed.segments.filter { !$0.isEmpty }
        guard !segments.isEmpty else { return .write }

        // 1. sudo / doas 一律拒（连确认卡都不给）
        for segment in segments {
            let base = commandName(segment[0])
            if base == "sudo" || base == "doas" {
                return .denied(reason: base)
            }
        }
        // 2. 不可逆模式（整条命令里任一段命中即不可逆）
        for segment in segments where isIrreversible(segment) {
            return .irreversible
        }
        // 3. 只读：无重定向，且每一段都在白名单里
        if !parsed.hasRedirection && segments.allSatisfy(isReadSegment) {
            return .read
        }
        // 4. 其余一律 write + confirm
        return .write
    }

    // MARK: - 判定

    private static func commandName(_ token: String) -> String {
        let base = (token as NSString).lastPathComponent
        return base.lowercased()
    }

    private static func isIrreversible(_ segment: [String]) -> Bool {
        guard let first = segment.first else { return false }
        let base = commandName(first)
        let args = Array(segment.dropFirst())

        switch base {
        case "rm":
            let flags = args.filter { $0.hasPrefix("-") && !$0.hasPrefix("--") }
            let chars = Set(flags.joined().lowercased().filter { $0 != "-" })
            return chars.contains("r") && chars.contains("f")
        case "dd":
            return args.contains { $0.hasPrefix("of=") }
        case let name where name.hasPrefix("mkfs"):
            return true
        case "git":
            guard let sub = args.first else { return false }
            let rest = Array(args.dropFirst())
            if sub == "push" {
                return rest.contains { $0 == "--force" || $0 == "-f" || $0 == "--force-with-lease" || $0.hasPrefix("--force-with-lease=") }
            }
            if sub == "reset" {
                return rest.contains("--hard")
            }
            if sub == "clean" {
                return rest.contains { $0.hasPrefix("-") && $0.contains("f") && $0.contains("d") }
            }
            return false
        case "kill":
            return args.contains("-9") || args.contains("-KILL") || args.contains("-SIGKILL")
        case "shutdown", "reboot", "halt", "poweroff":
            return true
        default:
            return false
        }
    }

    private static func isReadSegment(_ segment: [String]) -> Bool {
        guard let first = segment.first else { return true }
        let base = commandName(first)
        guard readOnlyCommands.contains(base) else { return false }
        let args = Array(segment.dropFirst())

        switch base {
        case "find":
            let banned: Set<String> = [
                "-delete", "-exec", "-execdir", "-ok", "-okdir",
                "-fprint", "-fprint0", "-fprintf", "-fls",
            ]
            return !args.contains { banned.contains($0) }
        case "git":
            guard let sub = args.first else { return false }
            let rest = Array(args.dropFirst())
            switch sub {
            case "status", "diff", "log", "show", "rev-parse":
                return true
            case "branch":
                let mutating: Set<String> = [
                    "-d", "-D", "-m", "-M", "-c", "-C", "-f",
                    "--delete", "--move", "--copy", "--force",
                ]
                return !rest.contains { mutating.contains($0) }
            case "remote":
                return rest.isEmpty || rest.allSatisfy { $0 == "-v" || $0 == "--verbose" }
            default:
                return false
            }
        case "swift":
            return args == ["--version"] || args == ["-version"]
        case "date":
            return !args.contains { $0 == "-s" || $0.hasPrefix("-s") || $0 == "--set" }
        default:
            return true
        }
    }

    // MARK: - 词法切分

    struct Parsed: Equatable {
        var segments: [[String]]
        var hasRedirection: Bool
    }

    /// 简单 shell 词法：按未加引号的 `;` / `&&` / `||` / `|` / 换行切段；引号与反斜杠保留字面；
    /// 未加引号的 `>` / `>>` / `<` 记重定向（命令永远不算只读）。
    static func tokenize(_ command: String) -> Parsed {
        var segments: [[String]] = []
        var current: [String] = []
        var token = ""
        var hasToken = false
        var quote: Character?
        var hasRedirection = false
        let chars = Array(command)
        var i = 0

        func flushToken() {
            if hasToken {
                current.append(token)
                token = ""
                hasToken = false
            }
        }
        func flushSegment() {
            flushToken()
            if !current.isEmpty {
                segments.append(current)
                current = []
            }
        }

        while i < chars.count {
            let ch = chars[i]
            if let q = quote {
                if ch == "\\" && q == "\"" && i + 1 < chars.count {
                    i += 1
                    token.append(chars[i])
                    hasToken = true
                } else if ch == q {
                    quote = nil
                } else {
                    token.append(ch)
                    hasToken = true
                }
                i += 1
                continue
            }
            switch ch {
            case "'", "\"":
                quote = ch
                hasToken = true
            case "\\":
                if i + 1 < chars.count {
                    i += 1
                    token.append(chars[i])
                    hasToken = true
                }
            case " ", "\t", "\r":
                flushToken()
            case "\n", ";":
                flushSegment()
            case "&", "|":
                if i + 1 < chars.count && chars[i + 1] == ch { i += 1 }
                flushSegment()
            case ">":
                hasRedirection = true
                flushToken()
                if i + 1 < chars.count && chars[i + 1] == ">" { i += 1 }
                if i + 1 < chars.count && chars[i + 1] == "&" {
                    i += 1
                    if i + 1 < chars.count && chars[i + 1].isNumber { i += 1 }
                }
            case "<":
                hasRedirection = true
                flushToken()
            default:
                token.append(ch)
                hasToken = true
            }
            i += 1
        }
        flushSegment()
        return Parsed(segments: segments, hasRedirection: hasRedirection)
    }
}

/// 子进程执行结果。
public struct ShellResult: Equatable, Sendable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool
    public var truncated: Bool
    /// P8：被 `shouldCancel` 主动取消（杀进程组）；与超时区分
    public var cancelled: Bool

    public init(
        exitCode: Int32,
        stdout: String,
        stderr: String,
        timedOut: Bool,
        truncated: Bool = false,
        cancelled: Bool = false
    ) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.truncated = truncated
        self.cancelled = cancelled
    }
}

/// 跑一条命令（默认 `/bin/zsh -lc`），独立进程组，超时 / 取消杀整组（SIGTERM → 5 s → SIGKILL）；输出上限截断。
///
/// P8：`spawnPrefix` 非空时用它作可执行文件与前置参数（例如 `["/usr/bin/sandbox-exec", "-f", profile]`，
/// 随后仍接 `/bin/zsh -lc <command>`）；`shouldCancel` 每 5 ms 轮询一次，命中即杀整组。
public enum ShellRunner {
    public static func run(
        command: String,
        cwd: URL,
        timeout: TimeInterval,
        maxOutputBytes: Int = 65_536,
        environment: [String: String]? = nil,
        onSpawn: (@Sendable (pid_t) -> Void)? = nil,
        spawnPrefix: [String] = [],
        shouldCancel: (@Sendable () -> Bool)? = nil
    ) -> ShellResult {
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0, pipe(&errPipe) == 0 else {
            return ShellResult(exitCode: -1, stdout: "", stderr: "无法创建管道", timedOut: false)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addclose(&actions, outPipe[0])
        posix_spawn_file_actions_addclose(&actions, errPipe[0])
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&actions, outPipe[1])
        posix_spawn_file_actions_addclose(&actions, errPipe[1])
        posix_spawn_file_actions_addchdir_np(&actions, cwd.path)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // 独立进程组：超时 kill(-pid) 整组杀掉
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)

        let executablePath = spawnPrefix.first ?? "/bin/zsh"
        let argvStrings = spawnPrefix.isEmpty
            ? ["/bin/zsh", "-lc", command]
            : spawnPrefix + ["/bin/zsh", "-lc", command]
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        defer { argv.forEach { if let pointer = $0 { free(pointer) } } }
        let envStrings = (environment ?? ProcessInfo.processInfo.environment).map { "\($0.key)=\($0.value)" }
        var envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer { envp.forEach { if let pointer = $0 { free(pointer) } } }

        var pid: pid_t = 0
        let rc: Int32 = argv.withUnsafeBufferPointer { argvBuf in
            envp.withUnsafeBufferPointer { envBuf in
                posix_spawn(&pid, executablePath, &actions, &attr, argvBuf.baseAddress, envBuf.baseAddress)
            }
        }
        close(outPipe[1])
        close(errPipe[1])
        guard rc == 0 else {
            close(outPipe[0])
            close(errPipe[0])
            return ShellResult(
                exitCode: -1, stdout: "", stderr: "无法启动命令（posix_spawn \(rc)）", timedOut: false
            )
        }
        onSpawn?(pid)

        let collector = OutputCollector()
        let outHandle = FileHandle(fileDescriptor: outPipe[0], closeOnDealloc: true)
        let errHandle = FileHandle(fileDescriptor: errPipe[0], closeOnDealloc: true)
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            collector.setOut(outHandle.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            collector.setErr(errHandle.readDataToEndOfFile())
            group.leave()
        }

        var status: Int32 = 0
        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false
        var cancelled = false
        while true {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid || waited < 0 { break }
            let cancelHit = shouldCancel?() == true
            if cancelHit || Date() >= deadline {
                if cancelHit { cancelled = true } else { timedOut = true }
                Self.terminateGroup(pid: pid, status: &status)
                break
            }
            usleep(5_000)
        }
        group.wait()

        let outData = collector.outData
        let errData = collector.errData
        let truncated = outData.count > maxOutputBytes || errData.count > maxOutputBytes
        let stdout = String(decoding: outData.prefix(maxOutputBytes), as: UTF8.self)
        let stderr = String(decoding: errData.prefix(maxOutputBytes), as: UTF8.self)
        let exitCode: Int32 = timedOut ? 124 : (cancelled ? 130 : Self.exitCode(from: status))
        return ShellResult(
            exitCode: exitCode, stdout: stdout, stderr: stderr,
            timedOut: timedOut, truncated: truncated, cancelled: cancelled
        )
    }

    /// 杀整组：SIGTERM → 最多 5 s 等退出 → SIGKILL（P8 §6 进程边界）。
    private static func terminateGroup(pid: pid_t, status: inout Int32) {
        kill(-pid, SIGTERM)
        kill(pid, SIGTERM)
        let gracefulDeadline = Date().addingTimeInterval(5)
        while Date() < gracefulDeadline {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid || waited < 0 { return }
            usleep(10_000)
        }
        kill(-pid, SIGKILL)
        kill(pid, SIGKILL)
        _ = waitpid(pid, &status, 0)
    }

    private static func exitCode(from status: Int32) -> Int32 {
        if (status & 0x7f) == 0 { return (status >> 8) & 0xff }
        return 128 + (status & 0x7f)
    }

    private final class OutputCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var _out = Data()
        private var _err = Data()

        func setOut(_ data: Data) {
            lock.lock(); _out = data; lock.unlock()
        }
        func setErr(_ data: Data) {
            lock.lock(); _err = data; lock.unlock()
        }
        var outData: Data {
            lock.lock(); defer { lock.unlock() }; return _out
        }
        var errData: Data {
            lock.lock(); defer { lock.unlock() }; return _err
        }
    }
}
