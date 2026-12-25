import XCTest
import MangoZKit
@testable import MangoZCore

/// P8.2：`TaskBoard`（真实临时 git 仓库 + 假 worker 后端）：并发 / FIFO / 幂等 / 停止 / 继续 /
/// 合并（`--no-ff` + 冲突 dry-run）/ 丢弃 / 归档 / 启动恢复 / 退出取消 / 失败映射。
final class TaskBoardTests: XCTestCase {
    private final class MutableClock: Clock, @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ date: Date) { current = date }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func advance(_ seconds: TimeInterval) {
            lock.lock()
            current = current.addingTimeInterval(seconds)
            lock.unlock()
        }
    }

    private final class RecordingWake: WorkerEventNotifying, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(taskID: String, kind: String)] = []

        var calls: [(taskID: String, kind: String)] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }

        func enqueueWorkerEvent(taskID: String, kind: String) async {
            lock.lock()
            items.append((taskID, kind))
            lock.unlock()
        }
    }

    private struct NoModelBackend: WorkerBackend {
        let kind = "none"
        func availableModels() async -> [WorkerModelOption] { [] }
        func run(_ spec: WorkerRunSpec, onEvent: @escaping @Sendable (WorkerEvent) -> Void) async -> WorkerOutcome {
            .failed(code: "model_unavailable", reason: "无模型")
        }
        func cancel(taskID: String) async {}
    }

    private struct RecordedTaskEvent {
        let taskID: String
        let action: String
        let status: WorkTaskStatus
        let pushGuard: Bool?
        let approvalID: String?
        let receiptID: String?
        let mergeCommit: String?

        init?(_ value: JSONValue) {
            guard let taskID = value["task_id"]?.stringValue,
                  let action = value["action"]?.stringValue else { return nil }
            self.taskID = taskID
            self.action = action
            self.status = WorkTaskStatus(rawValue: value["status"]?.stringValue ?? "") ?? .queued
            self.pushGuard = value["push_guard"]?.boolValue
            self.approvalID = value["approval_id"]?.stringValue
            self.receiptID = value["rcpt_id"]?.stringValue
            self.mergeCommit = value["merge_commit"]?.stringValue
        }
    }

    private let fm = FileManager.default
    private var root: URL!
    private var home: URL!
    private var repo: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var reader: LedgerReader!
    private var projector: Projector!
    private var clock: MutableClock!
    private var backend: FakeWorkerBackend!
    private var wake: RecordingWake!

    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = fm.temporaryDirectory
            .appending(path: "mangoz-taskboard-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = root.appending(path: "home", directoryHint: .isDirectory)
        repo = root.appending(path: "repo", directoryHint: .isDirectory)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        try AppPaths.prepare(root: root)
        try runGit(["init", "-q", "-b", "main"], in: repo)
        try runGit(["config", "user.email", "test@example.com"], in: repo)
        try runGit(["config", "user.name", "Test"], in: repo)
        try write("hello\n", to: repo.appending(path: "README.md"))
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "init"], in: repo)

        clock = MutableClock(fixedDate)
        log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        writer = LedgerWriter(log: log, clock: clock, idGen: IDGen())
        reader = LedgerReader(log: log)
        projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
        wake = RecordingWake()
        backend = FakeWorkerBackend()
    }

    override func tearDownWithError() throws {
        projector?.close()
        if let root { try? fm.removeItem(at: root) }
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

    private func write(_ text: String, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func makeBoard(
        backend: any WorkerBackend,
        allowNoSandbox: Bool = true,
        probe: @escaping @Sendable () -> SandboxStatus = { SandboxStatus(available: true) }
    ) -> TaskBoard {
        TaskBoard(
            root: root, writer: writer, projector: projector, clock: clock,
            backend: backend, wake: wake, home: home,
            probe: probe, allowNoSandbox: allowNoSandbox
        )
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

    /// 等任务到指定状态（超时则 XCTFail 并返回 nil）。
    private func waitStatus(
        _ taskID: String, _ status: WorkTaskStatus, on board: TaskBoard? = nil, timeout: TimeInterval = 5
    ) async -> WorkTask? {
        let target = board ?? self.currentBoard!
        let reached = await waitFor(timeout: timeout) {
            await target.task(id: taskID)?.status == status
        }
        let task = await target.task(id: taskID)
        if !reached || task?.status != status {
            let current = task?.status.rawValue ?? "nil"
            XCTFail("任务 \(taskID) 未到状态 \(status.rawValue)（当前 \(current)）")
        }
        return task
    }

    private func requireStatus(
        _ taskID: String, _ status: WorkTaskStatus, on board: TaskBoard? = nil, timeout: TimeInterval = 5
    ) async throws -> WorkTask {
        let task = await waitStatus(taskID, status, on: board, timeout: timeout)
        return try XCTUnwrap(task)
    }

    /// 构造用的当前板（单测串行；`makeBoard` 会覆盖它）。
    private var currentBoard: TaskBoard?

    private func unwrap<T>(_ body: () async -> Result<T, WorkBoardError>) async throws -> T {
        try await body().get()
    }

    private func setConcurrency(_ value: Int) async throws {
        let event = try await WorkStore(writer: writer).appendConfig(WorkConfig(concurrency: value))
        try projector.apply(event)
    }

    private func taskEvents(_ taskID: String? = nil) throws -> [RecordedTaskEvent] {
        try reader.readAll().compactMap { event -> RecordedTaskEvent? in
            guard event.type == .system else { return nil }
            let payload = SystemPayload(json: event.payload)
            guard payload.op == "work", payload.key == "task", let value = payload.value else { return nil }
            guard let decoded = RecordedTaskEvent(value) else { return nil }
            if let taskID, decoded.taskID != taskID { return nil }
            return decoded
        }
    }

    // MARK: - 派活与执行

    func testDelegateRunsInOwnWorktreeFinishesNeedsReviewWithDiffAndPushGuard() async throws {
        backend = FakeWorkerBackend(script: .writeFile(path: "worker.txt", content: "hello\n", note: "完成"))
        let board = makeBoard(backend: backend)
        let created = try await unwrap {
            await board.delegate(title: "写文件", prompt: "把 worker.txt 写出来", repo: repo)
        }
        XCTAssertEqual(created.title, "写文件")
        XCTAssertEqual(created.prompt, "把 worker.txt 写出来")
        XCTAssertEqual(created.model, "deepseek-flash")
        XCTAssertEqual(created.repo, repo.path)
        XCTAssertEqual(created.branch, "mangoz/\(created.taskID)")
        XCTAssertEqual(created.role, "general")
        XCTAssertEqual(created.pushGuard, true)
        XCTAssertTrue(created.worktree.hasPrefix(AppPaths.worktreesRoot(root: root).path))

        let finished = try await requireStatus(created.taskID, .needsReview, on: board)
        XCTAssertEqual(finished.filesChanged, 1)
        XCTAssertNil(finished.errorCode)
        XCTAssertEqual(finished.lastResult, "完成")
        XCTAssertEqual(finished.lastAction, "finished")
        XCTAssertTrue(finished.instructions.isEmpty)

        // 主工作区不被污染；worktree 里有改动
        XCTAssertFalse(fm.fileExists(atPath: repo.appending(path: "worker.txt").path))
        let written = URL(fileURLWithPath: finished.worktree).appending(path: "worker.txt")
        XCTAssertEqual(try String(contentsOf: written, encoding: .utf8), "hello\n")

        let diff = try await unwrap { await board.diffSummary(taskID: created.taskID) }
        XCTAssertEqual(diff.filesChanged, 1)
        XCTAssertEqual(diff.additions, 1)
        XCTAssertEqual(diff.deletions, 0)
        XCTAssertEqual(diff.changedPaths, ["worker.txt"])

        // pre-push guard hook 装好且可执行
        let hook = repo.appending(path: ".git/hooks/pre-push")
        XCTAssertTrue(fm.isExecutableFile(atPath: hook.path))
        XCTAssertTrue(try String(contentsOf: hook, encoding: .utf8).contains(WorktreeManager.pushGuardMarker))

        // 事件流：created(queued) → started(running) → finished(needs_review)；且只通知 needs_review
        let events = try taskEvents(created.taskID)
        XCTAssertEqual(events.map(\.action), ["created", "started", "finished"])
        XCTAssertEqual(events.map(\.status), [.queued, .running, .needsReview])
        XCTAssertEqual(events[0].pushGuard, true)
        XCTAssertEqual(wake.calls.map(\.kind), ["needs_review"])
        XCTAssertEqual(wake.calls.first?.taskID, created.taskID)
    }

    func testConcurrencyOneQueuesFIFOAndStopOnlyPausesTheTarget() async throws {
        try await setConcurrency(1)
        // 第一条卡住；第二条写文件；第三条写另一个文件
        backend = FakeWorkerBackend(scripts: [
            .hang,
            .writeFile(path: "b.txt", content: "b\n", note: "B 完成"),
            .writeFile(path: "c.txt", content: "c\n", note: "C 完成"),
        ])
        let board = makeBoard(backend: backend)
        let started = Date()
        let a = try await unwrap { await board.delegate(title: "A", prompt: "任务 A", repo: repo) }
        _ = await waitStatus(a.taskID, .running, on: board)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "派活立即返回，不等 worker 跑完")

        let b = try await unwrap { await board.delegate(title: "B", prompt: "任务 B", repo: repo) }
        let c = try await unwrap { await board.delegate(title: "C", prompt: "任务 C", repo: repo) }
        XCTAssertEqual(b.status, .queued)
        XCTAssertEqual(c.status, .queued)
        let runningAfterA = await board.runningCount
        XCTAssertEqual(runningAfterA, 1)
        XCTAssertEqual(backend.recordedSpecs.map(\.taskID), [a.taskID], "并发 1 时其余排队")

        // 停止 A：只暂停 A，B 自动接上、C 继续排队（FIFO）
        let stopped = try await unwrap { await board.stop(taskID: a.taskID) }
        XCTAssertEqual(stopped.status, .paused)
        XCTAssertEqual(stopped.lastAction, "stopped")
        XCTAssertTrue(wake.calls.filter { $0.taskID == a.taskID }.isEmpty, "暂停不写唤醒")

        let bDone = try await requireStatus(b.taskID, .needsReview, on: board)
        XCTAssertEqual(bDone.filesChanged, 1)
        let cDone = try await requireStatus(c.taskID, .needsReview, on: board)
        XCTAssertEqual(cDone.filesChanged, 1)
        XCTAssertEqual(backend.recordedSpecs.map(\.taskID), [a.taskID, b.taskID, c.taskID], "FIFO 顺序起 worker")

        // 各自独立 worktree / 分支
        let paths = Set([a, b, c].map(\.worktree))
        XCTAssertEqual(paths.count, 3)
        XCTAssertTrue(fm.fileExists(atPath: a.worktree), "停止后 worktree 保留")
        XCTAssertTrue(fm.fileExists(atPath: b.worktree))
        XCTAssertTrue(fm.fileExists(atPath: c.worktree))
    }

    func testThreeRunningInParallelSameRepoAndFourthQueued() async throws {
        backend = FakeWorkerBackend(scripts: [.hang, .hang, .hang, .hang])
        let board = makeBoard(backend: backend)
        var ids: [String] = []
        for index in 0..<4 {
            let task = try await unwrap {
                await board.delegate(title: "并行 \(index)", prompt: "任务 \(index)", repo: repo)
            }
            ids.append(task.taskID)
        }
        let snapshot = ids
        let allRunning = await waitFor {
            await board.runningCount == 3
        }
        XCTAssertTrue(allRunning, "同仓库并发 3 同时跑")
        let s0 = await board.task(id: snapshot[0])?.status
        let s1 = await board.task(id: snapshot[1])?.status
        let s2 = await board.task(id: snapshot[2])?.status
        let s3 = await board.task(id: snapshot[3])?.status
        XCTAssertEqual(s0, .running)
        XCTAssertEqual(s1, .running)
        XCTAssertEqual(s2, .running)
        XCTAssertEqual(s3, .queued)
        XCTAssertEqual(Set(backend.recordedSpecs.map(\.taskID)).count, 3)
        XCTAssertEqual(Set(backend.recordedSpecs.map(\.worktree)).count, 3, "同仓库各任务独立 worktree")

        // 停一个 → 排队的第 4 条自动起
        _ = try? await board.stop(taskID: snapshot[0])
        let fourthStarted = await waitFor {
            await board.task(id: snapshot[3])?.status == .running
        }
        XCTAssertTrue(fourthStarted, "空出并发位后 FIFO 起第 4 条")
        let stoppedStatus = await board.task(id: snapshot[0])?.status
        XCTAssertEqual(stoppedStatus, .paused)

        let cancelled = await board.cancelAllForQuit()
        XCTAssertEqual(cancelled, 3)
        let runningEnd = await board.runningCount
        XCTAssertEqual(runningEnd, 0)
    }

    func testDelegateIdempotentWithinFiveMinutesAndCreatesNewAfter() async throws {
        backend = FakeWorkerBackend(script: .hang)
        let board = makeBoard(backend: backend)
        let first = try await unwrap { await board.delegate(title: "同名任务", prompt: "任务单", repo: repo) }
        _ = await waitStatus(first.taskID, .running, on: board)
        let same = try await unwrap {
            await board.delegate(title: "同名任务", prompt: "另一份任务单", repo: repo)
        }
        XCTAssertEqual(same.taskID, first.taskID, "5 min 内同仓库同标题幂等")
        let count1 = await board.allTasks().count
        XCTAssertEqual(count1, 1)
        XCTAssertEqual(backend.recordedSpecs.count, 1)

        clock.advance(301)
        let later = try await unwrap { await board.delegate(title: "同名任务", prompt: "任务单", repo: repo) }
        XCTAssertNotEqual(later.taskID, first.taskID, "超过 5 min 新建")
        let count2 = await board.allTasks().count
        XCTAssertEqual(count2, 2)
        _ = await board.cancelAllForQuit()
    }

    func testStopAndContinueStartsNewSessionWithHandoffPromptAndSameWorktree() async throws {
        backend = FakeWorkerBackend(scripts: [
            .hang,
            .hang,
            .writeFile(path: "resume.txt", content: "resumed\n", note: "接着做完了"),
        ])
        let board = makeBoard(backend: backend)
        let a = try await unwrap { await board.delegate(title: "A", prompt: "原任务单 A", repo: repo) }
        _ = await waitStatus(a.taskID, .running, on: board)
        let b = try await unwrap { await board.delegate(title: "B", prompt: "任务 B", repo: repo) }
        _ = await waitStatus(b.taskID, .running, on: board)

        let paused = try await unwrap { await board.stop(taskID: a.taskID) }
        XCTAssertEqual(paused.status, .paused)
        let bStatus = await board.task(id: b.taskID)?.status
        XCTAssertEqual(bStatus, .running, "停一个不影响其他")
        let runningCount = await board.runningCount
        XCTAssertEqual(runningCount, 1)

        let resumed = try await unwrap {
            await board.continueTask(taskID: a.taskID, instruction: "继续改")
        }
        XCTAssertEqual(resumed.status, .running)
        XCTAssertEqual(resumed.lastAction, "resumed")
        XCTAssertEqual(resumed.instructions, ["继续改"])
        XCTAssertEqual(resumed.worktree, a.worktree, "同一 worktree")
        XCTAssertEqual(resumed.branch, a.branch)

        let done = try await requireStatus(a.taskID, .needsReview, on: board)
        XCTAssertEqual(done.filesChanged, 1)
        let specs = backend.recordedSpecs
        XCTAssertEqual(specs.count, 3)
        let handoff = try XCTUnwrap(specs.last)
        XCTAssertEqual(handoff.taskID, a.taskID)
        XCTAssertEqual(handoff.worktree.path, a.worktree)
        XCTAssertTrue(handoff.prompt.contains("[接续任务]"), handoff.prompt)
        XCTAssertTrue(handoff.prompt.contains("原任务单：原任务单 A"), handoff.prompt)
        XCTAssertTrue(handoff.prompt.contains("当前改动（git diff --stat）：当前没有文件改动"), handoff.prompt)
        XCTAssertTrue(handoff.prompt.contains("上次结果：被停止"), handoff.prompt)
        XCTAssertTrue(handoff.prompt.contains("新增要求：继续改"), handoff.prompt)
        XCTAssertTrue(done.instructions.contains("继续改"))

        let actions = try taskEvents(a.taskID).map(\.action)
        XCTAssertEqual(actions, ["created", "started", "stopped", "resumed", "finished"])
        _ = await board.cancelAllForQuit()
    }

    func testNeedsReviewContinueWritesInstructedAndHandoffIncludesDiffStat() async throws {
        backend = FakeWorkerBackend(script: .writeFile(path: "a.txt", content: "v1\n", note: "初版"))
        let board = makeBoard(backend: backend)
        let task = try await unwrap { await board.delegate(title: "返工", prompt: "写 a.txt", repo: repo) }
        _ = await waitStatus(task.taskID, .needsReview, on: board)

        let instructed = try await unwrap {
            await board.continueTask(taskID: task.taskID, instruction: "再补一行")
        }
        XCTAssertEqual(instructed.lastAction, "instructed")
        XCTAssertEqual(instructed.instructions, ["再补一行"])
        _ = await waitStatus(task.taskID, .needsReview, on: board)

        let handoff = try XCTUnwrap(backend.recordedSpecs.last)
        XCTAssertTrue(handoff.prompt.contains("原任务单：写 a.txt"), handoff.prompt)
        XCTAssertTrue(handoff.prompt.contains("1 files changed, +1 −0"), handoff.prompt)
        XCTAssertTrue(handoff.prompt.contains("上次结果：初版"), handoff.prompt)
        XCTAssertTrue(handoff.prompt.contains("新增要求：再补一行"), handoff.prompt)
        XCTAssertEqual(
            try taskEvents(task.taskID).map(\.action),
            ["created", "started", "finished", "instructed", "finished"]
        )
    }

    // MARK: - 合并

    func testMergeNoFFIsIdempotentAndRecordsApprovalReceipt() async throws {
        backend = FakeWorkerBackend(script: .writeFile(path: "merged.txt", content: "merged\n", note: "好了"))
        let board = makeBoard(backend: backend)
        let task = try await unwrap { await board.delegate(title: "合并", prompt: "写 merged.txt", repo: repo) }
        _ = await waitStatus(task.taskID, .needsReview, on: board)
        let baseHead = try runGit(["rev-parse", "HEAD"], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines)

        let dry = try await unwrap { await board.previewMerge(taskID: task.taskID) }
        XCTAssertEqual(dry.targetBranch, "main")
        XCTAssertEqual(dry.sourceBranch, task.branch)
        XCTAssertFalse(dry.hasConflicts)

        let commit = try await unwrap {
            await board.merge(taskID: task.taskID, approvalID: "appr_abc", receiptID: "rcpt_appr_abc")
        }
        XCTAssertFalse(commit.isEmpty)
        let mergedOpt = try await board.task(id: task.taskID)
        let merged = try XCTUnwrap(mergedOpt)
        XCTAssertEqual(merged.status, .merged)
        XCTAssertEqual(merged.mergeCommit, commit)
        XCTAssertEqual(merged.lastAction, "merged")
        XCTAssertNil(merged.errorCode)

        // --no-ff：合并提交有两个父；主分支有文件；未 push（无 remote）
        let parents = try runGit(["rev-list", "--parents", "-n", "1", "HEAD"], in: repo)
            .out.split(separator: " ").map(String.init)
        XCTAssertEqual(parents.count, 3, "合并提交应有两个父：\(parents)")
        XCTAssertTrue(parents.contains(baseHead))
        XCTAssertEqual(try runGit(["show", "main:merged.txt"], in: repo).out, "merged\n")
        XCTAssertEqual(try runGit(["remote"], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines), "")

        let mergeEvent = try XCTUnwrap(try taskEvents(task.taskID).last { $0.action == "merged" })
        XCTAssertEqual(mergeEvent.approvalID, "appr_abc")
        XCTAssertEqual(mergeEvent.receiptID, "rcpt_appr_abc")
        XCTAssertEqual(mergeEvent.mergeCommit, commit)

        // 幂等：再合一次返回同一 commit，不产生新提交
        let again = try await unwrap { await board.merge(taskID: task.taskID) }
        XCTAssertEqual(again, commit)
        XCTAssertEqual(
            try runGit(["rev-parse", "HEAD"], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines),
            commit
        )
        let previewAgain = await board.previewMerge(taskID: task.taskID)
        guard case .failure(.stateConflict) = previewAgain else {
            return XCTFail("已合并任务不能再 previewMerge：\(previewAgain)")
        }
    }

    func testMergeConflictKeepsNeedsReviewMarksErrorAndLeavesMainUntouched() async throws {
        backend = FakeWorkerBackend(scripts: [
            .writeFile(path: "conflict.txt", content: "from A\n", note: "A 好了"),
            .writeFile(path: "conflict.txt", content: "from B\n", note: "B 好了"),
        ])
        let board = makeBoard(backend: backend)
        let a = try await unwrap { await board.delegate(title: "A", prompt: "写冲突文件", repo: repo) }
        _ = await waitStatus(a.taskID, .needsReview, on: board)
        let b = try await unwrap { await board.delegate(title: "B", prompt: "写冲突文件", repo: repo) }
        _ = await waitStatus(b.taskID, .needsReview, on: board)

        let commitA = try await unwrap { await board.merge(taskID: a.taskID) }
        let resultB = await board.merge(taskID: b.taskID)
        guard case .failure(.mergeConflict(let files)) = resultB else {
            return XCTFail("B 合并应报冲突：\(resultB)")
        }
        XCTAssertEqual(files, ["conflict.txt"])
        let bAfterOpt = try await board.task(id: b.taskID)
        let bAfter = try XCTUnwrap(bAfterOpt)
        XCTAssertEqual(bAfter.status, .needsReview, "冲突不合并，保持待确认")
        XCTAssertEqual(bAfter.errorCode, "merge_conflict")
        XCTAssertTrue(bAfter.lastResult?.contains("合并冲突") ?? false)
        XCTAssertNil(bAfter.mergeCommit)
        XCTAssertEqual(
            try runGit(["rev-parse", "HEAD"], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines),
            commitA,
            "主分支未被污染"
        )
        XCTAssertEqual(try runGit(["show", "main:conflict.txt"], in: repo).out, "from A\n")
    }

    func testDirectMergeAndBatchMergeRecordNoApprovalFieldsAndSkipConflicts() async throws {
        backend = FakeWorkerBackend(scripts: [
            .writeFile(path: "a.txt", content: "A\n", note: "A 好了"),
            .writeFile(path: "b.txt", content: "B\n", note: "B 好了"),
            .writeFile(path: "conflict.txt", content: "from A\n", note: "C 好了"),
            .writeFile(path: "conflict.txt", content: "from B\n", note: "D 好了"),
        ])
        let board = makeBoard(backend: backend)
        let t1 = try await unwrap { await board.delegate(title: "A", prompt: "写 a.txt", repo: repo) }
        _ = await waitStatus(t1.taskID, .needsReview, on: board)
        clock.advance(1)
        let t2 = try await unwrap { await board.delegate(title: "B", prompt: "写 b.txt", repo: repo) }
        _ = await waitStatus(t2.taskID, .needsReview, on: board)
        clock.advance(1)
        let t3 = try await unwrap { await board.delegate(title: "C", prompt: "写 conflict.txt A", repo: repo) }
        _ = await waitStatus(t3.taskID, .needsReview, on: board)
        clock.advance(1)
        let t4 = try await unwrap { await board.delegate(title: "D", prompt: "写 conflict.txt B", repo: repo) }
        _ = await waitStatus(t4.taskID, .needsReview, on: board)

        // 工作台单人合并：不传 approvalID / receiptID 也能直接合；账本 merged 事件无审批字段（git + 账本留痕）
        let commitA = try await unwrap { await board.merge(taskID: t1.taskID) }
        XCTAssertFalse(commitA.isEmpty)
        let eventA = try XCTUnwrap(try taskEvents(t1.taskID).last { $0.action == "merged" })
        XCTAssertNil(eventA.approvalID)
        XCTAssertNil(eventA.receiptID)
        XCTAssertEqual(eventA.mergeCommit, commitA)

        // 合并全部：t2 干净合入；t3 先合入 conflict.txt；t4 与 t3 冲突 → 留待确认并记冲突；不 push
        let outcome = await board.mergeAllNeedsReview()
        XCTAssertEqual(Set(outcome.merged.keys), Set([t2.taskID, t3.taskID]))
        XCTAssertEqual(outcome.conflicts, [t4.taskID: ["conflict.txt"]])
        XCTAssertTrue(outcome.failed.isEmpty)
        let t2AfterOpt = try await board.task(id: t2.taskID)
        let t3AfterOpt = try await board.task(id: t3.taskID)
        let t4AfterOpt = try await board.task(id: t4.taskID)
        let t2After = try XCTUnwrap(t2AfterOpt)
        let t3After = try XCTUnwrap(t3AfterOpt)
        let t4After = try XCTUnwrap(t4AfterOpt)
        XCTAssertEqual(t2After.status, .merged)
        XCTAssertEqual(t3After.status, .merged)
        XCTAssertEqual(t4After.status, .needsReview)
        XCTAssertEqual(t4After.errorCode, "merge_conflict")
        XCTAssertTrue(t4After.lastResult?.contains("conflict.txt") ?? false)
        for id in [t2.taskID, t3.taskID] {
            let event = try XCTUnwrap(try taskEvents(id).last { $0.action == "merged" })
            XCTAssertNil(event.approvalID)
            XCTAssertNil(event.receiptID)
            XCTAssertNotNil(event.mergeCommit)
        }
        let mergedEvents = try taskEvents().filter { $0.action == "merged" }
        XCTAssertEqual(Set(mergedEvents.map(\.taskID)), Set([t1.taskID, t2.taskID, t3.taskID]))
        XCTAssertEqual(try runGit(["show", "main:a.txt"], in: repo).out, "A\n")
        XCTAssertEqual(try runGit(["show", "main:b.txt"], in: repo).out, "B\n")
        XCTAssertEqual(try runGit(["show", "main:conflict.txt"], in: repo).out, "from A\n")
        XCTAssertEqual(
            try runGit(["remote"], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines), ""
        )

        // 再跑一次全部合并：干净任务已合完；冲突任务仍留待确认（重试仍冲突，不污染主分支）
        let again = await board.mergeAllNeedsReview()
        XCTAssertTrue(again.merged.isEmpty)
        XCTAssertEqual(again.conflicts, [t4.taskID: ["conflict.txt"]])
        XCTAssertEqual(try runGit(["show", "main:conflict.txt"], in: repo).out, "from A\n")
    }

    // MARK: - 丢弃 / 归档 / 失败

    func testDiscardQueuedAndNeedsReviewAndRejectsRunning() async throws {
        try await setConcurrency(1)
        backend = FakeWorkerBackend(scripts: [.hang, .hang])
        let board = makeBoard(backend: backend)
        let a = try await unwrap { await board.delegate(title: "A", prompt: "任务 A", repo: repo) }
        _ = await waitStatus(a.taskID, .running, on: board)
        let b = try await unwrap { await board.delegate(title: "B", prompt: "任务 B", repo: repo) }
        XCTAssertEqual(b.status, .queued)

        // 排队中的任务可直接丢弃（一次确认语义在工具层；这里只测盘面）
        let discardedB = try await unwrap { await board.discard(taskID: b.taskID) }
        XCTAssertEqual(discardedB.status, .discarded)
        XCTAssertFalse(fm.fileExists(atPath: b.worktree))
        XCTAssertEqual(
            try runGit(["branch", "--list", b.branch], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines),
            ""
        )

        // 运行中的任务不能丢弃
        let reject = await board.discard(taskID: a.taskID)
        guard case .failure(.stateConflict(let message)) = reject else {
            return XCTFail("运行中丢弃应冲突：\(reject)")
        }
        XCTAssertTrue(message.contains("先 work_stop"), message)
        let aStillRunning = await board.task(id: a.taskID)?.status
        XCTAssertEqual(aStillRunning, .running)

        // 停止后丢弃
        _ = try? await board.stop(taskID: a.taskID)
        let discardedA = try await unwrap {
            await board.discard(taskID: a.taskID, approvalID: "appr_d", receiptID: "rcpt_appr_d")
        }
        XCTAssertEqual(discardedA.status, .discarded)
        XCTAssertFalse(fm.fileExists(atPath: a.worktree))
        XCTAssertEqual(
            try runGit(["branch", "--list", a.branch], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines),
            ""
        )
        let discardEvent = try XCTUnwrap(try taskEvents(a.taskID).last)
        XCTAssertEqual(discardEvent.action, "discarded")
        XCTAssertEqual(discardEvent.approvalID, "appr_d")
        XCTAssertEqual(discardEvent.receiptID, "rcpt_appr_d")

        // 幂等：已丢弃再丢弃直接成功
        let again = try await unwrap { await board.discard(taskID: a.taskID) }
        XCTAssertEqual(again.status, .discarded)
        // 已丢弃不能再合并
        let merge = await board.merge(taskID: a.taskID)
        guard case .failure(.stateConflict) = merge else { return XCTFail("已丢弃不能合并：\(merge)") }
    }

    func testFailureMapsErrorCodeNotifiesAndArchiveRules() async throws {
        backend = FakeWorkerBackend(script: .fail(code: "step_limit", reason: "步数超限"))
        let board = makeBoard(backend: backend)
        let task = try await unwrap { await board.delegate(title: "失败", prompt: "任务", repo: repo) }
        let failed = try await requireStatus(task.taskID, .failed, on: board)
        XCTAssertEqual(failed.errorCode, "step_limit")
        XCTAssertEqual(failed.lastResult, "步数超限")
        XCTAssertEqual(failed.filesChanged, 0)
        XCTAssertEqual(wake.calls.map(\.kind), ["failed"])
        XCTAssertTrue(fm.fileExists(atPath: failed.worktree), "失败保留 worktree")
        let actions = try taskEvents(task.taskID).map(\.action)
        XCTAssertEqual(actions, ["created", "started", "failed"])

        let archived = try await unwrap { await board.archive(taskID: task.taskID) }
        XCTAssertEqual(archived.status, .archived)
        let again = await board.archive(taskID: task.taskID)
        guard case .failure(.stateConflict) = again else { return XCTFail("已归档不能归档：\(again)") }
    }

    // MARK: - 启动恢复 / 退出

    func testRecoverOnStartupMarksRunningInterruptedKeepsQueuedAndResumeAllContinues() async throws {
        // 手工铺一个「上次异常退出」的盘面：一个 running + 一个 queued，各自有真实 worktree
        let manager = WorktreeManager(repo: repo, worktreesRoot: AppPaths.worktreesRoot(root: root))
        let baseline = try manager.baselineSHA()
        let wt1 = try manager.add(taskID: "wt_1111", baseline: baseline)
        let wt2 = try manager.add(taskID: "wt_2222", baseline: baseline)
        let store = WorkStore(writer: writer)
        func append(_ event: WorkTaskEvent) async throws {
            let ledgerEvent = try await store.appendTask(event)
            try projector.apply(ledgerEvent)
        }
        for (id, worktree) in [("wt_1111", wt1), ("wt_2222", wt2)] {
            try await append(WorkTaskEvent(
                taskID: id, action: "created", status: .queued,
                title: "恢复 \(id)", prompt: "原任务单 \(id)", role: "general",
                model: "deepseek-flash", repo: repo.path,
                branch: manager.branchName(taskID: id), worktree: worktree.path,
                baseline: baseline, durationSeconds: 0, filesChanged: 0
            ))
        }
        try await append(WorkTaskEvent(taskID: "wt_1111", action: "started", status: .running))

        backend = FakeWorkerBackend(script: .writeFile(path: "recovered.txt", content: "ok\n", note: "接上了"))
        let board = makeBoard(backend: backend)
        let unfinished = await board.recoverOnStartup()
        XCTAssertEqual(unfinished, 2)
        let firstOpt = try await board.task(id: "wt_1111")
        let first = try XCTUnwrap(firstOpt)
        XCTAssertEqual(first.status, .interrupted)
        XCTAssertEqual(first.lastAction, "interrupted")
        let queuedStatus = await board.task(id: "wt_2222")?.status
        XCTAssertEqual(queuedStatus, .queued)
        XCTAssertEqual(backend.recordedSpecs.count, 0, "重启不自动起 worker")
        XCTAssertEqual(wake.calls.map(\.taskID), ["wt_1111"])
        XCTAssertEqual(wake.calls.map(\.kind), ["interrupted"])
        let recoveredAgain = await board.recoverOnStartup()
        XCTAssertEqual(recoveredAgain, 2, "重复扫描不重复写事件")
        XCTAssertEqual(try taskEvents("wt_1111").filter { $0.action == "interrupted" }.count, 1)

        let resumed = await board.resumeAll()
        XCTAssertEqual(resumed, 2)
        let d1 = try await requireStatus("wt_1111", .needsReview, on: board)
        let d2 = try await requireStatus("wt_2222", .needsReview, on: board)
        XCTAssertEqual(d1.filesChanged, 1)
        XCTAssertEqual(d2.filesChanged, 1)
        let specs = backend.recordedSpecs
        XCTAssertEqual(specs.count, 2)
        XCTAssertEqual(specs[0].worktree.path, wt1.path, "中断恢复用交底 prompt 新会话")
        XCTAssertTrue(specs[0].prompt.contains("[接续任务]"), specs[0].prompt)
        XCTAssertTrue(specs[0].prompt.contains("原任务单 wt_1111"), specs[0].prompt)
        XCTAssertEqual(
            try taskEvents("wt_1111").map(\.action),
            ["created", "started", "interrupted", "resumed", "finished"]
        )
        XCTAssertEqual(try taskEvents("wt_2222").map(\.action), ["created", "started", "finished"])
    }

    func testCancelAllForQuitInterruptsRunningKeepsQueuedAndIsIdempotent() async throws {
        try await setConcurrency(1)
        backend = FakeWorkerBackend(script: .hang)
        let board = makeBoard(backend: backend)
        let a = try await unwrap { await board.delegate(title: "A", prompt: "任务 A", repo: repo) }
        let b = try await unwrap { await board.delegate(title: "B", prompt: "任务 B", repo: repo) }
        let c = try await unwrap { await board.delegate(title: "C", prompt: "任务 C", repo: repo) }
        _ = await waitStatus(a.taskID, .running, on: board)
        XCTAssertEqual(b.status, .queued)
        XCTAssertEqual(c.status, .queued)
        let runningBeforeQuit = await board.runningCount
        XCTAssertEqual(runningBeforeQuit, 1)

        let cancelled = await board.cancelAllForQuit()
        XCTAssertEqual(cancelled, 1)
        let runningAfterQuit = await board.runningCount
        XCTAssertEqual(runningAfterQuit, 0)
        let aAfterOpt = try await board.task(id: a.taskID)
        let aAfter = try XCTUnwrap(aAfterOpt)
        XCTAssertEqual(aAfter.status, .interrupted)
        XCTAssertEqual(aAfter.lastAction, "interrupted")
        let bStatus = await board.task(id: b.taskID)?.status
        let cStatus = await board.task(id: c.taskID)?.status
        XCTAssertEqual(bStatus, .queued)
        XCTAssertEqual(cStatus, .queued)
        XCTAssertEqual(backend.recordedSpecs.count, 1, "排队任务不自动起")
        XCTAssertEqual(wake.calls.map(\.kind), ["interrupted"])
        let cancelAgain = await board.cancelAllForQuit()
        XCTAssertEqual(cancelAgain, 0, "没有 running 时幂等")
        XCTAssertEqual(try taskEvents(a.taskID).map(\.action), ["created", "started", "interrupted"])
    }

    // MARK: - 失败前置检查 / 沙箱报告

    func testDelegateFailureModesDoNotCreateTasks() async throws {
        let board = makeBoard(backend: backend)
        // 参数校验
        guard case .failure(.argsInvalid) = await board.delegate(title: "  ", prompt: "x", repo: repo) else {
            return XCTFail("空标题应 argsInvalid")
        }
        guard case .failure(.argsInvalid) = await board.delegate(title: "x", prompt: "", repo: repo) else {
            return XCTFail("空任务单应 argsInvalid")
        }
        guard case .failure(.modelUnavailable(let unknown)) = await board.delegate(
            title: "x", prompt: "y", repo: repo, modelID: "gpt-nope"
        ) else {
            return XCTFail("未知模型应 modelUnavailable")
        }
        XCTAssertTrue(unknown.contains("gpt-nope"))

        // 模型不可用（后端无可用模型）
        let noModelBoard = makeBoard(backend: NoModelBackend())
        guard case .failure(.modelUnavailable(let noModel)) = await noModelBoard.delegate(
            title: "x", prompt: "y", repo: repo
        ) else {
            return XCTFail("无可用模型应 modelUnavailable")
        }
        XCTAssertTrue(noModel.contains("还没有可用的 worker 模型"), noModel)

        // 沙箱 fail closed：探针不可用 + 未开调试钩子 → 不建任务 / 不建 worktree
        let sandboxBoard = makeBoard(
            backend: FakeWorkerBackend(),
            allowNoSandbox: false,
            probe: { SandboxStatus(available: false, reason: "sandbox_apply: Operation not permitted") }
        )
        guard case .failure(.sandboxUnavailable(let reason)) = await sandboxBoard.delegate(
            title: "被沙箱挡", prompt: "x", repo: repo
        ) else {
            return XCTFail("沙箱不可用应 fail closed")
        }
        XCTAssertTrue(reason.contains("Operation not permitted"), reason)
        let tasksAfterSandbox = await board.allTasks().count
        XCTAssertEqual(tasksAfterSandbox, 0)
        XCTAssertEqual(
            try runGit(["branch", "--list", "mangoz/*"], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines),
            ""
        )

        // 非 git 仓库 → worktreeFailed
        let nonRepo = root.appending(path: "plain", directoryHint: .isDirectory)
        try fm.createDirectory(at: nonRepo, withIntermediateDirectories: true)
        guard case .failure(.worktreeFailed) = await board.delegate(title: "非仓库", prompt: "x", repo: nonRepo) else {
            return XCTFail("非 git 仓库应 worktreeFailed")
        }
        let tasksAfterNonRepo = await board.allTasks().count
        XCTAssertEqual(tasksAfterNonRepo, 0)

        // 沙箱报告三种口径
        let availableReport = await makeBoard(
            backend: FakeWorkerBackend(), allowNoSandbox: false
        ).sandboxReport()
        XCTAssertEqual(availableReport, WorkTools.SandboxReport(available: true, reason: nil, sandboxed: true))
        XCTAssertEqual(availableReport.summary, "可用")
        let unavailableReport = await sandboxBoard.sandboxReport()
        XCTAssertFalse(unavailableReport.available)
        XCTAssertEqual(unavailableReport.summary, "不可用：sandbox_apply: Operation not permitted")
        let noSandboxReport = await board.sandboxReport()
        XCTAssertTrue(noSandboxReport.available, "调试钩子下显示探针仍可用但未沙箱")
        XCTAssertFalse(noSandboxReport.sandboxed)
        XCTAssertTrue(noSandboxReport.summary.contains("MANGOZ_WORK_NO_SANDBOX=1"))
    }
}
