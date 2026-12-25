import XCTest
import MangoZKit
@testable import MangoZCore

/// P8.2：7 个 `work_*` 工具经 `ToolExecutor` 执行：派活免卡 / 参数与边界 /
/// 继续·停止状态闸 / 合并·丢弃单次确认卡与回执 / 完全访问语义 / 上下文 untrusted 包裹。
final class WorkToolsTests: XCTestCase {
    private let fm = FileManager.default
    private var base: URL!
    private var dataRoot: URL!
    private var home: URL!
    private var work: URL!
    private var repo: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var reader: LedgerReader!
    private var projector: Projector!
    private var clock: FixedClock!
    private var idBox: IDBox!
    private var board: TaskBoard!
    private var center: ApprovalCenter!
    private var executor: ToolExecutor!
    private var backend: FakeWorkerBackend!

    private final class IDBox: @unchecked Sendable {
        private let lock = NSLock()
        private var turn = 0
        private var entity = 0

        func nextTurn() -> String {
            lock.lock()
            defer { lock.unlock() }
            turn += 1
            return String(format: "t_%04x", turn)
        }

        func nextEntity(_ prefix: String) -> String {
            lock.lock()
            defer { lock.unlock() }
            entity += 1
            return prefix + String(format: "%04x", entity)
        }
    }

    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        base = fm.temporaryDirectory
            .appending(path: "mangoz-worktools-\(UUID().uuidString)", directoryHint: .isDirectory)
        dataRoot = base.appending(path: "root", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        work = base.appending(path: "work", directoryHint: .isDirectory)
        repo = work.appending(path: "repo", directoryHint: .isDirectory)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        try AppPaths.prepare(root: dataRoot)
        try runGit(["init", "-q", "-b", "main"], in: repo)
        try runGit(["config", "user.email", "test@example.com"], in: repo)
        try runGit(["config", "user.name", "Test"], in: repo)
        try "hello\n".write(to: repo.appending(path: "README.md"), atomically: true, encoding: .utf8)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "init"], in: repo)

        clock = FixedClock(fixedDate)
        idBox = IDBox()
        log = EventLog(directory: AppPaths.ledgerDirectory(root: dataRoot))
        writer = LedgerWriter(
            log: log, clock: clock,
            idGen: IDGen(turn: { [idBox] in idBox!.nextTurn() }, entity: { [idBox] in idBox!.nextEntity($0) })
        )
        reader = LedgerReader(log: log)
        projector = try Projector(databaseURL: AppPaths.databaseURL(root: dataRoot))
        center = ApprovalCenter(writer: writer, reader: reader, projector: projector, clock: clock)
        backend = FakeWorkerBackend()
    }

    override func tearDownWithError() throws {
        projector?.close()
        if let base { try? fm.removeItem(at: base) }
    }

    // MARK: - 辅助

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
        return (process.terminationStatus, String(decoding: out, as: UTF8.self), String(decoding: err, as: UTF8.self))
    }

    private func makeBoard(
        backend: any WorkerBackend,
        allowNoSandbox: Bool = false,
        probe: @escaping @Sendable () -> SandboxStatus = { SandboxStatus(available: true) }
    ) -> TaskBoard {
        TaskBoard(
            root: dataRoot, writer: writer, projector: projector, clock: clock,
            backend: backend, home: home, probe: probe, allowNoSandbox: allowNoSandbox
        )
    }

    private func makeExecutor(board: TaskBoard?, capabilities: CapabilityProfile = .steady) -> ToolExecutor {
        ToolExecutor(
            writer: writer, reader: reader, projector: projector, clock: clock,
            idGen: IDGen(turn: { [idBox] in idBox!.nextTurn() }, entity: { [idBox] in idBox!.nextEntity($0) }),
            home: home, workspaceRoots: [work],
            deepSeekKeyProvider: { nil }, webRetry: .immediate(),
            approvalTTL: 1_800, approvals: center, usageMeter: UsageMeter(clock: clock),
            capabilities: capabilities, workbench: board
        )
    }

    private func wire(board: TaskBoard? = nil) {
        self.board = board ?? makeBoard(backend: backend)
        executor = makeExecutor(board: self.board)
    }

    private func waitFor(
        timeout: TimeInterval = 5,
        _ condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return await condition()
    }

    private func waitStatus(_ taskID: String, _ status: WorkTaskStatus, timeout: TimeInterval = 5) async throws -> WorkTask {
        let board = self.board!
        let reached = await waitFor(timeout: timeout) {
            await board.task(id: taskID)?.status == status
        }
        let task = await board.task(id: taskID)
        if !reached || task?.status != status {
            let current = task?.status.rawValue ?? "nil"
            XCTFail("任务 \(taskID) 未到状态 \(status.rawValue)（当前 \(current)）")
        }
        return try XCTUnwrap(task)
    }

    private func execute(_ tool: String, _ args: JSONValue, callID: String? = nil) async throws -> ToolExecution {
        try await executor.execute(
            callID: callID ?? "call_\(UUID().uuidString.prefix(8))", tool: tool, arguments: args
        )
    }

    private func approveAndRun(
        _ approvalID: String, tool: String, args: JSONValue, callID: String
    ) async throws -> ToolExecution {
        let approved = try await center.approve(approvalID)
        let decidedSeq = try XCTUnwrap(approved.decidedSeq)
        return try await executor.executeApproved(
            approvalID: approvalID, callID: callID, tool: tool,
            arguments: args, turn: nil, approvalSeq: decidedSeq
        )
    }

    private func approvalPayloads() throws -> [ApprovalPayload] {
        try reader.readAll().filter { $0.type == .approval }.map { ApprovalPayload(json: $0.payload) }
    }

    /// 只取 `approval(requested)`（批准 / 拒绝会再写一条同 id 的 decided 事件）。
    private func requestedApprovals() throws -> [ApprovalPayload] {
        try approvalPayloads().filter { $0.status == .requested }
    }

    private func toolResults(tool: String) throws -> [ToolResultPayload] {
        try reader.readAll()
            .filter { $0.type == .toolResult }
            .map { ToolResultPayload(json: $0.payload) }
            .filter { $0.tool == tool }
    }

    private func delegateArgs(title: String = "写文件", prompt: String = "写 worker.txt", repo: URL? = nil) -> JSONValue {
        .object([
            "title": .string(title),
            "prompt": .string(prompt),
            "repo": .string((repo ?? self.repo).path),
        ])
    }

    private func ensureDirectory(_ url: URL) throws {
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
    }

    // MARK: - 目录与唤醒回合

    func testWorkToolsCatalogAndWakeTurnOnlyExposesReadOnlyWorkTools() {
        for name in WorkTools.all {
            let item = ToolRegistry.catalog.first { $0.spec.name == name }
            XCTAssertNotNil(item, name)
            XCTAssertEqual(item?.group, "工作台", name)
            XCTAssertEqual(item?.resident, false, name)
            XCTAssertEqual(item?.availability, .enabled, name)
            XCTAssertNil(ToolRegistry.spec(named: name)?.schema.lint().first, name)
        }
        let specs = Dictionary(uniqueKeysWithValues: WorkTools.all.compactMap { name in
            ToolRegistry.spec(named: name).map { (name, $0) }
        })
        XCTAssertEqual(specs["work_delegate"]?.effect, .write)
        XCTAssertEqual(specs["work_delegate"]?.gate, .auto)
        XCTAssertEqual(specs["work_delegate"]?.timeoutSeconds, 30)
        XCTAssertEqual(specs["work_status"]?.effect, .read)
        XCTAssertEqual(specs["work_status"]?.gate, .auto)
        XCTAssertEqual(specs["work_continue"]?.effect, .write)
        XCTAssertEqual(specs["work_stop"]?.effect, .write)
        XCTAssertEqual(specs["work_diff"]?.effect, .read)
        XCTAssertEqual(specs["work_diff"]?.timeoutSeconds, 30)
        XCTAssertEqual(specs["work_merge"]?.effect, .irreversible)
        XCTAssertEqual(specs["work_merge"]?.gate, .doubleConfirm)
        XCTAssertEqual(specs["work_merge"]?.timeoutSeconds, 60)
        XCTAssertEqual(specs["work_discard"]?.effect, .irreversible)
        XCTAssertEqual(specs["work_discard"]?.gate, .doubleConfirm)
        XCTAssertEqual(ToolRegistry.lint(), [])

        // 唤醒回合工具表：常驻 + 只读 work_status / work_diff（无写类 work_*）
        let wake = ToolRegistry.wakeSpecNames(webEnabled: true)
        XCTAssertEqual(Set(wake), Set(ToolRegistry.requestNames(webEnabled: true) + ["work_status", "work_diff"]))
        XCTAssertTrue(wake.contains("work_status"))
        XCTAssertTrue(wake.contains("work_diff"))
        for name in ["work_delegate", "work_continue", "work_stop", "work_merge", "work_discard"] {
            XCTAssertFalse(wake.contains(name), "\(name) 不应在唤醒回合工具表")
        }
        XCTAssertEqual(ToolRegistry.wakeSpecNames(webEnabled: false).count, 15)

        // 约定文本：用户回合列全部 work_*；唤醒回合只列只读两个
        let normal = ToolRegistry.conventions(webEnabled: true)
        XCTAssertTrue(normal.contains("work_delegate"))
        XCTAssertTrue(normal.contains("工作台（work_*）"))
        let wakeConv = ToolRegistry.conventions(webEnabled: true, wakeTurn: true)
        XCTAssertTrue(wakeConv.contains("醒来回合只读"), wakeConv)
        XCTAssertTrue(wakeConv.contains("work_status / work_diff"), wakeConv)
        XCTAssertFalse(wakeConv.contains("work_delegate"), wakeConv)
        XCTAssertFalse(wakeConv.contains("work_merge"), wakeConv)
        XCTAssertNotEqual(
            ToolRegistry.digest(webEnabled: true, wakeTurn: true),
            ToolRegistry.digest(webEnabled: true, wakeTurn: false)
        )
    }

    func testWakeTurnAllowsReadOnlyWorkToolsAndRejectsWorkDelegateEvenInFullAccess() async throws {
        wire()
        // work_status / work_diff 是 read+auto → 醒来回合只读闸放行
        XCTAssertTrue(executor.isReadOnly(tool: "work_status", arguments: .object([:])))
        XCTAssertTrue(executor.isReadOnly(tool: "work_diff", arguments: .object(["task_id": .string("wt_x")])))
        XCTAssertFalse(executor.isReadOnly(tool: "work_delegate", arguments: delegateArgs()))
        // 正常模式：写类 work_* 被醒来只读闸拒（rejectWakeTool 不执行）
        let rejected = try await executor.rejectWakeTool(
            callID: "c_wake_delegate", tool: "work_delegate", arguments: delegateArgs(), turn: nil
        )
        XCTAssertEqual(rejected.status, .error)
        XCTAssertTrue(rejected.message?.contains("醒来回合只读") ?? false)
        let count = await board.allTasks().count
        XCTAssertEqual(count, 0, "醒来回合拒绝后不建任务")

        // 完全访问：普通写工具放开，但工作台写类仍拒（防递归派活）
        let accessEvent = try await writer.appendSystemConfig(
            key: "access", value: AccessConfig(mode: .fullAccess).json
        )
        try projector.apply(accessEvent)
        XCTAssertTrue(executor.allowsFullAccess())
        let stillRejected = try await executor.rejectWakeTool(
            callID: "c_wake_delegate_fa", tool: "work_delegate", arguments: delegateArgs(), turn: nil
        )
        XCTAssertEqual(stillRejected.status, .error)
        let countAfter = await board.allTasks().count
        XCTAssertEqual(countAfter, 0, "完全访问下醒来回合也不能派活")
    }

    // MARK: - 派活 / 状态 / diff / 继续 / 停止

    func testDelegateIsFreeNoCardAndStatusAndDiffAreUntrusted() async throws {
        backend = FakeWorkerBackend(script: .writeFile(path: "worker.txt", content: "hi\n", note: "完成"))
        wire()
        let delegate = try await execute("work_delegate", delegateArgs(title: "写文件", prompt: "把 worker.txt 写出来"), callID: "c_delegate")
        XCTAssertEqual(delegate.status, .ok, delegate.message ?? "")
        XCTAssertNil(delegate.approvalID, "派活免审批卡")
        XCTAssertTrue(delegate.content.contains("已派给工作台"), delegate.content)
        XCTAssertTrue(delegate.content.contains("DeepSeek-Flash"), delegate.content)
        XCTAssertTrue(delegate.content.contains("每条子任务上限：50 万 tokens"), delegate.content)
        XCTAssertTrue(delegate.content.contains("最多 60 步"), delegate.content)
        XCTAssertTrue(delegate.content.contains("最长 90 分钟"), delegate.content)
        let taskID = try XCTUnwrap(delegate.meta?["task_id"]?.stringValue)
        XCTAssertEqual(delegate.meta?["status"]?.stringValue, "running")
        XCTAssertEqual(delegate.meta?["model"]?.stringValue, "deepseek-flash")
        XCTAssertTrue(try approvalPayloads().isEmpty, "派活不写 approval 事件")

        let done = try await waitStatus(taskID, .needsReview)
        XCTAssertEqual(done.filesChanged, 1)

        let diff = try await execute("work_diff", .object(["task_id": .string(taskID)]), callID: "c_diff")
        XCTAssertEqual(diff.status, .ok, diff.message ?? "")
        XCTAssertTrue(diff.content.contains("worker.txt"), diff.content)
        XCTAssertTrue(diff.content.contains("+1 −0"), diff.content)
        XCTAssertFalse(diff.content.contains("<untrusted"), "账本 content 存原文")
        XCTAssertTrue(diff.modelContent.hasPrefix("<untrusted source=\"worker:\(taskID)\">"), diff.modelContent)
        XCTAssertTrue(diff.modelContent.contains("</untrusted>"))
        XCTAssertEqual(diff.meta?["files_changed"]?.intValue, 1)
        XCTAssertEqual(diff.meta?["add"]?.intValue, 1)
        XCTAssertEqual(diff.meta?["del"]?.intValue, 0)

        let statusOne = try await execute("work_status", .object(["task_id": .string(taskID)]), callID: "c_status_one")
        XCTAssertEqual(statusOne.status, .ok, statusOne.message ?? "")
        XCTAssertTrue(statusOne.content.contains("任务 \(taskID)：写文件"), statusOne.content)
        XCTAssertTrue(statusOne.content.contains("任务单：把 worker.txt 写出来"), statusOne.content)
        XCTAssertTrue(statusOne.content.contains("DeepSeek-Flash（deepseek-flash）"), statusOne.content)
        XCTAssertEqual(statusOne.meta?["task"]?["status"]?.stringValue, "needs_review")

        let statusAll = try await execute("work_status", .object([:]), callID: "c_status_all")
        XCTAssertEqual(statusAll.status, .ok, statusAll.message ?? "")
        XCTAssertTrue(statusAll.content.contains("工作台配置：并发 3 · 总超时 90 min · 最大步数 60 · token 上限 500000"), statusAll.content)
        XCTAssertTrue(statusAll.content.contains("可用 worker 模型：deepseek-flash（DeepSeek-Flash，思考 low（默认））"), statusAll.content)
        XCTAssertTrue(statusAll.content.contains("沙箱："), statusAll.content)
        XCTAssertTrue(statusAll.content.contains("任务（1）："), statusAll.content)
        XCTAssertEqual(statusAll.meta?["default_model"]?.stringValue, "deepseek-flash")
        XCTAssertEqual(statusAll.meta?["config"]?["concurrency"]?.intValue, 3)
        XCTAssertEqual(statusAll.meta?["sandbox"]?["sandboxed"]?.boolValue, true)
        XCTAssertEqual(statusAll.meta?["tasks"]?.arrayValue?.count, 1)
        XCTAssertEqual(statusAll.meta?["models"]?.arrayValue?.count, 3)

        // work_continue 对 needs_review → instructed + 新会话（同 worktree）
        let cont = try await execute(
            "work_continue",
            .object(["task_id": .string(taskID), "instruction": .string("再补一句")]),
            callID: "c_continue"
        )
        XCTAssertEqual(cont.status, .ok, cont.message ?? "")
        XCTAssertTrue(cont.content.contains("已继续（新会话 · 已附现状摘要）"), cont.content)
        let afterContinue = try await waitStatus(taskID, .needsReview)
        XCTAssertEqual(afterContinue.instructions, ["再补一句"])
        XCTAssertEqual(backend.recordedSpecs.count, 2)
        XCTAssertTrue(backend.recordedSpecs.last?.prompt.contains("新增要求：再补一句") ?? false)
    }

    func testDelegateAndWorkToolsValidationAndFailureCodes() async throws {
        wire()
        let missingTitle = try await execute("work_delegate", .object([
            "prompt": .string("x"), "repo": .string(repo.path),
        ]))
        XCTAssertEqual(missingTitle.status, .error)
        XCTAssertEqual(missingTitle.errorKind, .toolInvalidArgs)

        // workspace 外仓库被拒
        let outside = base.appending(path: "outside", directoryHint: .isDirectory)
        try ensureDirectory(outside)
        let outsideResult = try await execute("work_delegate", delegateArgs(repo: outside))
        XCTAssertEqual(outsideResult.status, .error)
        XCTAssertTrue(outsideResult.message?.contains("repo 必须在工作区授权根内") ?? false, outsideResult.message ?? "")

        // 根内不存在的目录
        let missingRepo = work.appending(path: "nope", directoryHint: .isDirectory)
        let missingResult = try await execute("work_delegate", delegateArgs(repo: missingRepo))
        XCTAssertEqual(missingResult.status, .error)
        XCTAssertTrue(missingResult.message?.contains("repo 必须在工作区授权根内") ?? false, missingResult.message ?? "")

        // 未知模型（schema 外，perform 内也校）
        let unknownModel = try await execute("work_delegate", .object([
            "title": .string("x"), "prompt": .string("y"), "repo": .string(repo.path), "model": .string("gpt-nope"),
        ]))
        XCTAssertEqual(unknownModel.status, .error)
        XCTAssertEqual(unknownModel.errorKind, .toolInvalidArgs)
        XCTAssertTrue(unknownModel.message?.contains("model") ?? false, unknownModel.message ?? "")

        // 沙箱不可用 fail closed
        let sandboxBoard = makeBoard(
            backend: FakeWorkerBackend(), allowNoSandbox: false,
            probe: { SandboxStatus(available: false, reason: "sandbox_apply: Operation not permitted") }
        )
        executor = makeExecutor(board: sandboxBoard)
        let sandboxResult = try await execute("work_delegate", delegateArgs(title: "被挡"))
        XCTAssertEqual(sandboxResult.status, .error)
        XCTAssertTrue(sandboxResult.message?.hasPrefix("sandbox_unavailable：") ?? false, sandboxResult.message ?? "")
        let sandboxTasks = await sandboxBoard.allTasks().count
        XCTAssertEqual(sandboxTasks, 0)

        // 模型不可用
        struct NoModelBackend: WorkerBackend {
            let kind = "none"
            func availableModels() async -> [WorkerModelOption] { [] }
            func run(_ spec: WorkerRunSpec, onEvent: @escaping @Sendable (WorkerEvent) -> Void) async -> WorkerOutcome {
                .failed(code: "model_unavailable", reason: "无模型")
            }
            func cancel(taskID: String) async {}
        }
        let noModelBoard = makeBoard(backend: NoModelBackend())
        executor = makeExecutor(board: noModelBoard)
        let noModel = try await execute("work_delegate", delegateArgs(title: "没模型"))
        XCTAssertEqual(noModel.status, .error)
        XCTAssertTrue(noModel.message?.hasPrefix("model_unavailable：") ?? false, noModel.message ?? "")

        // 未接入工作台
        executor = makeExecutor(board: nil)
        let noBench = try await execute("work_delegate", delegateArgs(title: "没接入"))
        XCTAssertEqual(noBench.status, .error)
        XCTAssertTrue(noBench.message?.contains("工作台还没接入") ?? false, noBench.message ?? "")

        // work_diff / 不存在任务
        executor = makeExecutor(board: makeBoard(backend: FakeWorkerBackend()))
        let notFound = try await execute("work_diff", .object(["task_id": .string("wt_ffff")]))
        XCTAssertEqual(notFound.status, .error)
        XCTAssertEqual(notFound.errorKind, .toolInvalidArgs)
        XCTAssertTrue(notFound.message?.contains("找不到任务") ?? false, notFound.message ?? "")

        // 已合并 / 已丢弃状态闸（先造一个 needs_review 再 stop 后 continue 拒等由下个用例覆盖）
    }

    func testWorkStopPausesAndRunningContinueAndDiscardAreRejected() async throws {
        backend = FakeWorkerBackend(script: .hang)
        wire()
        let delegate = try await execute("work_delegate", delegateArgs(title: "卡住"), callID: "c_del")
        let taskID = try XCTUnwrap(delegate.meta?["task_id"]?.stringValue)
        _ = try await waitStatus(taskID, .running)

        // running 时 work_continue 拒
        let cont = try await execute("work_continue", .object(["task_id": .string(taskID)]), callID: "c_cont")
        XCTAssertEqual(cont.status, .error)
        XCTAssertEqual(cont.errorKind, .toolInvalidArgs)
        XCTAssertTrue(cont.message?.contains("任务状态是「运行中」") ?? false, cont.message ?? "")

        // running 时 work_discard 拒
        let discard = try await execute("work_discard", .object(["task_id": .string(taskID)]), callID: "c_disc")
        XCTAssertEqual(discard.status, .error)
        XCTAssertTrue(discard.message?.contains("先 work_stop") ?? false, discard.message ?? "")
        XCTAssertTrue(try approvalPayloads().isEmpty, "运行中丢弃不写卡")

        // work_stop → 已暂停；work_merge 对 paused 拒
        let stop = try await execute("work_stop", .object(["task_id": .string(taskID)]), callID: "c_stop")
        XCTAssertEqual(stop.status, .ok, stop.message ?? "")
        XCTAssertTrue(stop.content.contains("已停止"), stop.content)
        let paused = try await waitStatus(taskID, .paused)
        XCTAssertEqual(paused.status, .paused)

        let merge = try await execute("work_merge", .object(["task_id": .string(taskID)]), callID: "c_merge_paused")
        XCTAssertEqual(merge.status, .error)
        XCTAssertTrue(merge.message?.contains("任务已暂停，先继续跑完再合并") ?? false, merge.message ?? "")
        XCTAssertTrue(try approvalPayloads().isEmpty, "paused 合并不写卡")

        // paused 可继续（新会话 resumed）
        backend = FakeWorkerBackend(script: .writeFile(path: "again.txt", content: "ok\n", note: "重来"))
        wire()
        let cont2 = try await execute("work_continue", .object(["task_id": .string(taskID)]), callID: "c_cont2")
        XCTAssertEqual(cont2.status, .ok, cont2.message ?? "")
        XCTAssertTrue(cont2.content.contains("已继续（新会话 · 已附现状摘要）"), cont2.content)
        let again = try await waitStatus(taskID, .needsReview)
        XCTAssertEqual(again.instructions, [])
        XCTAssertEqual(backend.recordedSpecs.count, 1)
        XCTAssertTrue(backend.recordedSpecs[0].prompt.contains("[接续任务]"), backend.recordedSpecs[0].prompt)
        XCTAssertTrue(backend.recordedSpecs[0].prompt.contains("上次结果：被停止"), backend.recordedSpecs[0].prompt)
    }

    // MARK: - 合并 / 丢弃审批

    func testWorkMergeSingleConfirmReceiptAndNoPush() async throws {
        backend = FakeWorkerBackend(script: .writeFile(path: "merged.txt", content: "merged\n", note: "好了"))
        wire()
        let delegate = try await execute("work_delegate", delegateArgs(title: "合并", prompt: "写 merged.txt"), callID: "c_del")
        let taskID = try XCTUnwrap(delegate.meta?["task_id"]?.stringValue)
        _ = try await waitStatus(taskID, .needsReview)
        let headBefore = try runGit(["rev-parse", "HEAD"], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines)
        let args = JSONValue.object(["task_id": .string(taskID)])

        // 单张确认卡（一次批准即合并，不再出第二张卡）
        let card = try await execute("work_merge", args, callID: "c_merge_1")
        XCTAssertEqual(card.status, .pendingApproval, card.message ?? "")
        let approvalID = try XCTUnwrap(card.approvalID)
        XCTAssertTrue(approvalID.hasPrefix("appr_"))
        let payloads = try requestedApprovals()
        XCTAssertEqual(payloads.count, 1)
        XCTAssertEqual(payloads[0].tool, "work_merge")
        XCTAssertEqual(payloads[0].stage, 1)
        XCTAssertEqual(payloads[0].idem, "work_merge:\(taskID)")
        XCTAssertTrue(payloads[0].preview.title.contains("合并 \(taskID) 到 main？"), payloads[0].preview.title)
        XCTAssertEqual(payloads[0].preview.effect, "irreversible")
        XCTAssertEqual(
            try runGit(["rev-parse", "HEAD"], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines),
            headBefore,
            "未批准前不合并且主分支不动"
        )

        // 批准 → 合并执行 + 回执
        let executed = try await approveAndRun(approvalID, tool: "work_merge", args: args, callID: "c_merge_2")
        XCTAssertEqual(executed.status, .ok, executed.message ?? "")
        XCTAssertTrue(executed.content.contains("已合并到 main"), executed.content)
        XCTAssertTrue(executed.content.contains("（--no-ff，未 push）"), executed.content)
        let commit = try XCTUnwrap(executed.meta?["merge_commit"]?.stringValue)
        XCTAssertEqual(executed.meta?["pushed"]?.boolValue, false)
        XCTAssertEqual(executed.meta?["target_branch"]?.stringValue, "main")
        let merged = try await waitStatus(taskID, .merged)
        XCTAssertEqual(merged.mergeCommit, commit)
        XCTAssertEqual(try requestedApprovals().filter { $0.tool == "work_merge" }.count, 1, "单次确认只出一张卡")

        let parents = try runGit(["rev-list", "--parents", "-n", "1", "HEAD"], in: repo)
            .out.split(separator: " ").map(String.init)
        XCTAssertEqual(parents.count, 3, "应产生 --no-ff 双父合并提交")
        XCTAssertTrue(parents.contains(headBefore))
        XCTAssertEqual(try runGit(["show", "main:merged.txt"], in: repo).out, "merged\n")
        XCTAssertEqual(try runGit(["remote"], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines), "")

        let okResult = try XCTUnwrap(toolResults(tool: "work_merge").last { $0.status == .ok })
        XCTAssertEqual(okResult.approval, approvalID)
        XCTAssertEqual(okResult.receiptID, "rcpt_\(approvalID)")
        let event = try XCTUnwrap(reader.readAll().last {
            $0.type == .system && SystemPayload(json: $0.payload).op == "work"
                && SystemPayload(json: $0.payload).key == "task"
                && SystemPayload(json: $0.payload).value?["action"]?.stringValue == "merged"
        })
        let value = try XCTUnwrap(SystemPayload(json: event.payload).value)
        XCTAssertEqual(value["approval_id"]?.stringValue, approvalID)
        XCTAssertEqual(value["rcpt_id"]?.stringValue, "rcpt_\(approvalID)")
        XCTAssertEqual(value["merge_commit"]?.stringValue, commit)

        // 已合并再 work_merge → 明确拒绝
        let again = try await execute("work_merge", args, callID: "c_merge_3")
        XCTAssertEqual(again.status, .error)
        XCTAssertTrue(again.message?.contains("任务已合并") ?? false, again.message ?? "")
    }

    func testWorkMergeConflictLeavesNeedsReviewWithMergeConflictCode() async throws {
        backend = FakeWorkerBackend(scripts: [
            .writeFile(path: "conflict.txt", content: "A\n", note: "A 好了"),
            .writeFile(path: "conflict.txt", content: "B\n", note: "B 好了"),
        ])
        wire()
        let d1 = try await execute("work_delegate", delegateArgs(title: "A", prompt: "写冲突文件"), callID: "c_a")
        let idA = try XCTUnwrap(d1.meta?["task_id"]?.stringValue)
        _ = try await waitStatus(idA, .needsReview)
        let d2 = try await execute("work_delegate", delegateArgs(title: "B", prompt: "写冲突文件"), callID: "c_b")
        let idB = try XCTUnwrap(d2.meta?["task_id"]?.stringValue)
        _ = try await waitStatus(idB, .needsReview)

        let argsA = JSONValue.object(["task_id": .string(idA)])
        let cardA = try await execute("work_merge", argsA, callID: "c_ma1")
        let mergedA = try await approveAndRun(
            try XCTUnwrap(cardA.approvalID), tool: "work_merge", args: argsA, callID: "c_ma2"
        )
        XCTAssertEqual(mergedA.status, .ok, mergedA.message ?? "")

        let argsB = JSONValue.object(["task_id": .string(idB)])
        let conflict = try await execute("work_merge", argsB, callID: "c_mb1")
        XCTAssertEqual(conflict.status, .error)
        XCTAssertEqual(conflict.errorKind, .toolFailed)
        XCTAssertTrue(conflict.message?.hasPrefix("merge_conflict：") ?? false, conflict.message ?? "")
        XCTAssertTrue(conflict.message?.contains("conflict.txt") ?? false, conflict.message ?? "")
        XCTAssertEqual(conflict.meta?["error_code"]?.stringValue, "merge_conflict")
        XCTAssertEqual(conflict.meta?["conflicts"]?.arrayValue?.compactMap(\.stringValue), ["conflict.txt"])
        XCTAssertEqual(try requestedApprovals().filter { $0.tool == "work_merge" }.count, 1, "冲突在出卡前就拒，不为 B 写卡")
        let bTask = try await waitStatus(idB, .needsReview)
        XCTAssertEqual(bTask.errorCode, "merge_conflict")
        XCTAssertEqual(try runGit(["show", "main:conflict.txt"], in: repo).out, "A\n")
    }

    func testWorkDiscardSingleConfirmForNeedsReviewAndQueued() async throws {
        backend = FakeWorkerBackend(script: .writeFile(path: "x.txt", content: "x\n", note: "好了"))
        wire()
        let done = try await execute("work_delegate", delegateArgs(title: "丢弃我", prompt: "写 x.txt"), callID: "c_del")
        let doneID = try XCTUnwrap(done.meta?["task_id"]?.stringValue)
        _ = try await waitStatus(doneID, .needsReview)
        let doneArgs = JSONValue.object(["task_id": .string(doneID)])

        // needs_review：单张确认卡，批准一次即丢弃
        let card = try await execute("work_discard", doneArgs, callID: "c_d1")
        XCTAssertEqual(card.status, .pendingApproval, card.message ?? "")
        let approvalID = try XCTUnwrap(card.approvalID)
        let payloads = try requestedApprovals()
        XCTAssertEqual(payloads.count, 1)
        XCTAssertEqual(payloads[0].stage, 1)
        XCTAssertEqual(payloads[0].tool, "work_discard")
        XCTAssertEqual(payloads[0].idem, "work_discard:\(doneID)")
        XCTAssertTrue(payloads[0].preview.title.contains("丢弃 \(doneID)？"), payloads[0].preview.title)
        XCTAssertFalse(payloads[0].preview.lines.joined().contains("排队"), "needs_review 不是排队文案")
        XCTAssertTrue(fm.fileExists(atPath: repo.path), "未确认前不删")

        let final = try await approveAndRun(approvalID, tool: "work_discard", args: doneArgs, callID: "c_d2")
        XCTAssertEqual(final.status, .ok, final.message ?? "")
        XCTAssertTrue(final.content.contains("已丢弃：\(doneID)"), final.content)
        XCTAssertEqual(try requestedApprovals().filter { $0.tool == "work_discard" }.count, 1, "单次确认只出一张卡")
        let discarded = try await waitStatus(doneID, .discarded)
        XCTAssertFalse(fm.fileExists(atPath: discarded.worktree))
        XCTAssertEqual(
            try runGit(["branch", "--list", discarded.branch], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines),
            ""
        )
        let okResult = try XCTUnwrap(toolResults(tool: "work_discard").last { $0.status == .ok })
        XCTAssertEqual(okResult.approval, approvalID)
        XCTAssertEqual(okResult.receiptID, "rcpt_\(approvalID)")

        // queued：只出一次卡，确认后直接丢弃
        let configEvent = try await writer.appendWork(
            key: "config", value: WorkConfig(concurrency: 1).json
        )
        try projector.apply(configEvent)
        backend = FakeWorkerBackend(scripts: [.hang, .hang])
        let board2 = makeBoard(backend: backend)
        executor = makeExecutor(board: board2)
        self.board = board2
        let running = try await execute("work_delegate", delegateArgs(title: "占位", prompt: "卡住"), callID: "c_run")
        let runningID = try XCTUnwrap(running.meta?["task_id"]?.stringValue)
        _ = try await waitStatus(runningID, .running)
        let queued = try await execute("work_delegate", delegateArgs(title: "排队", prompt: "排队任务"), callID: "c_q")
        let queuedID = try XCTUnwrap(queued.meta?["task_id"]?.stringValue)
        XCTAssertEqual(queued.meta?["status"]?.stringValue, "queued")
        let queuedArgs = JSONValue.object(["task_id": .string(queuedID)])

        let queuedCard = try await execute("work_discard", queuedArgs, callID: "c_qd")
        XCTAssertEqual(queuedCard.status, .pendingApproval, queuedCard.message ?? "")
        let queuedIDApproval = try XCTUnwrap(queuedCard.approvalID)
        let qPayload = try XCTUnwrap(requestedApprovals().last { $0.id == queuedIDApproval })
        XCTAssertEqual(qPayload.stage, 1)
        XCTAssertEqual(qPayload.preview.title, "取消排队并丢弃 \(queuedID)？")
        let queuedDone = try await approveAndRun(queuedIDApproval, tool: "work_discard", args: queuedArgs, callID: "c_qd2")
        XCTAssertEqual(queuedDone.status, .ok, queuedDone.message ?? "")
        let queuedTask = try await waitStatus(queuedID, .discarded)
        XCTAssertFalse(fm.fileExists(atPath: queuedTask.worktree))
        XCTAssertEqual(
            try requestedApprovals().filter { $0.tool == "work_discard" }.count, 2,
            "needs_review 一张 + queued 一张"
        )
        // 清理仍在跑的占位任务
        _ = await board2.cancelAllForQuit()
    }

    // MARK: - 完全访问

    func testFullAccessKeepsDelegateFreeButStillCardsMergeAndDiscard() async throws {
        let accessEvent = try await writer.appendSystemConfig(
            key: "access", value: AccessConfig(mode: .fullAccess).json
        )
        try projector.apply(accessEvent)
        backend = FakeWorkerBackend(script: .writeFile(path: "fa.txt", content: "fa\n", note: "好了"))
        wire()
        XCTAssertTrue(executor.allowsFullAccess())

        let delegate = try await execute("work_delegate", delegateArgs(title: "完全访问", prompt: "写 fa.txt"), callID: "c_fa_del")
        XCTAssertEqual(delegate.status, .ok, delegate.message ?? "")
        XCTAssertNil(delegate.approvalID, "完全访问下派活仍免卡")
        let taskID = try XCTUnwrap(delegate.meta?["task_id"]?.stringValue)
        _ = try await waitStatus(taskID, .needsReview)

        // 完全访问下合并仍出卡，不自动执行
        let merge = try await execute("work_merge", .object(["task_id": .string(taskID)]), callID: "c_fa_merge")
        XCTAssertEqual(merge.status, .pendingApproval, merge.message ?? "")
        XCTAssertNotNil(merge.approvalID, "完全访问下 work_merge 仍出升级审批卡")
        XCTAssertEqual(try runGit(["rev-list", "--merges", "--count", "HEAD"], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines), "0")

        // 完全访问下丢弃仍出卡，不删 worktree
        let discard = try await execute("work_discard", .object(["task_id": .string(taskID)]), callID: "c_fa_discard")
        XCTAssertEqual(discard.status, .pendingApproval, discard.message ?? "")
        XCTAssertNotNil(discard.approvalID, "完全访问下 work_discard 仍出卡")
        let task = try await board.task(id: taskID)
        XCTAssertTrue(fm.fileExists(atPath: try XCTUnwrap(task?.worktree)), "未确认不删 worktree")
        let cards = try requestedApprovals()
        XCTAssertEqual(cards.filter { $0.tool == "work_merge" }.count, 1)
        XCTAssertEqual(cards.filter { $0.tool == "work_discard" }.count, 1)
    }

    func testWorkToolsAbsentFromRegistryWhenDisabledByCapabilitiesStillAvailableOnUserTurn() {
        // 工作台工具不随能力档关闭（W1 也开放），用户回合工具表含 7 个 work_*
        let w1 = ToolRegistry.userTurnSpecs(webEnabled: true, capabilities: CapabilityProfile(stage: .w1)).map(\.name)
        for name in WorkTools.all {
            XCTAssertTrue(w1.contains(name), "W1 用户回合也应有 \(name)")
        }
    }

    /// P8.3：工作台窗口直接调 `AgentRuntime.requestWorkApproval` 出合并审批卡——
    /// 不写用户 / 助手消息、不调模型，走同一个 `ToolExecutor`（卡是 requested 且 stage=1、主分支不动）。
    func testRuntimeRequestWorkApprovalCreatesCardWithoutTurn() async throws {
        backend = FakeWorkerBackend(script: .writeFile(path: "approval.txt", content: "ok\n", note: "好了"))
        wire()
        let delegate = try await execute("work_delegate", delegateArgs(title: "窗口出卡", prompt: "写 approval.txt"), callID: "c_del")
        let taskID = try XCTUnwrap(delegate.meta?["task_id"]?.stringValue)
        _ = try await waitStatus(taskID, .needsReview)
        let eventsBefore = try reader.readAll().count
        let model = SilentModel()
        let runtime = AgentRuntime(
            root: dataRoot, writer: writer, projector: projector, model: model,
            clock: clock, persona: try TestFixtures.loadPersona(), tools: executor,
            deepSeekKeyProvider: { nil }, approvalCenter: center, maxSteps: 10
        )

        let execution = try await runtime.requestWorkApproval(tool: WorkTools.mergeName, taskID: taskID)
        XCTAssertEqual(execution.status, .pendingApproval, execution.message ?? "")
        let approvalID = try XCTUnwrap(execution.approvalID)
        XCTAssertTrue(approvalID.hasPrefix("appr_"))
        let cards = try requestedApprovals().filter { $0.tool == "work_merge" }
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards[0].id, approvalID)
        XCTAssertEqual(cards[0].stage, 1)
        XCTAssertEqual(cards[0].idem, "work_merge:\(taskID)")
        XCTAssertEqual(cards[0].preview.title, "合并 \(taskID) 到 main？")
        // 不落用户 / 助手消息，不调模型，不合主分支、不 push
        let added = try reader.readAll().dropFirst(eventsBefore)
        XCTAssertFalse(added.contains { $0.type == .userMessage || $0.type == .assistantMessage })
        XCTAssertEqual(try runGit(["rev-list", "--merges", "--count", "HEAD"], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines), "0")

        // 不存在的 task_id 走同一校验（error，不出卡）
        let missing = try await runtime.requestWorkApproval(tool: WorkTools.mergeName, taskID: "wt_ffff")
        XCTAssertEqual(missing.status, .error)
        XCTAssertNil(missing.approvalID)
        XCTAssertEqual(try requestedApprovals().filter { $0.tool == "work_merge" }.count, 1)
    }

    private struct SilentModel: ModelClient {
        func complete(_ request: ModelRequest) async throws -> ModelResponse {
            ModelResponse(text: "unused")
        }
    }
}
