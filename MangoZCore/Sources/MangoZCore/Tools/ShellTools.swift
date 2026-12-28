import Foundation
import MangoZKit

/// `shell_run` 的 effect 判定结果（`P3 §5.4`）。
///
/// 四档：只读白名单 → `read` 自动；不可逆模式 → `irreversible` 双确认；
/// `sudo` / 硬边界 → 直接 denied；其余一律 `write` 确认（默认 deny 的姿态：不认识的命令从不自动）。
public enum ShellVerdict: Equatable, Sendable {
    case read
    case write
    case irreversible
    case denied(reason: String)
}

/// 分类结果 + 给确认卡的说明（P9.1）。
public struct ShellEvaluation: Equatable, Sendable {
    public let verdict: ShellVerdict
    /// 降级原因（例如「读了工作区外的路径」「含替换语法」），确认卡上展示
    public let note: String?

    public init(verdict: ShellVerdict, note: String? = nil) {
        self.verdict = verdict
        self.note = note
    }
}

/// 只读白名单命令的固定可执行路径表（P9.1：只读 argv 直执行，不经过 shell）。
public enum ShellDirect {
    private static let candidates: [String: [String]] = [
        "ls": ["/bin/ls"],
        "cat": ["/bin/cat"],
        "head": ["/usr/bin/head"],
        "tail": ["/usr/bin/tail"],
        "wc": ["/usr/bin/wc"],
        "pwd": ["/bin/pwd"],
        "stat": ["/usr/bin/stat"],
        "file": ["/usr/bin/file"],
        "date": ["/bin/date"],
        "which": ["/usr/bin/which"],
        "echo": ["/bin/echo"],
        "printf": ["/usr/bin/printf"],
        "sort": ["/usr/bin/sort"],
        "uniq": ["/usr/bin/uniq"],
        "cut": ["/usr/bin/cut"],
        "tr": ["/usr/bin/tr"],
        "grep": ["/usr/bin/grep"],
        "rg": ["/opt/homebrew/bin/rg", "/usr/local/bin/rg", "/usr/bin/rg"],
        "find": ["/usr/bin/find"],
        "git": ["/usr/bin/git"],
        "swift": ["/usr/bin/swift"],
    ]

    public static func executablePath(for command: String) -> String? {
        guard let list = candidates[command] else { return nil }
        return list.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// 把词法切出的段换成「绝对可执行路径 + argv」（缺任一命令路径返回 nil）。
    public static func argv(for segments: [[String]]) -> [[String]]? {
        var result: [[String]] = []
        for segment in segments {
            guard let first = segment.first else { return nil }
            let base = (first as NSString).lastPathComponent.lowercased()
            guard let exe = executablePath(for: base) else { return nil }
            result.append([exe] + segment.dropFirst())
        }
        return result
    }
}

/// shell 命令分类器：逐 token 精确白名单 + 不可逆模式识别 + 替换语法 / 整串检查 + 只读路径闸。
public enum ShellClassifier {
    /// 只读白名单（管道里每一段都要在白名单内才自动）。
    public static let readOnlyCommands: Set<String> = [
        "ls", "cat", "head", "tail", "wc", "pwd", "stat", "file", "date", "which",
        "echo", "printf", "sort", "uniq", "cut", "tr", "grep", "rg", "find", "git", "swift",
    ]

    /// 这些命令额外要求整串无 `$` / 反引号才允许自动（P9.1）。
    private static let strictRawCommands: Set<String> = ["grep", "rg", "find", "git", "swift"]
    /// 会把后续参数当命令执行的 shell 包装器（`sh -c "..."` 等）。
    private static let shellWrapperCommands: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish"]
    /// 会把后续非选项参数当命令 / 参数执行的包装器。
    private static let commandWrappers: Set<String> = [
        "env", "command", "nohup", "time", "nice", "xargs", "arch", "caffeinate",
    ]

    /// 纯词法分类（不含工作区 / 路径信息；只读路径与硬边界由 `evaluate` 追加判定）。
    public static func classify(_ command: String) -> ShellVerdict {
        classify(command, depth: 0)
    }

