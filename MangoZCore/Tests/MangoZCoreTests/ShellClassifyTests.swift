import XCTest
@testable import MangoZCore

/// P3.3：shell 分类（四档 effect）+ 子进程执行（超时杀进程 / 输出采集）。
final class ShellClassifyTests: XCTestCase {
    private var cwd: URL!

    override func setUpWithError() throws {
        cwd = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-shell-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let cwd { try? FileManager.default.removeItem(at: cwd) }
    }

    func testReadOnlyWhitelistIsRead() {
        let readCommands = [
            "ls -la", "ls", "cat README.md", "head -n 5 a.txt", "tail -n 5 a.txt",
            "wc -l a.txt", "pwd", "stat a.txt", "file a.txt", "date", "which swift",
            "echo hello", "printf '%s\\n' hi", "sort a.txt", "uniq a.txt", "cut -d: -f1 a.txt",
            "tr a-z A-Z", "cat README.md | head -5", "ls | grep swift | wc -l",
            "grep -rn foo .", "rg foo", "find . -name '*.swift'",
            "git status", "git diff --stat", "git log --oneline -5", "git show HEAD",
            "git branch", "git remote -v", "git rev-parse HEAD", "swift --version",
        ]
        for command in readCommands {
            XCTAssertEqual(ShellClassifier.classify(command), .read, "应判只读：\(command)")
        }
    }

    func testWriteCommandsNeedConfirm() {
        let writeCommands = [
            "npm install x", "pip install requests", "brew install jq", "curl https://example.com",
            "wget https://example.com/x", "git clone https://example.com/a.git", "git push",
            "echo hi > out.txt", "echo hi >> out.txt", "swift test --filter Foo",
            "python3 script.py", "cat a.txt | tee b.txt", "mv a.txt b.txt", "mkdir newdir",
            "git commit -m x", "find . -name x -delete", "find . -exec ls {} \\;",
            "sed -i '' s/a/b/ a.txt",
        ]
        for command in writeCommands {
            XCTAssertEqual(ShellClassifier.classify(command), .write, "应判 write：\(command)")
        }
    }

    func testIrreversiblePatterns() {
        let commands = [
            "rm -rf build", "rm -fr build", "rm -r -f build", "dd if=/dev/zero of=disk.img",
            "mkfs.ext4 /dev/disk9", "git push --force", "git push origin main --force-with-lease",
            "git reset --hard HEAD~1", "shutdown -h now", "reboot", "kill -9 123",
        ]
        for command in commands {
            XCTAssertEqual(ShellClassifier.classify(command), .irreversible, "应判不可逆：\(command)")
        }
    }

    func testSudoIsDeniedAndMixedPipelinesTakeWorst() {
        XCTAssertEqual(ShellClassifier.classify("sudo ls"), .denied(reason: "sudo"))
        XCTAssertEqual(ShellClassifier.classify("ls && sudo rm -rf /"), .denied(reason: "sudo"))
        XCTAssertEqual(ShellClassifier.classify("ls; rm -rf x"), .irreversible)
        XCTAssertEqual(ShellClassifier.classify("ls && npm install x"), .write)
        XCTAssertEqual(ShellClassifier.classify("   "), .write, "空命令按不认识处理 → confirm")
    }

    func testRunnerCapturesOutput() {
        let result = ShellRunner.run(command: "echo hello; echo err >&2", cwd: cwd, timeout: 5)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.stdout.contains("hello"), "stdout=\(result.stdout)")
        XCTAssertTrue(result.stderr.contains("err"), "stderr=\(result.stderr)")
    }

    func testRunnerTimeoutKillsProcessGroup() {
        let started = Date()
        let result = ShellRunner.run(command: "sleep 5", cwd: cwd, timeout: 0.3)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(elapsed, 3.0, "超时应尽快杀掉整个进程组")
    }
}
