import Foundation

/// 工作台 git 操作错误。
public enum WorktreeError: Error, Equatable, CustomStringConvertible {
    case notARepository(String)
    case worktreeExists(String)
    case gitFailed(String)
    case mergeConflict([String])

    public var description: String {
        switch self {
        case .notARepository(let path):
            return "`\(path)` 不是 git 仓库"
        case .worktreeExists(let path):
            return "已存在同名 worktree 或分支：`\(path)`"
        case .gitFailed(let message):
            return "git 失败：\(message)"
        case .mergeConflict(let files):
            return files.isEmpty ? "合并有冲突" : "合并有冲突：\(files.joined(separator: ", "))"
        }
    }
}

/// `git merge-tree --write-tree` 干跑结果（P8 §6：合并前判冲突，冲突不动主分支）。
public struct MergeDryRun: Equatable, Sendable {
    public var targetBranch: String
    public var sourceBranch: String
    public var hasConflicts: Bool
    public var conflictFiles: [String]

    public init(targetBranch: String, sourceBranch: String, hasConflicts: Bool, conflictFiles: [String] = []) {
        self.targetBranch = targetBranch
        self.sourceBranch = sourceBranch
        self.hasConflicts = hasConflicts
        self.conflictFiles = conflictFiles
    }
}

/// 一个任务的 worktree / 分支 / diff / 合并操作（P8 §6）。
///
/// 路径：worktree = `~/.mangoz/worktrees/<repo_slug>/<task_id>`；分支 = `mangoz/<task_id>`；
/// 基线 = 派活时 `git rev-parse HEAD`。MangoZ 对主仓库只跑只读 git（`rev-parse` / `worktree list` / `merge-tree`），
/// 写只作用在 worktree 路径与 `mangoz/*` 分支上；**代码里没有任何 push 调用**。
public struct WorktreeManager: Sendable {
    public static let gitExecutable = "/usr/bin/git"

    public let repo: URL
    public let worktreesRoot: URL

    public init(repo: URL, worktreesRoot: URL) {
        self.repo = repo.standardizedFileURL
        self.worktreesRoot = worktreesRoot.standardizedFileURL
    }

    // MARK: - 路径与命名

    public func branchName(taskID: String) -> String {
        "mangoz/\(taskID)"
    }

    /// `<仓库目录名>-<4 位路径哈希>`（稳定；同名仓库不撞目录）。
    public var repoSlug: String {
        let rawName = repo.lastPathComponent
        let cleaned = String(rawName.map { ch -> Character in
            if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == "." { return ch }
            return "-"
        })
        let name = cleaned.isEmpty ? "repo" : cleaned
        return "\(name)-\(String(format: "%04x", Self.pathHash(repo.path) & 0xffff))"
    }

    public func worktreePath(taskID: String) -> URL {
        worktreesRoot
            .appending(path: repoSlug, directoryHint: .isDirectory)
            .appending(path: taskID, directoryHint: .isDirectory)
    }

    /// 任务专属 TMPDIR：`~/.mangoz/workbench/tmp/<task_id>`（由调用方传入 workbench tmp 根）。
    public static func taskTmpPath(workbenchTmpRoot: URL, taskID: String) -> URL {
        workbenchTmpRoot.appending(path: taskID, directoryHint: .isDirectory)
    }

    // MARK: - 只读探测

    public func isGitRepository() -> Bool {
        guard let result = try? launchGit(["rev-parse", "--git-dir"], cwd: repo) else { return false }
        return result.exitCode == 0
    }

