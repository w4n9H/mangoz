import XCTest
import Darwin
@testable import MangoZCore

/// P8.1：`WorkSandbox`（SBPL profile 文本 / 环境白名单 / profile 落盘 / shell 启动 / 真实沙箱边界）。
final class WorkSandboxTests: XCTestCase {
    private var base: URL!
    private var worktree: URL!
    private var taskTmp: URL!
    private var mainGitDir: URL!
    private var home: URL!
    private var paths: WorkSandboxPaths!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory
            .appending(path: "mangoz-sandbox-\(UUID().uuidString)", directoryHint: .isDirectory)
        worktree = base.appending(path: "worktree", directoryHint: .isDirectory)
        taskTmp = base.appending(path: "tmp/wt_1a2b", directoryHint: .isDirectory)
        mainGitDir = base.appending(path: "mainrepo/.git", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        let dirs: [URL] = [worktree, taskTmp, mainGitDir, home]
        for dir in dirs {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        paths = WorkSandboxPaths(
            taskID: "wt_1a2b", worktree: worktree, taskTmp: taskTmp, mainGitDir: mainGitDir, home: home
        )
    }

    override func tearDownWithError() throws {
        if let base { try? fm.removeItem(at: base) }
    }

    /// POSIX realpath（测试断言用，确认 profile 里同时有 /var 别名与 /private/var 真实路径）。
    private func canonical(_ url: URL) -> String {
        if let pointer = realpath(url.path, nil) {
            defer { free(pointer) }
            return String(cString: pointer)
        }
        return url.standardizedFileURL.path
    }

    func testProfileTextGrantsOnlyTaskPathsAndDeniesSecrets() {
        let text = WorkSandbox.profileText(paths)
        XCTAssertTrue(text.hasPrefix("(version 1)"))
        XCTAssertTrue(text.contains("(allow default)"))
        XCTAssertTrue(text.contains("(deny file-write*)"))
        XCTAssertTrue(text.contains("(allow file-write*"))

        // Foundation 的 resolvingSymlinksInPath() 不展开 /var，这里用 realpath 取内核看到的真实路径
        let canonicalBase = canonical(base)
        let rawRoot = worktree.standardizedFileURL.path
        let root = canonicalBase + "/worktree"
        let rawTmp = taskTmp.standardizedFileURL.path
        let tmp = canonicalBase + "/tmp/wt_1a2b"
        let git = canonicalBase + "/mainrepo/.git"
        let rawHome = home.standardizedFileURL.path
        let resolvedHome = canonicalBase + "/home"
        // 允许路径：别名（/var/...）与内核真实路径（/private/var/...）两种写法都要在
        // （Seatbelt 按内核路径匹配，见 profileText 注释）
        for path in Set([rawRoot, root]) {
            XCTAssertTrue(text.contains("(subpath \"\(path)\")"), "允许写 worktree：\(path)")
        }
        for path in Set([rawTmp, tmp]) {
            XCTAssertTrue(text.contains("(subpath \"\(path)\")"), "允许写任务 TMPDIR：\(path)")
        }
        XCTAssertTrue(text.contains("(subpath \"\(git)/worktrees/wt_1a2b\")"))
        XCTAssertTrue(text.contains("(subpath \"\(git)/objects\")"))
        XCTAssertTrue(text.contains("(subpath \"\(git)/refs/heads/mangoz\")"))
        XCTAssertTrue(text.contains("(subpath \"\(git)/logs/refs/heads/mangoz\")"))
        XCTAssertTrue(text.contains("(literal \"/dev/null\")"))
        // deny 同时覆盖未解析别名（/var/...）与解析后路径（/private/var/...），不能只写一种
        let denyLine = text.split(separator: "\n").first { $0.contains("(deny file-read*") }
        XCTAssertNotNil(denyLine)
        for path in Set([rawHome, resolvedHome]) {
            XCTAssertTrue(denyLine?.contains("(subpath \"\(path)/.mangoz\")") == true, "禁读 .mangoz：\(path)")
            XCTAssertTrue(denyLine?.contains("(subpath \"\(path)/.ssh\")") == true, "禁读 .ssh：\(path)")
        }
        let allowReadLine = text.split(separator: "\n").first { $0.contains("(allow file-read*") }
        XCTAssertNotNil(allowReadLine)
        for path in Set([rawRoot, root, rawTmp, tmp]) {
            XCTAssertTrue(allowReadLine?.contains("(subpath \"\(path)\")") == true, "允许读：\(path)")
        }
        // 不能把整个 home / 主仓库根 / 磁盘根放行成可写
        XCTAssertFalse(text.contains("(allow file-write* (subpath \"\(resolvedHome)\"))"))
        XCTAssertFalse(text.contains("(allow file-write* (subpath \"\(root)/..\"))"))
    }

    func testEnvironmentWhitelist() {
        let baseEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "HOME": "/Users/example",
            "USER": "example",
            "LOGNAME": "example",
            "LANG": "zh_CN.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "TZ": "Asia/Shanghai",
            "MINIMAX_API_KEY": "sk-secret",
            "DEEPSEEK_API_KEY": "sk-deep",
            "ANTHROPIC_API_KEY": "sk-ant",
            "AWS_SECRET_ACCESS_KEY": "aws",
            "MANGOZ_HOME": "/Users/example/.mangoz",
        ]
        let env = WorkSandbox.environment(for: paths, base: baseEnv)
        XCTAssertEqual(env["PATH"], "/usr/bin:/bin")
        XCTAssertEqual(env["HOME"], "/Users/example")
        XCTAssertEqual(env["USER"], "example")
        XCTAssertEqual(env["LOGNAME"], "example")
        XCTAssertEqual(env["LANG"], "zh_CN.UTF-8")
        XCTAssertEqual(env["LC_ALL"], "en_US.UTF-8")
        XCTAssertEqual(env["TZ"], "Asia/Shanghai")
        XCTAssertEqual(env["TERM"], "dumb")
        XCTAssertEqual(env["TMPDIR"], taskTmp.path)
        XCTAssertEqual(env["TMP"], taskTmp.path)
        XCTAssertEqual(env["TEMP"], taskTmp.path)
        XCTAssertEqual(env["MANGOZ_WORKER"], "1")
        XCTAssertEqual(env["MANGOZ_TASK_ID"], "wt_1a2b")
        XCTAssertEqual(env["MANGOZ_WORKTREE"], worktree.path)
        XCTAssertEqual(env["GIT_TERMINAL_PROMPT"], "0")
        XCTAssertEqual(env["MANGOZ_ALLOW_PUSH"], "0")
        for key in ["MINIMAX_API_KEY", "DEEPSEEK_API_KEY", "ANTHROPIC_API_KEY", "AWS_SECRET_ACCESS_KEY", "MANGOZ_HOME"] {
            XCTAssertNil(env[key], "白名单外变量不得传入：\(key)")
        }
    }