    /// 带工作区 / 路径闸的分类（`ToolExecutor` 用）：只读命令的路径参数逐个过只读 `PathGate`。
    public static func evaluate(_ command: String, cwd: URL, gate: PathGate) -> ShellEvaluation {
        let parsed = tokenize(command)
        let segments = parsed.segments.filter { !$0.isEmpty }
        let lexical = classify(command)
        if case .denied = lexical { return ShellEvaluation(verdict: lexical) }
        if lexical == .irreversible { return ShellEvaluation(verdict: .irreversible) }
        guard !segments.isEmpty else { return ShellEvaluation(verdict: .write) }

        // 路径参数判定（即使词法上是 write，也先查硬边界：`cat ~/.ssh/id_rsa` 直接拒）
        var firstOutside: URL?
        for segment in segments {
            let base = commandName(segment[0])
            guard readOnlyCommands.contains(base) else { continue }
            for path in pathArguments(command: base, args: Array(segment.dropFirst())) {
                switch gate.checkReadOnly(path, cwd: cwd) {
                case .inRoot:
                    continue
                case .denied(let denial):
                    return ShellEvaluation(verdict: .denied(reason: denial.message), note: denial.message)
                case .needsApproval(let url):
                    if firstOutside == nil { firstOutside = url }
                }
            }
        }

        if lexical == .read {
            if let outside = firstOutside {
                return ShellEvaluation(
                    verdict: .write,
                    note: "读了工作区外的路径：\(outside.path)（只读自动执行只限工作区内的路径）"
                )
            }
            guard ShellDirect.argv(for: segments) != nil else {
                return ShellEvaluation(
                    verdict: .write,
                    note: "只读命令缺少固定可执行路径（不能绕过 shell 直接执行），改为确认"
                )
            }
            return ShellEvaluation(verdict: .read)
        }

        // lexical == .write：补一句人话原因给确认卡
        var note: String?
        if parsed.hasSubstitution {
            note = "命令含替换语法（$() / 反引号 / 进程替换），不自动执行，请确认"
        } else if let outside = firstOutside {
            note = "读了工作区外的路径：\(outside.path)（只读自动执行只限工作区内的路径）"
        }
        return ShellEvaluation(verdict: .write, note: note)
    }

    /// 只读命令的直接执行 argv（每段首项换绝对路径）；不是纯只读或缺少固定路径返回 nil。
    public static func readOnlyPipeline(for command: String) -> [[String]]? {
        let parsed = tokenize(command)
        let segments = parsed.segments.filter { !$0.isEmpty }
        guard isPlainlyRead(parsed, segments: segments, command: command) else { return nil }
        return ShellDirect.argv(for: segments)
    }

    private static func classify(_ command: String, depth: Int) -> ShellVerdict {
        let parsed = tokenize(command)
        let segments = parsed.segments.filter { !$0.isEmpty }
        guard !segments.isEmpty else { return .write }

        // 1. sudo / doas 一律拒：逐段 + 参数串 + 替换内容
        if let privileged = privilegedName(segments: segments, parsed: parsed, command: command) {
            return .denied(reason: privileged)
        }
        // 2. 嵌套命令（sh -c / eval 参数串）：递归取最坏
        if depth < 4 {
            for nested in nestedCommands(segments) {
                let verdict = classify(nested, depth: depth + 1)
                switch verdict {
                case .denied, .irreversible:
                    return verdict
                default:
                    break
                }
            }
        }
        // 3. 不可逆：逐段 + 非纯只读时的参数后缀（env / xargs 等包装）+ 替换内容
        if segments.contains(where: isIrreversible) {
            return .irreversible
        }
        let plainlyRead = isPlainlyRead(parsed, segments: segments, command: command)
        if !plainlyRead {
            for segment in segments where segment.count > 1 {
                for index in 1..<segment.count where isIrreversible(Array(segment[index...])) {
                    return .irreversible
                }
            }
        }
        if parsed.hasSubstitution {
            for group in rawWordGroups(command) {
                for index in group.indices where isIrreversible(Array(group[index...])) {
                    return .irreversible
                }
            }
        }
        // 4. 只读：无重定向、无替换 / 展开、每段都在白名单、严格组整串无 $ / 反引号
        if plainlyRead { return .read }
        // 5. 其余一律 write + confirm
        return .write
    }