    /// 当前 HEAD 的 commit（基线）。不是 git 仓库 / 没有 commit → 抛错。
    public func baselineSHA() throws -> String {
        let result = try launchGit(["rev-parse", "HEAD"], cwd: repo)
        guard result.exitCode == 0 else {
            let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorktreeError.notARepository(stderr.isEmpty ? repo.path : stderr)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 当前分支名（detached 时返回 `HEAD`）。
    public func currentBranch() throws -> String {
        let result = try launchGit(["rev-parse", "--abbrev-ref", "HEAD"], cwd: repo)
        guard result.exitCode == 0 else {
            throw WorktreeError.notARepository(repo.path)
        }
        let branch = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty else { throw WorktreeError.notARepository(repo.path) }
        return branch
    }

    /// 主仓库 `.git` 公共目录（`git rev-parse --git-common-dir` 的绝对真路径）。
    public func gitCommonDir() throws -> URL {
        let result = try launchGit(["rev-parse", "--git-common-dir"], cwd: repo)
        guard result.exitCode == 0 else {
            throw WorktreeError.notARepository(repo.path)
        }
        let raw = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let url: URL
        if raw.hasPrefix("/") {
            url = URL(fileURLWithPath: raw, isDirectory: true)
        } else {
            url = repo.appending(path: raw, directoryHint: .isDirectory)
        }
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// 装上 `mangoz-push-guard` pre-push hook（P8 §6）：若已有用户自己的 pre-push hook（不含标记）不覆盖、返回 false；
    /// 已装过 / 新装成功返回 true。失败不抛（返回 false，不影响建任务）。
    ///
    /// hook 在 `MANGOZ_ALLOW_PUSH != "1"` 时拒绝 push（第二层保险；第一层是沙箱写白名单 + 不传 push 权限）。
    public func installPushGuard() -> Bool {
        guard let gitDir = try? gitCommonDir() else { return false }
        let hooks = gitDir.appending(path: "hooks", directoryHint: .isDirectory)
        let hook = hooks.appending(path: "pre-push")
        let fm = FileManager.default
        if fm.fileExists(atPath: hook.path) {
            let existing = (try? String(contentsOf: hook, encoding: .utf8)) ?? ""
            guard existing.contains(Self.pushGuardMarker) else { return false }
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
            return true
        }
        let script = """
        #!/bin/sh
        # \(Self.pushGuardMarker)（P8 §6：工作台 worker 不自动 push）
        if [ "$MANGOZ_ALLOW_PUSH" != "1" ]; then
          echo "mangoz-push-guard: 禁止 push（未设置 MANGOZ_ALLOW_PUSH=1）" >&2
          exit 1
        fi
        exit 0

        """
        do {
            try fm.createDirectory(at: hooks, withIntermediateDirectories: true)
            try script.write(to: hook, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
            return true
        } catch {
            return false
        }
    }

    public static let pushGuardMarker = "mangoz-push-guard"

    /// git 短暂锁冲突（同仓库并发 git 操作：`index.lock` / `Unable to create … lock` / `another git process`）。
    public static func isGitLockConflict(_ error: Error) -> Bool {
        guard case WorktreeError.gitFailed(let message) = error else { return false }
        return isGitLockMessage(message)
    }

    public static func isGitLockMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("index.lock")
            || lower.contains("unable to create")
            || lower.contains("another git process")
            || lower.contains("could not lock")
            || lower.contains("file exists") && lower.contains(".lock")
    }

    // MARK: - 建 / 删

    /// 建一个任务 worktree（分支 `mangoz/<task_id>`，基线默认当前 HEAD）；返回 worktree 路径。
    @discardableResult
    public func add(taskID: String, baseline: String? = nil) throws -> URL {
        let path = worktreePath(taskID: taskID)
        let branch = branchName(taskID: taskID)
        let fm = FileManager.default
        if fm.fileExists(atPath: path.path) {
            throw WorktreeError.worktreeExists(path.path)
        }
        let branchExists = try launchGit(
            ["show-ref", "--verify", "--quiet", "refs/heads/\(branch)"], cwd: repo
        ).exitCode == 0
        if branchExists {
            throw WorktreeError.worktreeExists(branch)
        }
        let base = try baseline ?? baselineSHA()
        try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let result = try launchGit(
            ["worktree", "add", path.path, "-b", branch, base], cwd: repo
        )
        guard result.exitCode == 0 else {
            throw WorktreeError.gitFailed(Self.describe(["worktree", "add"], result))
        }
        return path
    }

    /// 删 worktree（`--force`，保留分支；分支由 `deleteBranch` 另删）。
    public func remove(taskID: String) throws {
        let path = worktreePath(taskID: taskID)
        let result = try launchGit(["worktree", "remove", "--force", path.path], cwd: repo)
        if result.exitCode != 0 {
            // 目录已被手工删掉时 `worktree remove` 会失败 → prune 掉登记即可
            _ = try launchGit(["worktree", "prune"], cwd: repo)
            if FileManager.default.fileExists(atPath: path.path) {
                throw WorktreeError.gitFailed(Self.describe(["worktree", "remove"], result))
            }
        }
    }

    /// 删任务分支（`branch -D`；本来就不存在算成功）。
    public func deleteBranch(taskID: String) throws {
        let branch = branchName(taskID: taskID)
        let result = try launchGit(["branch", "-D", branch], cwd: repo)
        if result.exitCode != 0 {
            let exists = try launchGit(
                ["show-ref", "--verify", "--quiet", "refs/heads/\(branch)"], cwd: repo
            ).exitCode == 0
            if exists {
                throw WorktreeError.gitFailed(Self.describe(["branch", "-D"], result))
            }
        }
    }

    /// 丢弃：先清 worktree（不再被 checkout 后分支才删得掉），再删分支。
    public func discard(taskID: String) throws {
        try remove(taskID: taskID)
        try deleteBranch(taskID: taskID)
    }

    /// 把 worktree 里未提交的改动提交到任务分支（`git add -A` + `git commit`）；本来干净返回 false。
    ///
    /// worker 正常结束与合并前各调一次（worker 自己漏了 commit 时兜底；没漏就是 no-op）。
    @discardableResult
    public func commitPendingChanges(taskID: String, message: String? = nil) throws -> Bool {
        let path = worktreePath(taskID: taskID)
        guard FileManager.default.fileExists(atPath: path.path) else { return false }
        let status = try launchGit(["status", "--porcelain"], cwd: path)
        guard status.exitCode == 0 else {
            throw WorktreeError.gitFailed(Self.describe(["status", "--porcelain"], status))
        }
        guard !status.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let add = try launchGit(["add", "-A", "."], cwd: path)
        guard add.exitCode == 0 else {
            throw WorktreeError.gitFailed(Self.describe(["add", "-A"], add))
        }
        let text = message?.isEmpty == false ? message! : "mangoz: \(taskID) 改动"
        var commit = try launchGit(["commit", "-m", text], cwd: path)
        if commit.exitCode != 0, Self.looksLikeMissingIdentity(commit) {
            commit = try launchGit(
                [
                    "-c", "user.name=MangoZ Worker",
                    "-c", "user.email=mangoz@localhost",
                    "commit", "-m", text,
                ],
                cwd: path
            )
        }
        guard commit.exitCode == 0 else {
            throw WorktreeError.gitFailed(Self.describe(["commit"], commit))
        }
        return true
    }

    private static func looksLikeMissingIdentity(_ result: GitResult) -> Bool {
        let text = (result.stdout + "\n" + result.stderr).lowercased()
        return text.contains("please tell me who you are")
            || text.contains("author identity unknown")
            || text.contains("unable to auto-detect email address")
            || text.contains("user.email")
            || text.contains("user.name")
    }

    // MARK: - diff

    /// 任务相对基线 commit 的 diff 摘要（未跟踪新文件先 `git add -N .` 记意图位，只动索引意图不改内容）。
    public func diffSummary(worktree: URL, baseline: String) throws -> DiffSummary {
        _ = try launchGit(["add", "-N", "."], cwd: worktree)
        let numstat = try launchGit(["diff", "--numstat", baseline], cwd: worktree)
        let diff = try launchGit(
            ["diff", "-U3", "--no-color", "--no-ext-diff", baseline], cwd: worktree
        )
        guard numstat.exitCode == 0, diff.exitCode == 0 else {
            throw WorktreeError.gitFailed(
                Self.describe(["diff"], numstat.exitCode != 0 ? numstat : diff)
            )
        }
        return DiffSummary.parse(numstat: numstat.stdout, diff: diff.stdout)
    }

    /// 改动文件路径列表（按字母序）。
    public func changedFiles(worktree: URL, baseline: String) throws -> [String] {
        try diffSummary(worktree: worktree, baseline: baseline).changedPaths.sorted()
    }

    // MARK: - 合并

    /// 干跑：把 `mangoz/<task_id>` 合到目标分支（默认当前分支）看有没有冲突；**不改任何东西**。
    public func mergeDryRun(taskID: String, targetBranch: String? = nil) throws -> MergeDryRun {
        let source = branchName(taskID: taskID)
        let target = try targetBranch ?? currentBranch()
        let result = try launchGit(
            ["merge-tree", "--write-tree", "--name-only", target, source], cwd: repo
        )
        if result.exitCode == 0 {
            return MergeDryRun(targetBranch: target, sourceBranch: source, hasConflicts: false)
        }
        let files = Self.parseMergeTreeConflicts(result.stdout)
            + Self.parseConflictMessages(result.stdout + "\n" + result.stderr)
        if result.exitCode == 1 {
            return MergeDryRun(
                targetBranch: target,
                sourceBranch: source,
                hasConflicts: true,
                conflictFiles: Self.uniquePreservingOrder(files)
            )
        }
        throw WorktreeError.gitFailed(Self.describe(["merge-tree"], result))
    }

    /// 执行合并：`git -C <主仓库> merge --no-ff mangoz/<task_id>`（永不 push）；有冲突就 abort 并抛 `mergeConflict`。
    /// 返回合并后主分支 HEAD 的 commit sha（`merge_commit`）。
    @discardableResult
    public func merge(taskID: String, message: String? = nil) throws -> String {
        // 兜底：worker 漏了 commit 时把 worktree 里未提交的改动先提交到任务分支（本来干净则 no-op）
        _ = try commitPendingChanges(taskID: taskID)
        let dryRun = try mergeDryRun(taskID: taskID)
        if dryRun.hasConflicts {
            throw WorktreeError.mergeConflict(dryRun.conflictFiles)
        }
        let source = branchName(taskID: taskID)
        let text = (message?.isEmpty == false) ? message! : "Merge \(source) into \(dryRun.targetBranch)"
        let result = try launchGit(["merge", "--no-ff", source, "-m", text], cwd: repo)
        guard result.exitCode == 0 else {
            let files = Self.uniquePreservingOrder(
                Self.parseConflictMessages(result.stdout + "\n" + result.stderr)
            )
            _ = try launchGit(["merge", "--abort"], cwd: repo)
            if !files.isEmpty { throw WorktreeError.mergeConflict(files) }
            throw WorktreeError.gitFailed(Self.describe(["merge"], result))
        }
        return try baselineSHA()
    }

    // MARK: - 解析

    /// `git merge-tree --write-tree --name-only` 失败输出：首行 tree oid，随后（首个空行前）是冲突文件名。
    static func parseMergeTreeConflicts(_ output: String) -> [String] {
        var lines = output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !lines.isEmpty else { return [] }
        lines.removeFirst() // tree oid
        var files: [String] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { break }
            files.append(trimmed)
        }
        return files
    }

    /// `CONFLICT (content): Merge conflict in <file>` / `CONFLICT (modify/delete): <file> deleted in …` 等。
    static func parseConflictMessages(_ output: String) -> [String] {
        var files: [String] = []
        for rawLine in output.split(separator: "\n") {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("CONFLICT ") else { continue }
            if let range = line.range(of: "Merge conflict in ") {
                files.append(String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces))
            } else if let range = line.range(of: "): ") {
                let rest = String(line[range.upperBound...])
                let name = rest.split(separator: " ").first.map(String.init) ?? ""
                if !name.isEmpty { files.append(name) }
            }
        }
        return files
    }

    private static func uniquePreservingOrder(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for value in values where !value.isEmpty {
            if seen.insert(value).inserted { out.append(value) }
        }
        return out
    }

    private static func describe(_ arguments: [String], _ result: GitResult) -> String {
        let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = stderr.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        let command = "git " + arguments.joined(separator: " ")
        return line.isEmpty ? "\(command) 退出码 \(result.exitCode)" : "\(command)（\(line)）"
    }

    // MARK: - git 子进程

    struct GitResult: Equatable, Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private func launchGit(_ arguments: [String], cwd: URL) throws -> GitResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.gitExecutable)
        process.arguments = arguments
        process.currentDirectoryURL = cwd
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        env["LANG"] = "C"
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        let state = OutputState()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            state.setOut(data)
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            state.setErr(data)
            group.leave()
        }
        do {
            try process.run()
        } catch {
            throw WorktreeError.gitFailed("无法启动 git：\(error.localizedDescription)")
        }
        group.wait()
        process.waitUntilExit()
        return GitResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: state.outData, as: UTF8.self),
            stderr: String(decoding: state.errData, as: UTF8.self)
        )
    }

    private final class OutputState: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data()
        private var err = Data()

        func setOut(_ data: Data) {
            lock.lock(); out = data; lock.unlock()
        }

        func setErr(_ data: Data) {
            lock.lock(); err = data; lock.unlock()
        }

        var outData: Data {
            lock.lock(); defer { lock.unlock() }; return out
        }

        var errData: Data {
            lock.lock(); defer { lock.unlock() }; return err
        }
    }

    private static func pathHash(_ path: String) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for byte in path.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return hash
    }
}