    func testWriteProfileCreatesTaskTmpAndProfile() throws {
        let profileURL = base.appending(path: "sandbox/wt_1a2b.sb")
        try WorkSandbox.writeProfile(paths, to: profileURL)
        XCTAssertTrue(fm.fileExists(atPath: profileURL.path))
        XCTAssertEqual(try String(contentsOf: profileURL, encoding: .utf8), WorkSandbox.profileText(paths))
        var isDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: taskTmp.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: profileURL.deletingLastPathComponent().path), ["wt_1a2b.sb"])
    }

    func testRunShellUnsandboxedRunsInWorktreeWithWhitelistedEnv() {
        let result = WorkSandbox.runShell(
            command: "pwd; echo ok > inside.txt; echo \"worker=$MANGOZ_WORKER task=$MANGOZ_TASK_ID\"; echo \"tmp=$TMPDIR\"; echo \"secret=${MINIMAX_API_KEY:-unset}\"",
            paths: paths,
            profileURL: nil,
            sandboxed: false,
            timeout: 10
        )
        XCTAssertFalse(result.timedOut)
        XCTAssertFalse(result.cancelled)
        XCTAssertEqual(result.exitCode, 0, "stderr=\(result.stderr)")
        XCTAssertTrue(result.stdout.contains(worktree.resolvingSymlinksInPath().path), "stdout=\(result.stdout)")
        XCTAssertTrue(result.stdout.contains("worker=1 task=wt_1a2b"))
        XCTAssertTrue(result.stdout.contains("tmp=\(taskTmp.path)"))
        XCTAssertTrue(result.stdout.contains("secret=unset"), "不传模型 key")
        XCTAssertTrue(fm.fileExists(atPath: worktree.appending(path: "inside.txt").path))
    }

    func testRunShellSandboxedWithoutProfileFailsClosed() {
        let result = WorkSandbox.runShell(
            command: "echo hi", paths: paths, profileURL: nil, sandboxed: true, timeout: 5
        )
        XCTAssertEqual(result.exitCode, -1)
        XCTAssertTrue(result.stderr.contains("沙箱未就绪"), "stderr=\(result.stderr)")
        XCTAssertFalse(fm.fileExists(atPath: worktree.appending(path: "inside.txt").path))
    }

    func testRunShellCancellationTerminatesProcessGroup() {
        let start = Date()
        let result = WorkSandbox.runShell(
            command: "sleep 5",
            paths: paths,
            profileURL: nil,
            sandboxed: false,
            timeout: 30,
            shouldCancel: { Date().timeIntervalSince(start) > 0.3 }
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertTrue(result.cancelled)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.exitCode, 130)
        XCTAssertLessThan(elapsed, 4.0, "取消应尽快杀掉整个进程组")
    }

    func testRunShellTimeoutKillsCommand() {
        let start = Date()
        let result = WorkSandbox.runShell(
            command: "sleep 5", paths: paths, profileURL: nil, sandboxed: false, timeout: 0.3
        )
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.exitCode, 124)
        XCTAssertLessThan(Date().timeIntervalSince(start), 4.0)
    }

    func testSandboxProbeReportsStatus() {
        let status = SandboxProbe.check()
        if status.available {
            XCTAssertEqual(status.summary, "可用")
            XCTAssertNil(status.reason)
        } else {
            XCTAssertTrue(status.summary.hasPrefix("不可用"))
            XCTAssertFalse((status.reason ?? "").isEmpty, "不可用必须带原因")
        }
    }

    /// 真实 `sandbox-exec` 边界（本机环境不支持嵌套沙箱时 skip；App 本体 / 普通终端可跑）。
    func testRealSandboxBoundariesWhenAvailable() throws {
        let status = SandboxProbe.check()
        try XCTSkipUnless(status.available, "本机 sandbox-exec 不可用：\(status.reason ?? "未知原因")")

        let profileURL = base.appending(path: "sandbox/wt_1a2b.sb")
        try WorkSandbox.writeProfile(paths, to: profileURL)
        // 放两个敏感文件：~/.mangoz 账本与 ~/.ssh 私钥
        try fm.createDirectory(at: home.appending(path: ".mangoz"), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appending(path: ".ssh"), withIntermediateDirectories: true)
        try "ledger-secret".write(to: home.appending(path: ".mangoz/ledger.jsonl"), atomically: true, encoding: .utf8)
        try "ssh-secret".write(to: home.appending(path: ".ssh/id_ed25519"), atomically: true, encoding: .utf8)
        let outside = base.appending(path: "outside.txt")

        func run(_ command: String) -> ShellResult {
            WorkSandbox.runShell(
                command: command, paths: paths, profileURL: profileURL, sandboxed: true, timeout: 15
            )
        }

        // worktree 内写 / git add / commit 成功
        let inside = run("echo hi > inside.txt && git init -q && git config user.email t@e.com && git config user.name t && git add inside.txt && git commit -q -m init && cat inside.txt")
        XCTAssertEqual(inside.exitCode, 0, "stderr=\(inside.stderr)")
        XCTAssertTrue(inside.stdout.contains("hi"))

        // 越界写：home、主仓库根、任意父子目录全部被拒
        XCTAssertNotEqual(run("echo x > \(outside.path)").exitCode, 0, "worktree 外写应被拒")
        XCTAssertFalse(fm.fileExists(atPath: outside.path))
        XCTAssertNotEqual(run("echo x > \(home.path)/mangoz-sandbox-test.txt").exitCode, 0)
        XCTAssertFalse(fm.fileExists(atPath: home.appending(path: "mangoz-sandbox-test.txt").path))

        // 读 ~/.mangoz 与 ~/.ssh 被拒
        let ledger = run("cat \(home.path)/.mangoz/ledger.jsonl")
        XCTAssertNotEqual(ledger.exitCode, 0)
        XCTAssertFalse(ledger.stdout.contains("ledger-secret"))
        let ssh = run("cat \(home.path)/.ssh/id_ed25519")
        XCTAssertNotEqual(ssh.exitCode, 0)
        XCTAssertFalse(ssh.stdout.contains("ssh-secret"))
    }
}
