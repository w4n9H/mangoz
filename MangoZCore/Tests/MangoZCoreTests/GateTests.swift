import XCTest
import MangoZKit
@testable import MangoZCore

/// P3.3：闸门五问（查名字 → 校参数 → 定 effect → 过边界 → 按 effect 放行）+ 本地工具 + 账本事件。
final class GateTests: XCTestCase {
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
            .appending(path: "mangoz-gate-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        work = base.appending(path: "work", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: work.appending(path: "sub", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appending(path: "Documents", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appending(path: "Library", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try Data("第一行\n第二行\n第三行".utf8).write(to: work.appending(path: "note.txt"))
        try Data("hello grep".utf8).write(to: work.appending(path: "sub/other.txt"))
        try Data("out".utf8).write(to: home.appending(path: "Documents/out.md"))

        log = EventLog(directory: base.appending(path: "ledger", directoryHint: .isDirectory))
        writer = LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { "t_0001" }))
        projector = try Projector(databaseURL: base.appending(path: "db/mangoz.sqlite"))
        reader = LedgerReader(log: log)
        executor = makeExecutor()
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func makeExecutor(roots: [URL]? = nil, deepSeekKey: String? = nil) -> ToolExecutor {
        ToolExecutor(
            writer: writer, reader: reader, projector: projector,
            clock: FixedClock(fixedDate),
            idGen: IDGen(turn: { "t_0001" }, entity: { $0 + "0000abcd" }),
            home: home,
            workspaceRoots: roots ?? [work],
            deepSeekKeyProvider: { deepSeekKey },
            webRetry: .immediate(),
            approvalTTL: 1800
        )
    }

    private func execute(_ tool: String, _ args: JSONValue = .object([:]), callID: String = "call_1") async throws -> ToolExecution {
        try await executor.execute(callID: callID, tool: tool, arguments: args, turn: "t_0001")
    }

    private func events() throws -> [LedgerEvent] {
        try reader.readAll()
    }

    // MARK: - 读工具

    func testReadToolAutoAndRecordsEvents() async throws {
        let execution = try await execute("read", .object(["path": .string("note.txt")]))
        XCTAssertEqual(execution.status, .ok)
        XCTAssertTrue(execution.content.contains("1: 第一行"), execution.content)
        XCTAssertTrue(execution.content.contains("3: 第三行"), execution.content)
        XCTAssertTrue(execution.summary.contains("3 行"), execution.summary)
        XCTAssertFalse(execution.content.contains("<untrusted"), "落账原文不包壳")
        XCTAssertTrue(execution.modelContent.contains("<untrusted source=\"file\">"), execution.modelContent)
        XCTAssertTrue(execution.modelContent.contains("</untrusted>"))
        XCTAssertTrue(execution.modelContent.contains("第一行"))

        let all = try events()
        XCTAssertEqual(all.map(\.type), [.toolCall, .toolResult])
        XCTAssertEqual(all[0].source, .tool)
        let call = ToolCallPayload(json: all[0].payload)
        XCTAssertEqual(call.callID, "call_1")
        XCTAssertEqual(call.tool, "read")
        XCTAssertEqual(call.effect, .read)
        XCTAssertEqual(call.gate, .auto)
        let result = ToolResultPayload(json: all[1].payload)
        XCTAssertEqual(result.status, .ok)
        XCTAssertEqual(all[1].originSeq, all[0].seq, "tool_result.origin_seq = tool_call.seq")
        XCTAssertEqual(execution.callSeq, all[0].seq)
        XCTAssertEqual(execution.resultSeq, all[1].seq)
    }

    func testGlobAndGrepInsideWorkspace() async throws {
        let glob = try await execute("glob", .object(["path": .string("."), "pattern": .string("*.txt")]), callID: "c1")
        XCTAssertEqual(glob.status, .ok)
        XCTAssertTrue(glob.content.contains("note.txt"), glob.content)
        XCTAssertTrue(glob.content.contains("sub/other.txt"), glob.content)
        XCTAssertTrue(glob.summary.contains("2"), glob.summary)

        let ls = try await execute("glob", .object(["path": .string(".")]), callID: "c2")
        XCTAssertEqual(ls.status, .ok)
        XCTAssertTrue(ls.content.contains("sub/"), ls.content)

        let grep = try await execute("grep", .object(["pattern": .string("GREP"), "path": .string("."), "ignore_case": .bool(true)]), callID: "c3")
        XCTAssertEqual(grep.status, .ok)
        XCTAssertTrue(grep.content.contains("sub/other.txt:1: hello grep"), grep.content)
        XCTAssertTrue(grep.modelContent.contains("<untrusted source=\"file\">"))

        let miss = try await execute("grep", .object(["pattern": .string("zzz-not-there")]), callID: "c4")
        XCTAssertEqual(miss.status, .ok)
        XCTAssertTrue(miss.content.contains("没有命中"), miss.content)
    }

    // MARK: - 写工具

    func testWriteAndEditInsideWorkspaceAreAuto() async throws {
        let write = try await execute("write", .object(["path": .string("new.txt"), "content": .string("你好")]), callID: "c1")
        XCTAssertEqual(write.status, .ok, write.message ?? "")
        let data = try Data(contentsOf: work.appending(path: "new.txt"))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "你好")
        XCTAssertTrue(try events().allSatisfy { $0.type != .approval }, "区内写不应出卡")

        let edit = try await execute("edit", .object(["path": .string("new.txt"), "old": .string("你好"), "new": .string("再见")]), callID: "c2")
        XCTAssertEqual(edit.status, .ok, edit.message ?? "")
        XCTAssertEqual(try String(contentsOf: work.appending(path: "new.txt"), encoding: .utf8), "再见")

        let missing = try await execute("edit", .object(["path": .string("new.txt"), "old": .string("不存在"), "new": .string("x")]), callID: "c3")
        XCTAssertEqual(missing.status, .error)
        XCTAssertEqual(missing.errorKind, .toolFailed)
        XCTAssertTrue(missing.message?.contains("没找到") ?? false, missing.message ?? "")

        // 多行写 + 自动建父目录
        let deep = try await execute("write", .object(["path": .string("a/b/deep.txt"), "content": .string("深")]), callID: "c4")
        XCTAssertEqual(deep.status, .ok, deep.message ?? "")
        XCTAssertEqual(try String(contentsOf: work.appending(path: "a/b/deep.txt"), encoding: .utf8), "深")
    }

    func testEditRequiresUniqueOldText() async throws {
        _ = try await execute("write", .object(["path": .string("dup.txt"), "content": .string("aa aa")]), callID: "c1")
        let ambiguous = try await execute("edit", .object(["path": .string("dup.txt"), "old": .string("aa"), "new": .string("b")]), callID: "c2")
        XCTAssertEqual(ambiguous.status, .error)
        XCTAssertEqual(ambiguous.errorKind, .toolFailed)
        XCTAssertTrue(ambiguous.message?.contains("2 次") ?? false, ambiguous.message ?? "")
        XCTAssertEqual(try String(contentsOf: work.appending(path: "dup.txt"), encoding: .utf8), "aa aa", "失败不能改文件")
    }

    func testWriteOutsideWorkspaceNeedsApprovalWithoutSideEffect() async throws {
        let target = home.appending(path: "Documents/out.txt")
        let execution = try await execute("write", .object([
            "path": .string(target.path), "content": .string("出区写"),
        ]))
        XCTAssertEqual(execution.status, .pendingApproval)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), "出卡阶段绝不能落盘")
        let approvalID = try XCTUnwrap(execution.approvalID)
        XCTAssertTrue(approvalID.hasPrefix("appr_"))

        let all = try events()
        XCTAssertEqual(all.map(\.type), [.toolCall, .toolResult, .approval])
        let result = ToolResultPayload(json: all[1].payload)
        XCTAssertEqual(result.status, .pendingApproval)
        XCTAssertEqual(result.approval, approvalID)
        let approval = ApprovalPayload(json: all[2].payload)
        XCTAssertEqual(approval.id, approvalID)
        XCTAssertEqual(approval.callID, "call_1")
        XCTAssertEqual(approval.callSeq, all[0].seq)
        XCTAssertEqual(approval.tool, "write")
        XCTAssertEqual(approval.status, .requested)
        XCTAssertEqual(approval.preview.effect, "write")
        XCTAssertTrue(approval.preview.lines.contains { $0.contains(target.path) }, "\(approval.preview.lines)")
        XCTAssertEqual(
            approval.expiresAt,
            Timestamp.string(from: fixedDate.addingTimeInterval(1800))
        )
        let projected = try projector.approvals()
        XCTAssertEqual(projected.count, 1)
        XCTAssertEqual(projected.first?.status, "requested")
        XCTAssertEqual(projected.first?.requestedSeq, all[2].seq)
    }

    func testHardBoundaryDeniedHasNoSideEffect() async throws {
        // 敏感文件
        let env = work.appending(path: ".env")
        try Data("SECRET=1".utf8).write(to: env)
        let sensitive = try await execute("write", .object(["path": .string(".env"), "content": .string("SECRET=2")]), callID: "c1")
        XCTAssertEqual(sensitive.status, .denied)
        XCTAssertTrue(sensitive.message?.contains("敏感文件") ?? false, sensitive.message ?? "")
        XCTAssertEqual(try String(contentsOf: env, encoding: .utf8), "SECRET=1", "硬拒不能改文件")

        // ~/Library
        let libraryTarget = home.appending(path: "Library/evil.txt")
        let library = try await execute("write", .object(["path": .string(libraryTarget.path), "content": .string("x")]), callID: "c2")
        XCTAssertEqual(library.status, .denied)
        XCTAssertFalse(FileManager.default.fileExists(atPath: libraryTarget.path))

        // symlink 逃逸
        let outside = base.appending(path: "outside.txt")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: work.appending(path: "link.txt"), withDestinationURL: outside)
        let escape = try await execute("write", .object(["path": .string("link.txt"), "content": .string("bad")]), callID: "c3")
        XCTAssertEqual(escape.status, .denied)
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "outside")

        // 读根外
        let readOutside = try await execute("read", .object(["path": .string(home.appending(path: "Documents/out.md").path)]), callID: "c4")
        XCTAssertEqual(readOutside.status, .denied)
        XCTAssertTrue(readOutside.message?.contains("不在工作区") ?? false, readOutside.message ?? "")

        // 硬拒不出审批卡
        XCTAssertTrue(try projector.approvals().isEmpty, "硬边界拒绝不应出确认卡")
        let deniedResults = try events().filter { $0.type == .toolResult }.map { ToolResultPayload(json: $0.payload) }
        XCTAssertEqual(deniedResults.map(\.status), [.denied, .denied, .denied, .denied])
    }

    func testTrashAlwaysRequiresApprovalEvenInsideWorkspace() async throws {
        let target = work.appending(path: "note.txt")
        let execution = try await execute("trash", .object(["path": .string("note.txt")]))
        XCTAssertEqual(execution.status, .pendingApproval)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path), "未批准不能删")
        let approval = try XCTUnwrap(try projector.approvals().last)
        XCTAssertEqual(approval.tool, "trash")
        XCTAssertTrue(approval.preview.title.contains("回收站"), approval.preview.title)
        XCTAssertTrue(approval.preview.lines.contains { $0.contains(target.path) })
    }

    // MARK: - shell_run

    func testShellReadAutoExecutesAndWrapsOutput() async throws {
        let execution = try await execute("shell_run", .object(["command": .string("echo hello"), "cwd": .string(".")]))
        XCTAssertEqual(execution.status, .ok, execution.message ?? "")
        XCTAssertTrue(execution.content.contains("hello"), execution.content)
        XCTAssertTrue(execution.modelContent.contains("<untrusted source=\"shell:"), execution.modelContent)
        XCTAssertTrue(execution.summary.contains("exit 0"), execution.summary)
        XCTAssertTrue(try projector.approvals().isEmpty, "只读命令自动执行不出卡")
    }

    func testShellNonZeroExitIsReportedAsError() async throws {
        // 工作区内的相对路径才自动执行（工作区外只读要确认，见 P9.1）
        let execution = try await execute("shell_run", .object(["command": .string("ls no-such-file-mangoz")]))
        XCTAssertEqual(execution.status, .error)
        XCTAssertEqual(execution.errorKind, .toolFailed)
        XCTAssertTrue(execution.message?.contains("退出码") ?? false, execution.message ?? "")
        XCTAssertTrue(execution.message?.contains("1") ?? false, execution.message ?? "")
    }

    func testShellWriteAndIrreversibleNeedConfirm() async throws {
        let write = try await execute("shell_run", .object(["command": .string("npm install left-pad")]), callID: "c1")
        XCTAssertEqual(write.status, .pendingApproval)
        let allAfterWrite = try events()
        let writeCall = ToolCallPayload(json: allAfterWrite[0].payload)
        XCTAssertEqual(writeCall.effect, .write)
        XCTAssertEqual(writeCall.gate, .confirm)
        let writeApproval = try XCTUnwrap(try projector.approvals().last)
        XCTAssertEqual(writeApproval.preview.effect, "write")
        XCTAssertTrue(writeApproval.preview.lines.contains { $0.contains("npm install left-pad") })

        let irreversible = try await execute("shell_run", .object(["command": .string("rm -rf sub")]), callID: "c2")
        XCTAssertEqual(irreversible.status, .pendingApproval)
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appending(path: "sub").path), "未批准不能执行")
        let allAfterIrreversible = try events()
        let irreversibleCall = ToolCallPayload(json: allAfterIrreversible.dropLast(2).last!.payload)
        XCTAssertEqual(irreversibleCall.effect, .irreversible)
        XCTAssertEqual(irreversibleCall.gate, .doubleConfirm)
        let irreversibleApproval = try XCTUnwrap(try projector.approvals().last)
        XCTAssertEqual(irreversibleApproval.preview.effect, "irreversible")
        XCTAssertEqual(irreversibleApproval.tool, "shell_run")
    }

    func testShellSudoIsDenied() async throws {
        let execution = try await execute("shell_run", .object(["command": .string("sudo ls")]))
        XCTAssertEqual(execution.status, .denied)
        XCTAssertTrue(execution.message?.contains("sudo") ?? false, execution.message ?? "")
        XCTAssertTrue(try projector.approvals().isEmpty)
        let last = try XCTUnwrap(try events().last)
        XCTAssertEqual(last.type, .toolResult)
        XCTAssertEqual(ToolResultPayload(json: last.payload).status, .denied)
    }

    // MARK: - 查名字 / 校参数

    func testUnknownToolRejectedWithoutToolCall() async throws {
        for name in ["approve", "constitution_update", "not_a_tool"] {
            let execution = try await execute(name, .object([:]))
            XCTAssertEqual(execution.status, .error)
            XCTAssertEqual(execution.errorKind, .toolInvalidArgs)
            XCTAssertEqual(execution.message, "没有这个工具：\(name)")
            XCTAssertNil(execution.callSeq)
        }
        let all = try events()
        XCTAssertTrue(all.allSatisfy { $0.type == .toolResult }, "不存在的工具不写 tool_call")
        XCTAssertEqual(all.count, 3)
    }

    func testInvalidArgumentsAreReportedWithoutExecution() async throws {
        let missing = try await execute("read", .object([:]))
        XCTAssertEqual(missing.status, .error)
        XCTAssertEqual(missing.errorKind, .toolInvalidArgs)
        XCTAssertTrue(missing.message?.contains("缺少必填参数：path") ?? false, missing.message ?? "")
        XCTAssertNotNil(missing.callSeq, "参数错也已落 tool_call")

        let extra = try await execute("read", .object(["path": .string("note.txt"), "extra": .int(1)]), callID: "c2")
        XCTAssertEqual(extra.status, .error)
        XCTAssertEqual(extra.errorKind, .toolInvalidArgs)
        XCTAssertTrue(extra.message?.contains("多出未知参数：extra") ?? false, extra.message ?? "")

        let all = try events()
        XCTAssertEqual(all.map(\.type), [.toolCall, .toolResult, .toolCall, .toolResult])
        XCTAssertEqual(try events().compactMap { ToolResultPayload(json: $0.payload).errorKind }.count, 2)
    }

    // MARK: - Web（未配 key 不暴露 / 配了先过 UrlGuard）

    func testWebToolsRequireDeepSeekKeyAndFetchGuardsURL() async throws {
        let withoutKey = makeExecutor()
        let hidden = try await withoutKey.execute(
            callID: "c1", tool: "web_search",
            arguments: .object(["query": .string("上海天气")]), turn: "t_0001"
        )
        XCTAssertEqual(hidden.status, .error)
        XCTAssertEqual(hidden.errorKind, .toolInvalidArgs)
        XCTAssertEqual(hidden.message, "没有这个工具：web_search")
        XCTAssertNil(hidden.callSeq, "未配 key 的 web 工具按不存在处理，不写 tool_call")

        let withKey = makeExecutor(deepSeekKey: "sk-test")
        let invalid = try await withKey.execute(
            callID: "c2", tool: "web_search", arguments: .object([:]), turn: "t_0001"
        )
        XCTAssertEqual(invalid.status, .error)
        XCTAssertEqual(invalid.errorKind, .toolInvalidArgs)
        XCTAssertTrue(invalid.message?.contains("缺少必填参数：query") ?? false, invalid.message ?? "")
        XCTAssertNotNil(invalid.callSeq, "配了 key 就是有效工具，参数错也落 tool_call")

        let internalURL = try await withKey.execute(
            callID: "c3", tool: "web_fetch",
            arguments: .object(["url": .string("http://127.0.0.1:8080/secret")]), turn: "t_0001"
        )
        XCTAssertEqual(internalURL.status, .denied)
        XCTAssertTrue(internalURL.message?.contains("内网地址") ?? false, internalURL.message ?? "")
        let last = try XCTUnwrap(try events().last)
        XCTAssertEqual(last.type, .toolResult)
        XCTAssertEqual(ToolResultPayload(json: last.payload).status, .denied)
    }

    // MARK: - 边界：0 根

    func testZeroRootsDeniesReadsAndAsksForWrites() async throws {
        let executor = makeExecutor(roots: [])
        let read = try await executor.execute(callID: "c1", tool: "read", arguments: .object(["path": .string(work.appending(path: "note.txt").path)]), turn: "t_0001")
        XCTAssertEqual(read.status, .denied)
        let write = try await executor.execute(callID: "c2", tool: "write", arguments: .object([
            "path": .string(home.appending(path: "Documents/x.txt").path), "content": .string("x"),
        ]), turn: "t_0001")
        XCTAssertEqual(write.status, .pendingApproval, "0 根时写全要确认（非硬边界）")
    }
}