    // MARK: - 判定

    private static func commandName(_ token: String) -> String {
        let base = (token as NSString).lastPathComponent
        return base.lowercased()
    }

    private static func isPlainlyRead(_ parsed: Parsed, segments: [[String]], command: String) -> Bool {
        guard !parsed.hasRedirection, !parsed.hasSubstitution, !parsed.hasUnsupportedExpansion else {
            return false
        }
        guard segments.allSatisfy(isReadSegment) else { return false }
        for segment in segments {
            let base = commandName(segment[0])
            if strictRawCommands.contains(base), command.contains("$") || command.contains("`") {
                return false
            }
        }
        return true
    }

    private static func isPrivileged(_ token: String) -> Bool {
        let base = commandName(token)
        return base == "sudo" || base == "doas"
    }

    private static func isAssignment(_ token: String) -> Bool {
        guard let eq = token.firstIndex(of: "="), eq != token.startIndex else { return false }
        let name = token[..<eq]
        return !name.isEmpty && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
            && !name.first!.isNumber
    }

    /// 段内（含 env / xargs 等包装与前置变量赋值）的提权命令名。
    private static func leadingPrivilege(_ tokens: [String]) -> String? {
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if isAssignment(token) {
                index += 1
                continue
            }
            let base = commandName(token)
            if base == "sudo" || base == "doas" { return base }
            if commandWrappers.contains(base) {
                index += 1
                while index < tokens.count
                        && (tokens[index].hasPrefix("-") || isAssignment(tokens[index])) {
                    index += 1
                }
                continue
            }
            return nil
        }
        return nil
    }

    private static func privilegedName(segments: [[String]], parsed: Parsed, command: String) -> String? {
        for segment in segments {
            if isPrivileged(segment[0]) { return commandName(segment[0]) }
            if let name = leadingPrivilege(segment) { return name }
        }
        // 替换内容 / 非纯只读：扫原始整串里的隐藏命令（引号内消息文本不算命令组）
        if !isPlainlyRead(parsed, segments: segments, command: command) || parsed.hasSubstitution {
            for group in rawWordGroups(command) {
                if let name = leadingPrivilege(group) { return name }
            }
        }
        return nil
    }

    /// `sh -c "..."` / `bash -lc "..."` / `eval "..."` 的嵌套命令串。
    private static func nestedCommands(_ segments: [[String]]) -> [String] {
        var result: [String] = []
        for segment in segments {
            guard let first = segment.first else { continue }
            let base = commandName(first)
            let args = Array(segment.dropFirst())
            if base == "eval" {
                let joined = args.joined(separator: " ")
                if !joined.isEmpty { result.append(joined) }
                continue
            }
            guard shellWrapperCommands.contains(base) else { continue }
            var index = 0
            while index < args.count {
                let arg = args[index]
                if arg == "-c" || (arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.count > 1 && arg.contains("c")) {
                    if index + 1 < args.count { result.append(args[index + 1]) }
                    break
                }
                index += 1
            }
        }
        return result
    }

