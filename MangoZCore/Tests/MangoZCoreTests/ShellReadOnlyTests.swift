import XCTest
import MangoZKit
@testable import MangoZCore

/// P9.1：只读 shell 封洞——argv 直执行（不过 shell）、管道分段落、只读路径过 `PathGate`。
final class ShellReadOnlyTests: XCTestCase {
    private var base: URL!
    private var home: URL!
    private var work: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var projector: Projector!
    private var reader: LedgerReader!
    private var executor: ToolExecutor!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-shell-ro-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        work = base.appending(path: "work", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: work.appending(path: "sub", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appending(path: "Documents", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appending(path: ".ssh", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try Data("第一行\n第二行\n第三行\n".utf8).write(to: work.appending(path: "note.txt"))
        try Data("SECRET=1\n".utf8).write(to: work.appending(path: ".env"))
        try Data("out".utf8).write(to: home.appending(path: "Documents/out.md"))
        try Data("PRIVATE KEY".utf8).write(to: home.appending(path: ".ssh/id_rsa"))
        try fm.createSymbolicLink(
            at: work.appending(path: "link.txt"),
            withDestinationURL: home.appending(path: "Documents/out.md")
        )

        log = EventLog(directory: base.appending(path: "ledger", directoryHint: .isDirectory))
        writer = LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { "t_0001" }))
        projector = try Projector(databaseURL: base.appending(path: "db/mangoz.sqlite"))
        reader = LedgerReader(log: log)
        executor = ToolExecutor(
            writer: writer, reader: reader, projector: projector,
            clock: FixedClock(fixedDate),
            idGen: IDGen(turn: { "t_0001" }, entity: { $0 + "0000abcd" }),
            home: home, workspaceRoots: [work],
            deepSeekKeyProvider: { nil },
            webRetry: .immediate(), approvalTTL: 1800
        )
    }

    override func tearDownWithError() throws {
        projector?.close()
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func execute(_ command: String, cwd: String = ".", callID: String = "call_1") async throws -> ToolExecution {
        try await executor.execute(
            callID: callID, tool: "shell_run",
            arguments: .object(["command": .string(command), "cwd": .string(cwd)]),
            turn: "t_0001"
        )
    }

    // MARK: - 不经过 shell

    func testReadOnlyRunsDirectlyWithoutShell() async throws {
        // .zshenv 只有 zsh -lc 才会读；argv 直执行不该触发
        let marker = base.appending(path: "zshenv-hit")
        let zshenv = "touch '\(marker.path)'\n"
        try Data(zshenv.utf8).write(to: home.appending(path: ".zshenv"))

        let execution = try await execute("echo hello")
        XCTAssertEqual(execution.status, .ok, execution.message ?? "")
        XCTAssertTrue(execution.content.contains("hello"), execution.content)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: marker.path),
            "只读命令不能经过 zsh -lc（.zshenv 不该被执行）"
        )

        let all = try reader.readAll()
        let call = try XCTUnwrap(all.first { $0.type == .toolCall }.map { ToolCallPayload(json: $0.payload) })
        XCTAssertEqual(call.effect, .read)
        XCTAssertEqual(call.gate, .auto)
        XCTAssertTrue(try projector.approvals().isEmpty)

        // PATH 里注入同名 echo 也不该被调用（绝对路径直执行）
        let fakeBin = base.appending(path: "fakebin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        let pathMarker = base.appending(path: "path-hit")
        let fakeEcho = fakeBin.appending(path: "echo")
        try Data("#!/bin/sh\ntouch '\(pathMarker.path)'\necho fake\n".utf8).write(to: fakeEcho)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeEcho.path)
        let result = ShellRunner.runArgv(
            [["/bin/echo", "hello"]], cwd: work, timeout: 5,
            environment: ["PATH": fakeBin.path]
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.stdout.contains("hello"), result.stdout)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pathMarker.path), "不能按 PATH 找命令")
    }

    func testReadOnlyInsideWorkspaceAutoExecutes() async throws {
        let execution = try await execute("cat note.txt")
        XCTAssertEqual(execution.status, .ok, execution.message ?? "")
        XCTAssertTrue(execution.content.contains("第一行"), execution.content)
        XCTAssertTrue(execution.content.contains("第三行"), execution.content)
        XCTAssertTrue(try projector.approvals().isEmpty, "工作区内只读自动执行不出卡")
    }

    func testReadOnlyPipelineRunsEachStageDirectly() async throws {
        let execution = try await execute("cat note.txt | head -n 1")
        XCTAssertEqual(execution.status, .ok, execution.message ?? "")
        XCTAssertTrue(execution.content.contains("第一行"), execution.content)
        XCTAssertFalse(execution.content.contains("第二行"), "管道第二段应只收到第一段输出")
    }

    // MARK: - 只读路径闸

    func testReadOnlyPathOutsideWorkspaceNeedsConfirm() async throws {
        let execution = try await execute("cat /etc/hosts")
        XCTAssertEqual(execution.status, .pendingApproval)
        let approval = try XCTUnwrap(try projector.approvals().last)
        XCTAssertTrue(
            approval.preview.lines.contains { $0.contains("读了工作区外的路径") },
            "确认卡应说明读了工作区外的路径：\(approval.preview.lines)"
        )
        // 用 ~ 读写根外（非硬边界）同样降级确认
        let tilde = try await execute("cat ~/Documents/out.md", callID: "call_2")
        XCTAssertEqual(tilde.status, .pendingApproval)
        let tildeApproval = try XCTUnwrap(try projector.approvals().last)
        XCTAssertTrue(tildeApproval.preview.lines.contains { $0.contains("读了工作区外的路径") })
    }

    func testReadOnlySensitiveAndSymlinkDenied() async throws {
        let env = try await execute("cat .env", callID: "c_env")
        XCTAssertEqual(env.status, .denied)
        XCTAssertTrue(env.message?.contains("敏感文件") ?? false, env.message ?? "")

        let ssh = try await execute("cat ~/.ssh/id_rsa", callID: "c_ssh")
        XCTAssertEqual(ssh.status, .denied)
        XCTAssertTrue(ssh.message?.contains("敏感文件") ?? false, ssh.message ?? "")

        let link = try await execute("cat link.txt", callID: "c_link")
        XCTAssertEqual(link.status, .denied)
        XCTAssertTrue(link.message?.contains("符号链接") ?? false, link.message ?? "")

        XCTAssertTrue(try projector.approvals().isEmpty, "硬边界直接拒，不出确认卡")
    }

    func testSubstitutionSendsConfirmationCard() async throws {
        let execution = try await execute("echo $(id)")
        XCTAssertEqual(execution.status, .pendingApproval)
        let approval = try XCTUnwrap(try projector.approvals().last)
        XCTAssertTrue(
            approval.preview.lines.contains { $0.contains("替换语法") },
            "确认卡应说明替换语法：\(approval.preview.lines)"
        )
    }

    // MARK: - 白名单收紧与干净环境（2026-12-28 review：H1–H3 / M1）

    func testRgPreprocessorGoesThroughConfirmation() async throws {
        // 脚本与目标文件都在工作区内：若不收紧会被判只读自动执行（实测 `rg --pre /bin/sh` 会跑脚本）
        let marker = base.appending(path: "rg-pre-hit")
        try Data("#!/bin/sh\ntouch '\(marker.path)'\n".utf8)
            .write(to: work.appending(path: "step.txt"))
        let execution = try await execute("rg --pre /bin/sh PWNED step.txt")
        XCTAssertEqual(execution.status, .pendingApproval, execution.message ?? "")
        XCTAssertEqual(try projector.approvals().count, 1, "应收紧为确认卡")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "未批准不能执行预处理器")
    }

    func testGitReadOnlyBypassesGoThroughConfirmation() async throws {
        let noIndex = try await execute("git diff --no-index /etc/hosts note.txt", callID: "c_ni")
        XCTAssertEqual(noIndex.status, .pendingApproval, noIndex.message ?? "")
        let output = try await execute("git log --output /tmp/mangoz-review-should-not-exist -1", callID: "c_out")
        XCTAssertEqual(output.status, .pendingApproval, output.message ?? "")
        let branch = try await execute("git branch created-by-read", callID: "c_br")
        XCTAssertEqual(branch.status, .pendingApproval, branch.message ?? "")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: "/tmp/mangoz-review-should-not-exist"),
            "未批准不能写输出文件"
        )
        // 普通只读 git 仍自动执行：work 目录不是仓库，但也不该出卡（不追加 approval 事件）
        let approvalEventsBefore = try reader.readAll().filter { $0.type == .approval }.count
        let status = try await execute("git status", callID: "c_st")
        XCTAssertNotEqual(status.status, .pendingApproval, status.message ?? "")
        let approvalEventsAfter = try reader.readAll().filter { $0.type == .approval }.count
        XCTAssertEqual(approvalEventsAfter, approvalEventsBefore, "普通 git status 不出卡")
    }

    func testRunArgvUsesMinimalEnvironment() throws {
        let result = ShellRunner.runArgv([["/usr/bin/env"]], cwd: work, timeout: 5)
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        let lines = result.stdout.split(separator: "\n").map(String.init)
        XCTAssertTrue(lines.contains { $0.hasPrefix("PATH=/usr/bin:/bin:/usr/sbin:/sbin") }, result.stdout)
        XCTAssertTrue(lines.contains { $0.hasPrefix("HOME=") }, result.stdout)
        XCTAssertFalse(
            lines.contains { $0.hasPrefix("GIT_") || $0.hasPrefix("RIPGREP_") || $0.hasPrefix("DYLD_") },
            "只读直执行不能继承 App 环境：\(result.stdout)"
        )
    }
}
