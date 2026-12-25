import XCTest
@testable import MangoZCore

/// P8.1：`WorktreeManager`（临时真实 git 仓库：建 / 删 / diff / 合并 / 冲突 / 丢弃）。
final class WorktreeManagerTests: XCTestCase {
    private var base: URL!
    private var repo: URL!
    private var worktreesRoot: URL!
    private var manager: WorktreeManager!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory
            .appending(path: "mangoz-worktree-\(UUID().uuidString)", directoryHint: .isDirectory)
        repo = base.appending(path: "repo", directoryHint: .isDirectory)
        worktreesRoot = base.appending(path: "worktrees", directoryHint: .isDirectory)
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        try runGit(["init", "-q", "-b", "main"], in: repo)
        try runGit(["config", "user.email", "test@example.com"], in: repo)
        try runGit(["config", "user.name", "Test"], in: repo)
        try write("hello\n", to: repo.appending(path: "README.md"))
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "init"], in: repo)
        manager = WorktreeManager(repo: repo, worktreesRoot: worktreesRoot)
    }

    override func tearDownWithError() throws {
        if let base { try? fm.removeItem(at: base) }
    }

    // MARK: - 工具

    @discardableResult
    private func runGit(_ arguments: [String], in directory: URL) throws -> (code: Int32, out: String, err: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: WorktreeManager.gitExecutable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        process.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        let out = outPipe.fileHandleForReading.readDataToEndOfFile()
        let err = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(decoding: out, as: UTF8.self),
            String(decoding: err, as: UTF8.self)
        )
    }

    private func gitOK(_ arguments: [String], in directory: URL) {
        do {
            let result = try runGit(arguments, in: directory)
            XCTAssertEqual(result.code, 0, "git \(arguments.joined(separator: " ")) 失败：\(result.err)")
        } catch {
            XCTFail("git 启动失败：\(error)")
        }
    }

    private func write(_ text: String, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func read(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    private func branchExists(_ name: String) throws -> Bool {
        try runGit(["show-ref", "--verify", "--quiet", "refs/heads/\(name)"], in: repo).code == 0
    }

    private func headSHA(of directory: URL) throws -> String {
        try runGit(["rev-parse", "HEAD"], in: directory).out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func makeConflictingBranches() throws {
        // 基线加一个共享文件
        try write("base\n", to: repo.appending(path: "shared.txt"))
        gitOK(["add", "-A"], in: repo)
        gitOK(["commit", "-q", "-m", "add shared"], in: repo)

        let worktreeA = try manager.add(taskID: "wt_aaaa")
        let worktreeB = try manager.add(taskID: "wt_bbbb")
        try write("from-a\n", to: worktreeA.appending(path: "shared.txt"))
        XCTAssertTrue(try manager.commitPendingChanges(taskID: "wt_aaaa"))
        try write("from-b\n", to: worktreeB.appending(path: "shared.txt"))
        XCTAssertTrue(try manager.commitPendingChanges(taskID: "wt_bbbb"))
    }

    // MARK: - 命名与只读探测

    func testRepoSlugBranchAndPaths() {
        let slug = manager.repoSlug
        XCTAssertNotNil(slug.range(of: #"^repo-[0-9a-f]{4}$"#, options: .regularExpression), "slug=\(slug)")
        XCTAssertEqual(manager.repoSlug, slug, "同一仓库 slug 稳定")
        XCTAssertEqual(manager.branchName(taskID: "wt_1234"), "mangoz/wt_1234")
        XCTAssertEqual(
            manager.worktreePath(taskID: "wt_1234").path,
            worktreesRoot.appending(path: slug).appending(path: "wt_1234").path
        )
        XCTAssertEqual(
            WorktreeManager.taskTmpPath(workbenchTmpRoot: base.appending(path: "tmp"), taskID: "wt_1234").path,
            base.appending(path: "tmp").appending(path: "wt_1234").path
        )
        // 同名不同路径仓库不撞 slug
        let other = WorktreeManager(repo: base.appending(path: "elsewhere/repo"), worktreesRoot: worktreesRoot)
        XCTAssertNotEqual(other.repoSlug, slug)
        XCTAssertTrue(other.repoSlug.hasPrefix("repo-"))
    }

    func testReadOnlyProbes() throws {
        XCTAssertTrue(manager.isGitRepository())
        let baseline = try manager.baselineSHA()
        XCTAssertEqual(baseline.count, 40)
        XCTAssertEqual(try manager.currentBranch(), "main")
        let commonDir = try manager.gitCommonDir()
        XCTAssertEqual(
            commonDir.path,
            repo.appending(path: ".git").resolvingSymlinksInPath().path
        )
        XCTAssertEqual(try manager.baselineSHA(), baseline)

        let nonRepo = base.appending(path: "not-a-repo", directoryHint: .isDirectory)
        try fm.createDirectory(at: nonRepo, withIntermediateDirectories: true)
        let other = WorktreeManager(repo: nonRepo, worktreesRoot: worktreesRoot)
        XCTAssertFalse(other.isGitRepository())
        XCTAssertThrowsError(try other.baselineSHA())
        XCTAssertThrowsError(try other.currentBranch())
        XCTAssertThrowsError(try other.gitCommonDir())
    }

    // MARK: - 建 / 删 / 丢弃

    func testAddCreatesWorktreeOnTaskBranchFromBaseline() throws {
        let baseline = try manager.baselineSHA()
        let worktree = try manager.add(taskID: "wt_1111")
        XCTAssertEqual(worktree.path, manager.worktreePath(taskID: "wt_1111").path)
        var isDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: worktree.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
        XCTAssertEqual(try runGit(["rev-parse", "--abbrev-ref", "HEAD"], in: worktree).out
            .trimmingCharacters(in: .whitespacesAndNewlines), "mangoz/wt_1111")
        XCTAssertEqual(try headSHA(of: worktree), baseline)
        XCTAssertEqual(try read(worktree.appending(path: "README.md")), "hello\n")
        XCTAssertTrue(try branchExists("mangoz/wt_1111"))
        // 主工作区未被改动
        XCTAssertEqual(try runGit(["status", "--porcelain"], in: repo).out, "")
        XCTAssertEqual(try manager.currentBranch(), "main")

        XCTAssertThrowsError(try manager.add(taskID: "wt_1111")) { error in
            XCTAssertEqual(error as? WorktreeError, .worktreeExists(worktree.path))
        }
    }

    func testAddWithExplicitBaseline() throws {
        let first = try manager.baselineSHA()
        try write("second\n", to: repo.appending(path: "second.txt"))
        gitOK(["add", "-A"], in: repo)
        gitOK(["commit", "-q", "-m", "second"], in: repo)
        let second = try manager.baselineSHA()
        XCTAssertNotEqual(first, second)

        let worktree = try manager.add(taskID: "wt_2222", baseline: first)
        XCTAssertEqual(try headSHA(of: worktree), first)
        XCTAssertFalse(fm.fileExists(atPath: worktree.appending(path: "second.txt").path))
    }

    func testRemoveKeepsBranchAndDeleteBranchRemovesIt() throws {
        _ = try manager.add(taskID: "wt_3333")
        let worktree = manager.worktreePath(taskID: "wt_3333")
        try write("dirty\n", to: worktree.appending(path: "README.md"))
        try manager.remove(taskID: "wt_3333")
        XCTAssertFalse(fm.fileExists(atPath: worktree.path), "--force 删掉脏 worktree")
        XCTAssertTrue(try branchExists("mangoz/wt_3333"), "remove 保留分支")

        // 分支还在 → 同 taskID 不能再 add
        XCTAssertThrowsError(try manager.add(taskID: "wt_3333")) { error in
            XCTAssertEqual(error as? WorktreeError, .worktreeExists("mangoz/wt_3333"))
        }
        try manager.deleteBranch(taskID: "wt_3333")
        XCTAssertFalse(try branchExists("mangoz/wt_3333"))
        try manager.deleteBranch(taskID: "wt_3333") // 不存在算成功
    }

    func testDiscardRemovesWorktreeAndBranch() throws {
        _ = try manager.add(taskID: "wt_4444")
        let worktree = manager.worktreePath(taskID: "wt_4444")
        try write("x\n", to: worktree.appending(path: "x.txt"))
        try manager.discard(taskID: "wt_4444")
        XCTAssertFalse(fm.fileExists(atPath: worktree.path))
        XCTAssertFalse(try branchExists("mangoz/wt_4444"))
        XCTAssertEqual(try runGit(["worktree", "list"], in: repo).out.contains("wt_4444"), false)
        XCTAssertEqual(try manager.currentBranch(), "main")
    }

    // MARK: - diff

    func testDiffSummaryIncludesUntrackedNewFileAndModifiedFile() throws {
        _ = try manager.add(taskID: "wt_5555")
        let worktree = manager.worktreePath(taskID: "wt_5555")
        let baseline = try manager.baselineSHA()

        let empty = try manager.diffSummary(worktree: worktree, baseline: baseline)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(empty.statLine, "当前没有文件改动")

        try write("a\nb\n", to: worktree.appending(path: "new.txt"))
        try write("hello\nworld\n", to: worktree.appending(path: "README.md"))

        let summary = try manager.diffSummary(worktree: worktree, baseline: baseline)
        XCTAssertEqual(summary.filesChanged, 2)
        XCTAssertEqual(Set(summary.changedPaths), ["README.md", "new.txt"])
        XCTAssertEqual(summary.additions, 3)
        XCTAssertEqual(summary.deletions, 0)
        let newFile = try XCTUnwrap(summary.files.first { $0.path == "new.txt" })
        XCTAssertEqual(newFile.additions, 2)
        XCTAssertEqual(newFile.hunks.first?.lines, ["+a", "+b"])
        XCTAssertEqual(try manager.changedFiles(worktree: worktree, baseline: baseline), ["README.md", "new.txt"])

        // 主工作区仍然干净
        XCTAssertEqual(try runGit(["status", "--porcelain"], in: repo).out, "")
    }

    func testCommitPendingChangesCommitsOnceAndCleansWorktree() throws {
        _ = try manager.add(taskID: "wt_6666")
        let worktree = manager.worktreePath(taskID: "wt_6666")
        XCTAssertFalse(try manager.commitPendingChanges(taskID: "wt_6666"), "干净 worktree 是 no-op")

        try write("work\n", to: worktree.appending(path: "WORK.md"))
        XCTAssertTrue(try manager.commitPendingChanges(taskID: "wt_6666"))
        XCTAssertFalse(try manager.commitPendingChanges(taskID: "wt_6666"), "再调一次是 no-op")
        XCTAssertEqual(try runGit(["status", "--porcelain"], in: worktree).out, "")
        XCTAssertNotEqual(try headSHA(of: worktree), try manager.baselineSHA())
        let subject = try runGit(["log", "-1", "--pretty=%s"], in: worktree).out
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(subject, "mangoz: wt_6666 改动")

        // 不存在的 worktree → false
        XCTAssertFalse(try manager.commitPendingChanges(taskID: "wt_missing"))
    }

    // MARK: - 合并

    func testMergeDryRunAndMergeNoFF() throws {
        _ = try manager.add(taskID: "wt_7777")
        let worktree = manager.worktreePath(taskID: "wt_7777")
        try write("feature\n", to: worktree.appending(path: "feature.txt"))
        XCTAssertTrue(try manager.commitPendingChanges(taskID: "wt_7777", message: "加 feature"))
        let baseline = try manager.baselineSHA()

        let dryRun = try manager.mergeDryRun(taskID: "wt_7777")
        XCTAssertFalse(dryRun.hasConflicts)
        XCTAssertEqual(dryRun.targetBranch, "main")
        XCTAssertEqual(dryRun.sourceBranch, "mangoz/wt_7777")
        XCTAssertTrue(dryRun.conflictFiles.isEmpty)
        XCTAssertEqual(try headSHA(of: repo), baseline, "dry-run 不改主分支")

        let mergeCommit = try manager.merge(taskID: "wt_7777", message: "合并 wt_7777")
        XCTAssertNotEqual(mergeCommit, baseline)
        XCTAssertEqual(mergeCommit, try headSHA(of: repo))
        XCTAssertEqual(try read(repo.appending(path: "feature.txt")), "feature\n")
        XCTAssertEqual(
            try runGit(["log", "-1", "--pretty=%s"], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines),
            "合并 wt_7777"
        )
        let parents = try runGit(["rev-list", "--parents", "-n", "1", "HEAD"], in: repo).out
            .split(separator: " ").map(String.init)
        XCTAssertEqual(parents.count, 3, "--no-ff 合并提交有两个父提交")
        XCTAssertTrue(parents.contains(baseline))
        XCTAssertEqual(try runGit(["status", "--porcelain"], in: repo).out, "")
        XCTAssertTrue(fm.fileExists(atPath: manager.worktreePath(taskID: "wt_7777").path), "合并后 worktree 与分支保留")
        XCTAssertTrue(try branchExists("mangoz/wt_7777"))
    }

    func testMergeFallsBackToCommittingPendingWorktreeChanges() throws {
        _ = try manager.add(taskID: "wt_8888")
        let worktree = manager.worktreePath(taskID: "wt_8888")
        try write("uncommitted\n", to: worktree.appending(path: "WORK.md"))
        let baseline = try manager.baselineSHA()

        let mergeCommit = try manager.merge(taskID: "wt_8888")
        XCTAssertNotEqual(mergeCommit, baseline)
        XCTAssertEqual(try read(repo.appending(path: "WORK.md")), "uncommitted\n")
        XCTAssertEqual(try runGit(["status", "--porcelain"], in: worktree).out, "", "合并前已把未提交改动提交到任务分支")
    }

    func testMergeConflictAbortsAndMainStaysUntouched() throws {
        try makeConflictingBranches()
        let merged = try manager.merge(taskID: "wt_aaaa")
        XCTAssertEqual(try read(repo.appending(path: "shared.txt")), "from-a\n")

        let dryRun = try manager.mergeDryRun(taskID: "wt_bbbb")
        XCTAssertTrue(dryRun.hasConflicts)
        XCTAssertTrue(dryRun.conflictFiles.contains("shared.txt"), "冲突文件：\(dryRun.conflictFiles)")

        XCTAssertThrowsError(try manager.merge(taskID: "wt_bbbb")) { error in
            guard case WorktreeError.mergeConflict(let files)? = error as? WorktreeError else {
                return XCTFail("应抛 mergeConflict，实际：\(error)")
            }
            XCTAssertTrue(files.contains("shared.txt"))
        }
        XCTAssertEqual(try headSHA(of: repo), merged, "冲突后主分支 HEAD 不动")
        XCTAssertEqual(try read(repo.appending(path: "shared.txt")), "from-a\n")
        XCTAssertNotEqual(try runGit(["rev-parse", "-q", "--verify", "MERGE_HEAD"], in: repo).code, 0, "已 merge --abort")
        XCTAssertEqual(try runGit(["status", "--porcelain"], in: repo).out, "", "主工作区无冲突残留")
    }

    // MARK: - 防 push hook 与锁冲突识别

    func testInstallPushGuardCreatesExecutableHookAndIsIdempotent() throws {
        XCTAssertTrue(manager.installPushGuard())
        let hook = repo.appending(path: ".git/hooks/pre-push")
        let script = try read(hook)
        XCTAssertTrue(script.contains(WorktreeManager.pushGuardMarker))
        XCTAssertTrue(script.contains("MANGOZ_ALLOW_PUSH"))
        let attrs = try fm.attributesOfItem(atPath: hook.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o111, 0o111, "hook 必须可执行")
        XCTAssertTrue(manager.installPushGuard(), "已装过再调幂等返回 true")
        XCTAssertEqual(try read(hook), script)
    }

    func testInstallPushGuardDoesNotOverwriteUserHook() throws {
        let hook = repo.appending(path: ".git/hooks/pre-push")
        try write("#!/bin/sh\necho user-hook\n", to: hook)
        XCTAssertFalse(manager.installPushGuard(), "已有用户 hook 不覆盖、返回 false")
        XCTAssertEqual(try read(hook), "#!/bin/sh\necho user-hook\n")
    }

    func testGitLockMessageDetection() {
        XCTAssertTrue(WorktreeManager.isGitLockMessage("fatal: Unable to create '/tmp/repo/.git/index.lock': File exists."))
        XCTAssertTrue(WorktreeManager.isGitLockMessage(
            "fatal: Unable to create '/x/.git/index.lock': File exists.\n\nAnother git process seems to be running"
        ))
        XCTAssertTrue(WorktreeManager.isGitLockMessage("error: could not lock config file"))
        XCTAssertFalse(WorktreeManager.isGitLockMessage("fatal: not a git repository"))
        XCTAssertFalse(WorktreeManager.isGitLockMessage("fatal: pathspec 'x' did not match"))
        XCTAssertTrue(WorktreeManager.isGitLockConflict(
            WorktreeError.gitFailed("fatal: Unable to create '/x/index.lock': File exists.")
        ))
        XCTAssertFalse(WorktreeManager.isGitLockConflict(WorktreeError.gitFailed("fatal: bad revision")))
        XCTAssertFalse(WorktreeManager.isGitLockConflict(WorktreeError.mergeConflict(["a.txt"])))
    }

    func testMergeConflictWithMainAdvancedIndependently() throws {
        _ = try manager.add(taskID: "wt_9999")
        let worktree = manager.worktreePath(taskID: "wt_9999")
        try write("worker\n", to: worktree.appending(path: "README.md"))
        XCTAssertTrue(try manager.commitPendingChanges(taskID: "wt_9999"))

        // 主分支同时改同一文件并提交
        try write("main\n", to: repo.appending(path: "README.md"))
        gitOK(["add", "-A"], in: repo)
        gitOK(["commit", "-q", "-m", "main edit"], in: repo)
        let mainHead = try headSHA(of: repo)

        XCTAssertThrowsError(try manager.merge(taskID: "wt_9999")) { error in
            guard case WorktreeError.mergeConflict(let files)? = error as? WorktreeError else {
                return XCTFail("应抛 mergeConflict，实际：\(error)")
            }
            XCTAssertEqual(files, ["README.md"])
        }
        XCTAssertEqual(try headSHA(of: repo), mainHead)
        XCTAssertEqual(try read(repo.appending(path: "README.md")), "main\n")
    }
}