    /// 原始整串的「命令组」：按分隔符 / 替换符切组、空白切词（引号内普通文本不算新组）。
    private static func rawWordGroups(_ command: String) -> [[String]] {
        var groups: [[String]] = []
        var current: [String] = []
        var token = ""
        func flushToken() {
            if !token.isEmpty {
                current.append(token)
                token = ""
            }
        }
        func flushGroup() {
            flushToken()
            if !current.isEmpty {
                groups.append(current)
                current = []
            }
        }
        for ch in command {
            switch ch {
            case " ", "\t", "\r", "\n":
                flushToken()
            case ";", "&", "|", "(", ")", "`", "$":
                flushGroup()
            default:
                token.append(ch)
            }
        }
        flushGroup()
        return groups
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
        // 只读只认裸命令名（带路径的命令按 write 处理，避免 `./ls` 之类绕过固定路径表）
        guard !first.contains("/") else { return false }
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
        case "sort":
            // -o / --output 会写文件，不能算只读
            return !args.contains {
                ($0.hasPrefix("-o") && !$0.hasPrefix("--")) || $0 == "--output" || $0.hasPrefix("--output=")
            }
        case "uniq":
            // 第二个位置参数是输出文件，会写盘
            return simplePositionals(command: "uniq", args: args).count <= 1
        case "rg":
            // `--pre` / `--pre-glob` 会让 rg 执行外部命令（`COMMAND PATH`），不能自动只读（H1）
            return !args.contains { arg in
                arg == "--pre" || arg.hasPrefix("--pre=")
                    || arg == "--pre-glob" || arg.hasPrefix("--pre-glob=")
            }
        case "git":
            guard let sub = args.first else { return false }
            let rest = Array(args.dropFirst())
            switch sub {
            case "status", "rev-parse":
                return true
            case "diff", "log", "show":
                // `--output` 写文件；`--ext-diff` / `--textconv` 执行外部 diff / 过滤器；
                // `--no-index` 越过仓库读任意路径（H2 / H3）
                let banned: Set<String> = ["--output", "--ext-diff", "--textconv", "--no-index"]
                return !rest.contains { arg in
                    banned.contains(arg) || arg.hasPrefix("--output=")
                }
            case "branch":
                // 只认列分支的读标志；位置参数会建分支（`git branch <名>`），变更 / 编辑标志同样不放行（H3）
                let readOnlyFlags: Set<String> = [
                    "-a", "-r", "-v", "-vv", "-l", "--all", "--remotes", "--verbose",
                    "--list", "--show-current", "--no-color", "--no-column",
                ]
                return rest.allSatisfy { readOnlyFlags.contains($0) }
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

    // MARK: - 路径参数抽取（只读 PathGate 用）

    private static func pathArguments(command: String, args: [String]) -> [String] {
        switch command {
        case "pwd", "date", "which", "echo", "printf", "tr", "swift":
            return []
        case "grep":
            return grepLikePaths(args) { option in
                ["-m", "-A", "-B", "-C", "--max-count", "--after-context", "--before-context",
                 "--context", "--include", "--exclude", "--exclude-dir", "--binary-files",
                 "--label", "-d", "-D"].contains(option)
            }
        case "rg":
            return grepLikePaths(args) { option in
                ["-m", "-A", "-B", "-C", "-t", "-T", "-g", "-r", "--max-count",
                 "--after-context", "--before-context", "--context", "--type", "--type-not",
                 "--glob", "--replace", "--max-depth", "--maxdepth", "--threads", "-j",
                 "-E", "--encoding", "--pre", "--pre-glob"].contains(option)
            }
        case "find":
            var paths: [String] = []
            var index = 0
            while index < args.count {
                let arg = args[index]
                if arg.hasPrefix("-") || arg == "!" || arg == "(" || arg == ")" || arg == "," { break }
                paths.append(arg)
                index += 1
            }
            while index < args.count {
                let arg = args[index]
                if ["-newer", "-anewer", "-cnewer"].contains(arg), index + 1 < args.count {
                    paths.append(args[index + 1])
                    index += 2
                    continue
                }
                index += 1
            }
            return paths
        case "git":
            var paths: [String] = []
            var index = 0
            var afterDoubleDash = false
            while index < args.count {
                let arg = args[index]
                if afterDoubleDash {
                    paths.append(arg)
                    index += 1
                    continue
                }
                if arg == "--" {
                    afterDoubleDash = true
                    index += 1
                    continue
                }
                if arg == "-C" || arg == "--git-dir" || arg == "--work-tree" {
                    if index + 1 < args.count { paths.append(args[index + 1]) }
                    index += 2
                    continue
                }
                if arg.hasPrefix("-C"), arg.count > 2 {
                    paths.append(String(arg.dropFirst(2)))
                    index += 1
                    continue
                }
                if arg.hasPrefix("--git-dir=") {
                    paths.append(String(arg.dropFirst("--git-dir=".count)))
                    index += 1
                    continue
                }
                if arg.hasPrefix("--work-tree=") {
                    paths.append(String(arg.dropFirst("--work-tree=".count)))
                    index += 1
                    continue
                }
                if arg == "-c" {
                    index += 2
                    continue
                }
                index += 1
            }
            return paths
        case "file":
            var paths: [String] = []
            var index = 0
            var afterDoubleDash = false
            while index < args.count {
                let arg = args[index]
                if afterDoubleDash {
                    paths.append(arg)
                    index += 1
                    continue
                }
                if arg == "--" {
                    afterDoubleDash = true
                    index += 1
                    continue
                }
                if arg == "-f" || arg == "-m" {
                    if index + 1 < args.count { paths.append(args[index + 1]) }
                    index += 2
                    continue
                }
                if arg.hasPrefix("-"), arg != "-" {
                    if optionTakesSeparateValue(command: "file", arg: arg), !arg.contains("=") {
                        index += 2
                    } else {
                        index += 1
                    }
                    continue
                }
                paths.append(arg)
                index += 1
            }
            return paths
        default:
            return simplePositionals(command: command, args: args)
        }
    }

    private static func grepLikePaths(_ args: [String], optionTakesValue: (String) -> Bool) -> [String] {
        var paths: [String] = []
        var hasPattern = false
        var index = 0
        var afterDoubleDash = false
        while index < args.count {
            let arg = args[index]
            if afterDoubleDash {
                paths.append(arg)
                index += 1
                continue
            }
            if arg == "--" {
                afterDoubleDash = true
                index += 1
                continue
            }
            if arg == "-" {
                index += 1
                continue
            }
            if arg.hasPrefix("-") {
                if arg == "-e" || arg == "--regexp" {
                    hasPattern = true
                    index += 2
                    continue
                }
                if arg.hasPrefix("--regexp=") || (arg.hasPrefix("-e") && arg.count > 2) {
                    hasPattern = true
                    index += 1
                    continue
                }
                if arg == "-f" || arg == "--file" {
                    if index + 1 < args.count { paths.append(args[index + 1]) }
                    hasPattern = true
                    index += 2
                    continue
                }
                if arg.hasPrefix("--file=") {
                    paths.append(String(arg.dropFirst("--file=".count)))
                    hasPattern = true
                    index += 1
                    continue
                }
                if arg.hasPrefix("-f"), arg.count > 2, !arg.hasPrefix("--") {
                    paths.append(String(arg.dropFirst(2)))
                    hasPattern = true
                    index += 1
                    continue
                }
                if optionTakesValue(arg) {
                    index += arg.contains("=") ? 1 : 2
                    continue
                }
                index += 1
                continue
            }
            if !hasPattern {
                hasPattern = true
                index += 1
                continue
            }
            paths.append(arg)
            index += 1
        }
        return paths
    }

    private static func simplePositionals(command: String, args: [String]) -> [String] {
        var result: [String] = []
        var index = 0
        var afterDoubleDash = false
        while index < args.count {
            let arg = args[index]
            if afterDoubleDash {
                result.append(arg)
                index += 1
                continue
            }
            if arg == "--" {
                afterDoubleDash = true
                index += 1
                continue
            }
            if arg == "-" {
                index += 1
                continue
            }
            if arg.hasPrefix("-") {
                if optionTakesSeparateValue(command: command, arg: arg), !arg.contains("=") {
                    index += 2
                } else {
                    index += 1
                }
                continue
            }
            result.append(arg)
            index += 1
        }
        return result
    }

    private static func optionTakesSeparateValue(command: String, arg: String) -> Bool {
        switch command {
        case "head", "tail":
            return ["-n", "-c", "--lines", "--bytes"].contains(arg)
        case "cut":
            return ["-d", "-f", "-b", "-c", "--delimiter", "--fields", "--bytes",
                    "--characters", "--output-delimiter"].contains(arg)
        case "sort":
            return ["-k", "-t", "-S", "-T", "-o", "--key", "--field-separator",
                    "--buffer-size", "--temporary-directory", "--output"].contains(arg)
        case "uniq":
            return ["-f", "-s", "-w", "--skip-fields", "--skip-chars", "--check-chars"].contains(arg)
        case "ls":
            return ["-w", "-T", "-I", "--width", "--tabsize", "--ignore", "--format",
                    "--sort", "--time"].contains(arg)
        case "stat":
            return ["-f", "-t", "--format"].contains(arg)
        case "file":
            return ["-F", "-e", "-P", "--separator", "--exclude", "--files-from"].contains(arg)
        case "grep", "rg":
            return false
        default:
            return false
        }
    }

    // MARK: - 词法切分

    struct Parsed: Equatable {
        var segments: [[String]]
        var hasRedirection: Bool
        /// 未加引号（或双引号内生效）的 `$(` / 反引号 / `${` / `<(` / `>(`
        var hasSubstitution: Bool = false
        /// shell 展开（`$` 环境变量、`~`、通配符、`{`）：只读 argv 直执行不自动做
        var hasUnsupportedExpansion: Bool = false
    }

    /// 简单 shell 词法：按未加引号的 `;` / `&&` / `||` / `|` / 换行切段；引号与反斜杠保留字面；
    /// 未加引号的 `>` / `>>` / `<` 记重定向（命令永远不算只读）。
    /// P9.1：同时记录替换语法与未支持展开（只读不再自动）。
    static func tokenize(_ command: String) -> Parsed {
        var segments: [[String]] = []
        var current: [String] = []
        var token = ""
        var hasToken = false
        var quote: Character?
        var hasRedirection = false
        var hasSubstitution = false
        var hasUnsupportedExpansion = false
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
                if q == "\"" {
                    if ch == "\\" && i + 1 < chars.count {
                        i += 1
                        token.append(chars[i])
                        hasToken = true
                    } else if ch == "`" {
                        hasSubstitution = true
                        hasUnsupportedExpansion = true
                        token.append(ch)
                        hasToken = true
                    } else if ch == "$" {
                        let next = i + 1 < chars.count ? chars[i + 1] : nil
                        if next == "(" || next == "{" { hasSubstitution = true }
                        hasUnsupportedExpansion = true
                        token.append(ch)
                        hasToken = true
                    } else if ch == q {
                        quote = nil
                    } else {
                        token.append(ch)
                        hasToken = true
                    }
                } else {
                    if ch == q {
                        quote = nil
                    } else {
                        token.append(ch)
                        hasToken = true
                    }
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
            case "$":
                let next = i + 1 < chars.count ? chars[i + 1] : nil
                if next == "(" || next == "{" { hasSubstitution = true }
                hasUnsupportedExpansion = true
                token.append(ch)
                hasToken = true
            case "`":
                hasSubstitution = true
                hasUnsupportedExpansion = true
                token.append(ch)
                hasToken = true
            case "~", "*", "?", "[", "{":
                hasUnsupportedExpansion = true
                token.append(ch)
                hasToken = true
            case " ", "\t", "\r":
                flushToken()
            case "\n", ";":
                flushSegment()
            case "&", "|":
                if i + 1 < chars.count && chars[i + 1] == ch { i += 1 }
                flushSegment()
            case ">":
                hasRedirection = true
                if i + 1 < chars.count && chars[i + 1] == "(" { hasSubstitution = true }
                flushToken()
                if i + 1 < chars.count && chars[i + 1] == ">" { i += 1 }
                if i + 1 < chars.count && chars[i + 1] == "&" {
                    i += 1
                    if i + 1 < chars.count && chars[i + 1].isNumber { i += 1 }
                }
            case "<":
                hasRedirection = true
                if i + 1 < chars.count && chars[i + 1] == "(" { hasSubstitution = true }
                flushToken()
            default:
                token.append(ch)
                hasToken = true
            }
            i += 1
        }
        flushSegment()
        return Parsed(
            segments: segments,
            hasRedirection: hasRedirection,
            hasSubstitution: hasSubstitution,
            hasUnsupportedExpansion: hasUnsupportedExpansion
        )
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

/// 跑一条命令（默认 `/bin/zsh -lc`）或只读 argv 直执行，独立进程组，超时 / 取消杀整组（SIGTERM → 5 s → SIGKILL）；输出上限截断。
///
/// P8：`spawnPrefix` 非空时用它作可执行文件与前置参数（例如 `["/usr/bin/sandbox-exec", "-f", profile]`，
/// 随后仍接 `/bin/zsh -lc <command>`）；`shouldCancel` 每 5 ms 轮询一次，命中即杀整组。
/// P9.1：`runArgv` 直接 `posix_spawn` 绝对路径 argv（不经 shell），多段按管道连接。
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
        let executablePath = spawnPrefix.first ?? "/bin/zsh"
        let argvStrings = spawnPrefix.isEmpty
            ? ["/bin/zsh", "-lc", command]
            : spawnPrefix + ["/bin/zsh", "-lc", command]
        return runStages(
            [(executable: executablePath, argv: argvStrings)],
            cwd: cwd, timeout: timeout, maxOutputBytes: maxOutputBytes,
            environment: environment, onSpawn: onSpawn, shouldCancel: shouldCancel,
            nullStdin: false
        )
    }

    /// 只读直执行的最小环境（M1）：不继承 App 的 `GIT_*` / `RIPGREP_*` / `PAGER` / `DYLD_*` 等，
    /// 避免只读命令被外部环境变量带偏（`RIPGREP_CONFIG_PATH`、`GIT_EXTERNAL_DIFF`、`GIT_PAGER` 等）。
    static func readOnlyEnvironment(
        process: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env: [String: String] = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        env["HOME"] = process["HOME"] ?? NSHomeDirectory()
        env["LANG"] = process["LANG"] ?? "en_US.UTF-8"
        for key in ["TZ", "USER", "LOGNAME", "TMPDIR"] {
            if let value = process[key] { env[key] = value }
        }
        return env
    }

    /// 只读直接执行：每段 `argv[0]` 必须是绝对路径，多段用管道依次连接（不经 shell）。
    /// 未显式传 `environment` 时使用最小环境（见 `readOnlyEnvironment`），不继承 App 环境。
    public static func runArgv(
        _ segments: [[String]],
        cwd: URL,
        timeout: TimeInterval,
        maxOutputBytes: Int = 65_536,
        environment: [String: String]? = nil,
        onSpawn: (@Sendable (pid_t) -> Void)? = nil,
        shouldCancel: (@Sendable () -> Bool)? = nil
    ) -> ShellResult {
        guard !segments.isEmpty, segments.allSatisfy({ !$0.isEmpty && $0[0].hasPrefix("/") }) else {
            return ShellResult(exitCode: -1, stdout: "", stderr: "参数错误：argv 必须是绝对路径命令", timedOut: false)
        }
        let stages = segments.map { (executable: $0[0], argv: $0) }
        return runStages(
            stages, cwd: cwd, timeout: timeout, maxOutputBytes: maxOutputBytes,
            environment: environment ?? readOnlyEnvironment(),
            onSpawn: onSpawn, shouldCancel: shouldCancel, nullStdin: true
        )
    }

    private static func runStages(
        _ stages: [(executable: String, argv: [String])],
        cwd: URL,
        timeout: TimeInterval,
        maxOutputBytes: Int,
        environment: [String: String]?,
        onSpawn: (@Sendable (pid_t) -> Void)?,
        shouldCancel: (@Sendable () -> Bool)?,
        nullStdin: Bool
    ) -> ShellResult {
        guard !stages.isEmpty else {
            return ShellResult(exitCode: -1, stdout: "", stderr: "无法启动命令（空参数）", timedOut: false)
        }
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0, pipe(&errPipe) == 0 else {
            return ShellResult(exitCode: -1, stdout: "", stderr: "无法创建管道", timedOut: false)
        }
        var interPipes: [[Int32]] = []
        var pipesOK = true
        for _ in 0..<max(0, stages.count - 1) {
            var pair: [Int32] = [-1, -1]
            if pipe(&pair) != 0 {
                pipesOK = false
                break
            }
            interPipes.append(pair)
        }
        let devNull: Int32 = (nullStdin || stages.count > 1) ? open("/dev/null", O_RDONLY) : -1
        if !pipesOK || ((nullStdin || stages.count > 1) && devNull < 0) {
            close(outPipe[0]); close(outPipe[1])
            close(errPipe[0]); close(errPipe[1])
            interPipes.forEach { close($0[0]); close($0[1]) }
            if devNull >= 0 { close(devNull) }
            return ShellResult(exitCode: -1, stdout: "", stderr: "无法创建管道", timedOut: false)
        }
        var allFDs: [Int32] = [outPipe[0], outPipe[1], errPipe[0], errPipe[1]]
        for pair in interPipes {
            allFDs.append(pair[0])
            allFDs.append(pair[1])
        }
        if devNull >= 0 { allFDs.append(devNull) }

        let envStrings = (environment ?? ProcessInfo.processInfo.environment).map { "\($0.key)=\($0.value)" }
        let envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer { envp.forEach { if let pointer = $0 { free(pointer) } } }

        var pids: [pid_t] = []
        for (index, stage) in stages.enumerated() {
            let stdinFd: Int32 = index == 0 ? devNull : interPipes[index - 1][0]
            let stdoutFd: Int32 = index == stages.count - 1 ? outPipe[1] : interPipes[index][1]
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            if stdinFd >= 0 { posix_spawn_file_actions_adddup2(&actions, stdinFd, STDIN_FILENO) }
            posix_spawn_file_actions_adddup2(&actions, stdoutFd, STDOUT_FILENO)
            posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO)
            for fd in allFDs where fd > STDERR_FILENO {
                posix_spawn_file_actions_addclose(&actions, fd)
            }
            posix_spawn_file_actions_addchdir_np(&actions, cwd.path)

            var attr: posix_spawnattr_t?
            posix_spawnattr_init(&attr)
            defer { posix_spawnattr_destroy(&attr) }
            posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
            posix_spawnattr_setpgroup(&attr, 0)

            let argv: [UnsafeMutablePointer<CChar>?] = stage.argv.map { strdup($0) } + [nil]
            defer { argv.forEach { if let pointer = $0 { free(pointer) } } }
            var pid: pid_t = 0
            let rc: Int32 = argv.withUnsafeBufferPointer { argvBuf in
                envp.withUnsafeBufferPointer { envBuf in
                    posix_spawn(&pid, stage.executable, &actions, &attr, argvBuf.baseAddress, envBuf.baseAddress)
                }
            }
            guard rc == 0 else {
                for spawned in pids {
                    kill(-spawned, SIGKILL)
                    kill(spawned, SIGKILL)
                    var status: Int32 = 0
                    _ = waitpid(spawned, &status, 0)
                }
                close(outPipe[0]); close(outPipe[1])
                close(errPipe[0]); close(errPipe[1])
                interPipes.forEach { close($0[0]); close($0[1]) }
                if devNull >= 0 { close(devNull) }
                return ShellResult(
                    exitCode: -1, stdout: "", stderr: "无法启动命令（posix_spawn \(rc)）", timedOut: false
                )
            }
            pids.append(pid)
            onSpawn?(pid)
        }
        close(outPipe[1])
        close(errPipe[1])
        for pair in interPipes {
            close(pair[0])
            close(pair[1])
        }
        if devNull >= 0 { close(devNull) }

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

        var statuses: [pid_t: Int32] = [:]
        var pending = pids
        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false
        var cancelled = false
        while !pending.isEmpty {
            var still: [pid_t] = []
            for pid in pending {
                var status: Int32 = 0
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid || waited < 0 {
                    statuses[pid] = status
                } else {
                    still.append(pid)
                }
            }
            pending = still
            if pending.isEmpty { break }
            let cancelHit = shouldCancel?() == true
            if cancelHit || Date() >= deadline {
                if cancelHit { cancelled = true } else { timedOut = true }
                for pid in pending {
                    var status: Int32 = 0
                    terminateGroup(pid: pid, status: &status)
                    statuses[pid] = status
                }
                pending.removeAll()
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
        let lastStatus = pids.last.flatMap { statuses[$0] } ?? 0
        let exitCode: Int32 = timedOut ? 124 : (cancelled ? 130 : Self.exitCode(from: lastStatus))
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
