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

    // MARK: - P9.1 只读封洞

    func testUnquotedSubstitutionDowngradesToWrite() {
        let commands = [
            "echo $(id)", "echo `id`", "echo ${HOME}", "cat <(ls)", "cat >(cat)",
            "grep -rn \"$(id)\" .", "ls $(pwd)",
        ]
        for command in commands {
            XCTAssertNotEqual(ShellClassifier.classify(command), .read, "替换语法不能自动只读：\(command)")
            XCTAssertEqual(ShellClassifier.classify(command), .write, "应为 write：\(command)")
        }
    }

    func testQuotedAndEscapedSubstitutionStayRead() {
        XCTAssertEqual(ShellClassifier.classify("echo '$(id)'"), .read)
        XCTAssertEqual(ShellClassifier.classify("echo \\$(id)"), .read)
        XCTAssertEqual(ShellClassifier.classify("echo \"\\$(id)\""), .read)
        XCTAssertEqual(ShellClassifier.classify("echo 'id`x`'"), .read)
    }

    func testRedirectionStillWrite() {
        XCTAssertEqual(ShellClassifier.classify("ls > out.txt"), .write)
        XCTAssertEqual(ShellClassifier.classify("cat a.txt >> b.txt"), .write)
    }

    func testSudoDoasWholeStringDenied() {
        XCTAssertEqual(ShellClassifier.classify("echo ok | sudo tee out.txt"), .denied(reason: "sudo"))
        XCTAssertEqual(ShellClassifier.classify("sudo -u root ls"), .denied(reason: "sudo"))
        XCTAssertEqual(ShellClassifier.classify("ls && doas cat x"), .denied(reason: "doas"))
        XCTAssertEqual(ShellClassifier.classify("sh -c \"sudo ls\""), .denied(reason: "sudo"))
        XCTAssertEqual(ShellClassifier.classify("echo $(sudo id)"), .denied(reason: "sudo"))
    }

    func testIrreversibleHiddenInArgumentStrings() {
        let commands = [
            "sh -c \"rm -rf build\"",
            "bash -c 'git push --force'",
            "env FOO=1 rm -rf x",
            "echo start ; rm -r -f x",
            "echo $(rm -rf /)",
        ]
        for command in commands {
            XCTAssertEqual(ShellClassifier.classify(command), .irreversible, "应判不可逆：\(command)")
        }
        XCTAssertEqual(ShellClassifier.classify("sh -c \"echo hi\""), .write, "普通 -c 仍只是确认")
        XCTAssertEqual(ShellClassifier.classify("echo 'rm -rf'"), .read, "只 print 字面量不算执行")
    }

    func testUnsupportedShellExpansionDowngradesRead() {
        let commands = ["ls *.swift", "cat ~/notes.txt", "echo $HOME", "ls {a,b}"]
        for command in commands {
            XCTAssertEqual(ShellClassifier.classify(command), .write, "shell 展开不自动执行：\(command)")
        }
        XCTAssertEqual(ShellClassifier.classify("grep '$HOME' file"), .write, "grep 组整串含 $ 不放行")
        XCTAssertEqual(ShellClassifier.classify("find . -name '*.swift'"), .read, "引号内通配符是字面量")
    }

    func testSortAndUniqOutputFormsAreNotRead() {
        XCTAssertEqual(ShellClassifier.classify("sort -o out.txt a.txt"), .write)
        XCTAssertEqual(ShellClassifier.classify("uniq a.txt b.txt"), .write)
        XCTAssertEqual(ShellClassifier.classify("sort a.txt"), .read)
        XCTAssertEqual(ShellClassifier.classify("uniq -c a.txt"), .read)
        XCTAssertEqual(ShellClassifier.classify("sort -k2 -t, a.txt"), .read)
    }

    // MARK: - 只读白名单收紧（2026-12-28 review：H1–H3 / M1）

    func testRgPreprocessorOptionIsNotRead() {
        let commands = [
            "rg --pre /bin/sh foo note.txt",
            "rg --pre=/bin/sh foo note.txt",
            "rg --pre-glob '*.txt' foo .",
            "rg --pre-glob=*.txt foo .",
        ]
        for command in commands {
            XCTAssertEqual(ShellClassifier.classify(command), .write, "rg 预处理器不能自动执行：\(command)")
        }
        XCTAssertEqual(ShellClassifier.classify("rg foo note.txt"), .read, "普通 rg 仍是只读")
        XCTAssertEqual(ShellClassifier.classify("rg --no-pre foo note.txt"), .read, "--no-pre 关闭预处理器仍只读")
    }

    func testGitReadOnlySubcommandsAreTightened() {
        let writeCommands = [
            "git diff --no-index /etc/hosts note.txt",
            "git diff --output=/tmp/out.txt",
            "git log --output /tmp/out.txt",
            "git show --ext-diff HEAD",
            "git show --textconv HEAD",
            "git branch new-branch",
            "git branch --edit-description",
            "git branch --set-upstream-to=origin/main",
        ]
        for command in writeCommands {
            XCTAssertEqual(ShellClassifier.classify(command), .write, "不能自动执行：\(command)")
        }
        let readCommands = [
            "git status", "git diff --stat", "git log --oneline -5", "git show HEAD",
            "git rev-parse HEAD", "git branch", "git branch -a", "git branch -vv",
            "git branch --show-current", "git remote -v",
        ]
        for command in readCommands {
            XCTAssertEqual(ShellClassifier.classify(command), .read, "仍应判只读：\(command)")
        }
    }

    func testReadOnlyEnvironmentExcludesInjectedKeys() {
        let env = ShellRunner.readOnlyEnvironment(process: [
            "HOME": "/Users/tester", "LANG": "zh_CN.UTF-8", "TZ": "Asia/Shanghai",
            "USER": "tester", "TMPDIR": "/tmp/",
            "RIPGREP_CONFIG_PATH": "/tmp/rg.conf", "GIT_EXTERNAL_DIFF": "/tmp/evil",
            "GIT_PAGER": "/tmp/pager", "PAGER": "/tmp/pager",
            "DYLD_INSERT_LIBRARIES": "/tmp/x.dylib",
        ])
        XCTAssertEqual(env["PATH"], "/usr/bin:/bin:/usr/sbin:/sbin")
        XCTAssertEqual(env["HOME"], "/Users/tester")
        XCTAssertEqual(env["LANG"], "zh_CN.UTF-8")
        XCTAssertEqual(env["TZ"], "Asia/Shanghai")
        XCTAssertEqual(env["USER"], "tester")
        XCTAssertEqual(env["TMPDIR"], "/tmp/")
        for key in ["RIPGREP_CONFIG_PATH", "GIT_EXTERNAL_DIFF", "GIT_PAGER", "PAGER", "DYLD_INSERT_LIBRARIES"] {
            XCTAssertNil(env[key], "最小环境不能带上 \(key)")
        }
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
