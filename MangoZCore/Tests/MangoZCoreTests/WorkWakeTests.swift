import XCTest
import MangoZKit
@testable import MangoZCore

/// P8.2：`WakeScheduler.enqueueWorkerEvent` 工作台事件路：规则模板气泡（不调模型）/
/// 5 min 去重 + seen 持久化不重放 / 三道门（静默顺延 + 多条合并摘要）/ 计入主动预算 / 模板文案。
final class WorkWakeTests: XCTestCase {
    private final class MutableClock: Clock, @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ date: Date) { current = date }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func set(_ date: Date) {
            lock.lock()
            current = date
            lock.unlock()
        }

        func advance(_ seconds: TimeInterval) {
            lock.lock()
            current = current.addingTimeInterval(seconds)
            lock.unlock()
        }
    }

    private final class ScriptedModel: ModelClient, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [ModelRequest] = []

        var requests: [ModelRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }

        func complete(_ request: ModelRequest) async throws -> ModelResponse {
            lock.lock()
            recorded.append(request)
            lock.unlock()
            throw ModelClientError.invalidResponse("worker 唤醒规则模板不应调模型")
        }
    }

    private final class IDSequence: @unchecked Sendable {
        private let lock = NSLock()
        private var next = 0

        func make(prefix: String) -> String {
            lock.lock()
            defer { lock.unlock() }
            next += 1
            return prefix + String(format: "%08x", next)
        }
    }

    private let tz = TimeZone(secondsFromGMT: 8 * 3600)!
    private let fm = FileManager.default
    private var root: URL!
    private var home: URL!
    private var repo: URL!
    private var log: EventLog!
    private var writer: LedgerWriter!
    private var reader: LedgerReader!
    private var projector: Projector!
    private var clock: MutableClock!
    private var meter: UsageMeter!
    private var scheduler: WakeScheduler!
    private var model: ScriptedModel!
    private var runtime: AgentRuntime!
    private var backend: FakeWorkerBackend!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory
            .appending(path: "mangoz-workwake-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = root.appending(path: "home", directoryHint: .isDirectory)
        repo = root.appending(path: "repo", directoryHint: .isDirectory)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        try AppPaths.prepare(root: root)
        try runGit(["init", "-q", "-b", "main"], in: repo)
        try runGit(["config", "user.email", "test@example.com"], in: repo)
        try runGit(["config", "user.name", "Test"], in: repo)
        try "hello\n".write(to: repo.appending(path: "README.md"), atomically: true, encoding: .utf8)
        try runGit(["add", "-A"], in: repo)
        try runGit(["commit", "-q", "-m", "init"], in: repo)

        clock = MutableClock(date(2026, 12, 21, 14, 0))
        let ids = IDSequence()
        let idGen = IDGen(turn: { ids.make(prefix: "t_") }, entity: { ids.make(prefix: $0) })
        log = EventLog(directory: AppPaths.ledgerDirectory(root: root))
        writer = LedgerWriter(log: log, clock: clock, idGen: idGen)
        reader = LedgerReader(log: log)
        projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
        meter = UsageMeter(clock: clock, timeZone: tz)
        scheduler = makeScheduler(idGen: idGen)
        model = ScriptedModel()
        backend = FakeWorkerBackend()
        runtime = AgentRuntime(
            root: root, writer: writer, projector: projector, model: model,
            clock: clock, persona: try TestFixtures.loadPersona(),
            tools: ToolExecutor(
                writer: writer, reader: reader, projector: projector, clock: clock, idGen: idGen,
                home: home, workspaceRoots: [], deepSeekKeyProvider: { nil },
                webRetry: .immediate(), usageMeter: meter
            ),
            deepSeekKeyProvider: { nil }, usageMeter: meter
        )
    }

    override func tearDownWithError() throws {
        projector?.close()
        if let root { try? fm.removeItem(at: root) }
    }

    // MARK: - 辅助

    private func makeScheduler(idGen: IDGen) -> WakeScheduler {
        WakeScheduler(
            root: root, writer: writer, reader: reader, projector: projector,
            clock: clock, idGen: idGen, timeZone: tz, usageMeter: meter
        )
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = tz
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = 0
        return components.date!
    }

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

    private func makeBoard(backend: any WorkerBackend) -> TaskBoard {
        TaskBoard(
            root: root, writer: writer, projector: projector, clock: clock,
            backend: backend, wake: scheduler, home: home,
            probe: { SandboxStatus(available: true) }, allowNoSandbox: true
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

    private func waitStatus(_ board: TaskBoard, _ taskID: String, _ status: WorkTaskStatus) async throws -> WorkTask {
        let reached = await waitFor {
            await board.task(id: taskID)?.status == status
        }
        let task = await board.task(id: taskID)
        if !reached || task?.status != status {
            XCTFail("任务 \(taskID) 未到状态 \(status.rawValue)（当前 \(task?.status.rawValue ?? "nil")）")
        }
        return try XCTUnwrap(task)
    }

    private func unwrap<T>(_ body: () async -> Result<T, WorkBoardError>) async throws -> T {
        try await body().get()
    }

    private func workMessages() throws -> [AssistantMessagePayload] {
        try reader.readAll()
            .filter { $0.type == .assistantMessage }
            .map { AssistantMessagePayload(json: $0.payload) }
            .filter { $0.kind == "work" }
    }

    private func allAssistantEvents() throws -> [LedgerEvent] {
        try reader.readAll().filter { $0.type == .assistantMessage }
    }

    private func seedTask(
        id: String,
        status: WorkTaskStatus = .needsReview,
        filesChanged: Int = 0,
        errorCode: String? = nil,
        lastResult: String? = "好了"
    ) async throws {
        let store = WorkStore(writer: writer)
        let event = try await store.appendTask(WorkTaskEvent(
            taskID: id, action: status == .failed ? "failed" : "finished", status: status,
            title: "任务 \(id)", prompt: "任务单 \(id)", role: "general",
            model: "deepseek-flash", repo: repo.path,
            branch: "mangoz/\(id)", worktree: "",
            baseline: "", durationSeconds: 3, filesChanged: filesChanged,
            errorCode: errorCode, lastResult: lastResult
        ))
        try projector.apply(event)
    }

    private func lastTaskEventSeq(_ taskID: String) throws -> Int64 {
        try XCTUnwrap(reader.readAll().last { event in
            guard event.type == .system else { return false }
            let payload = SystemPayload(json: event.payload)
            return payload.op == "work" && payload.key == "task"
                && payload.value?["task_id"]?.stringValue == taskID
        }?.seq)
    }

    // MARK: - 规则模板 + 证据 + 已知事项

    func testNeedsReviewWithChangesWritesRuleTemplateWithoutModelCall() async throws {
        await scheduler.attachRunner(runtime)
        let board = makeBoard(backend: FakeWorkerBackend(
            script: .writeFile(path: "x.txt", content: "x\n", note: "完成")
        ))
        let task = try await unwrap {
            await board.delegate(title: "写 x", prompt: "写 x.txt", repo: repo)
        }
        let done = try await waitStatus(board, task.taskID, .needsReview)
        XCTAssertEqual(done.filesChanged, 1)
        let delivered = await waitFor {
            (try? self.workMessages().count) == 1
        }
        XCTAssertTrue(delivered, "needs_review（有改动）应写工作台气泡")
        XCTAssertTrue(model.requests.isEmpty, "工作台唤醒是规则模板，不调模型")

        let messages = try workMessages()
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0].text, "`\(task.taskID)` 改完，1 个文件 +1 −0，等你确认要不要合。")
        let grounding = messages[0].grounding
        XCTAssertEqual(grounding["task_id"]?.stringValue, task.taskID)
        XCTAssertEqual(grounding["kind"]?.stringValue, "needs_review")
        XCTAssertEqual(grounding["status"]?.stringValue, "needs_review")
        XCTAssertEqual(grounding["files_changed"]?.intValue, 1)
        XCTAssertEqual(grounding["add"]?.intValue, 1)
        XCTAssertEqual(grounding["del"]?.intValue, 0)
        let evidence = grounding["evidence_seqs"]?.arrayValue?.compactMap(\.intValue) ?? []
        XCTAssertEqual(evidence, [try lastTaskEventSeq(task.taskID)], "证据指向任务事件 seq")
        let eventSeq = try XCTUnwrap(allAssistantEvents().last?.seq)
        XCTAssertTrue(evidence.allSatisfy { $0 < eventSeq }, "证据必须早于气泡本身")

        let used = await meter.used("proactive_speak")
        XCTAssertEqual(used, 1)
        XCTAssertTrue(try projector.workState().seen.contains("\(task.taskID):needs_review"))
        // 再 tick 不重放（同事件已消费）
        await scheduler.tick()
        XCTAssertEqual(try workMessages().count, 1)

        // 只有 needs_review 且有改动才由 TaskBoard 入队；worktree 内已有 diff
        XCTAssertTrue(fm.fileExists(atPath: done.worktree + "/x.txt"))
    }

    func testFailedAndInterruptedWriteRuleBubblesAndPausedStaysSilent() async throws {
        // failed → 气泡带 error_code 中文标签
        let failBoard = makeBoard(backend: FakeWorkerBackend(script: .fail(code: "timeout", reason: "跑太久了")))
        let failedTask = try await unwrap {
            await failBoard.delegate(title: "超时任务", prompt: "睡觉", repo: repo)
        }
        _ = try await waitStatus(failBoard, failedTask.taskID, .failed)
        let failedDelivered = await waitFor {
            (try? self.workMessages().count) == 1
        }
        XCTAssertTrue(failedDelivered)
        var messages = try workMessages()
        XCTAssertEqual(messages[0].text, "`\(failedTask.taskID)` 失败（超时），已保留 worktree 与改动。")
        XCTAssertEqual(messages[0].grounding["error_code"]?.stringValue, "timeout")

        // paused（用户 stop）不写气泡
        let pauseBoard = makeBoard(backend: FakeWorkerBackend(script: .hang))
        let pausedTask = try await unwrap {
            await pauseBoard.delegate(title: "暂停任务", prompt: "卡住", repo: repo)
        }
        _ = try await waitStatus(pauseBoard, pausedTask.taskID, .running)
        _ = try? await pauseBoard.stop(taskID: pausedTask.taskID)
        _ = try await waitStatus(pauseBoard, pausedTask.taskID, .paused)
        try? await Task.sleep(for: .milliseconds(80))
        messages = try workMessages()
        XCTAssertEqual(messages.count, 1, "暂停不写唤醒气泡")
        XCTAssertFalse(try projector.workState().seen.contains("\(pausedTask.taskID):paused"))

        // interrupted（退出中断）→ 气泡
        let quitBoard = makeBoard(backend: FakeWorkerBackend(script: .hang))
        let quitTask = try await unwrap {
            await quitBoard.delegate(title: "退出任务", prompt: "卡住", repo: repo)
        }
        _ = try await waitStatus(quitBoard, quitTask.taskID, .running)
        let cancelled = await quitBoard.cancelAllForQuit()
        XCTAssertEqual(cancelled, 1)
        let interruptedDelivered = await waitFor {
            (try? self.workMessages().count) == 2
        }
        XCTAssertTrue(interruptedDelivered)
        messages = try workMessages()
        let last = try XCTUnwrap(messages.last)
        XCTAssertEqual(last.text, "`\(quitTask.taskID)` 因退出被中断，可继续接上。")
        XCTAssertEqual(last.grounding["kind"]?.stringValue, "interrupted")
        XCTAssertEqual(last.grounding["status"]?.stringValue, "interrupted")
    }

    func testNeedsReviewWithoutFileChangesDoesNotBubbleFromTaskBoard() async throws {
        let board = makeBoard(backend: FakeWorkerBackend(script: .noop))
        let task = try await unwrap {
            await board.delegate(title: "空跑", prompt: "什么都不做", repo: repo)
        }
        let done = try await waitStatus(board, task.taskID, .needsReview)
        XCTAssertEqual(done.filesChanged, 0)
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(try workMessages().isEmpty, "无文件改动不额外提醒")
        // 但模板文案本身有兜底
        XCTAssertEqual(
            WorkTools.bubbleText(
                taskID: task.taskID, kind: "needs_review", filesChanged: 0,
                additions: 0, deletions: 0, errorCode: nil
            ),
            "`\(task.taskID)` 跑完了，没有产出文件改动。"
        )
    }

    // MARK: - 去重 / seen 持久化

    func testDeduplicatesWithinFiveMinutesAndSeenSurvivesRestart() async throws {
        try await seedTask(id: "wt_a", filesChanged: 0)
        try await seedTask(id: "wt_b", filesChanged: 0)

        await scheduler.enqueueWorkerEvent(taskID: "wt_a", kind: "needs_review")
        XCTAssertEqual(try workMessages().map(\.text), ["`wt_a` 跑完了，没有产出文件改动。"])
        await scheduler.enqueueWorkerEvent(taskID: "wt_a", kind: "needs_review")
        XCTAssertEqual(try workMessages().count, 1, "5 min 内同键去重")
        XCTAssertEqual(
            try projector.workState().seen.filter { $0 == "wt_a:needs_review" }.count,
            1,
            "seen 只写一次"
        )

        clock.advance(299)
        await scheduler.enqueueWorkerEvent(taskID: "wt_a", kind: "needs_review")
        XCTAssertEqual(try workMessages().count, 1, "不足 300 s 仍去重")

        clock.advance(2)
        await scheduler.enqueueWorkerEvent(taskID: "wt_a", kind: "needs_review")
        XCTAssertEqual(try workMessages().count, 2, "超过 5 min 同键可再提醒")

        // 重启：新 Projector + 新 WakeScheduler（内存去重表为空，seen 从 meta.work 读）
        projector.close()
        projector = try Projector(databaseURL: AppPaths.databaseURL(root: root))
        let ids = IDSequence()
        scheduler = makeScheduler(idGen: IDGen(turn: { ids.make(prefix: "t_") }, entity: { ids.make(prefix: $0) }))
        let beforeRestart = try workMessages().count

        await scheduler.enqueueWorkerEvent(taskID: "wt_a", kind: "needs_review")
        XCTAssertEqual(try workMessages().count, beforeRestart, "重启后 seen 里的键不重放")

        await scheduler.enqueueWorkerEvent(taskID: "wt_b", kind: "needs_review")
        XCTAssertEqual(try workMessages().count, beforeRestart + 1, "未见过的新键照常提醒")
        XCTAssertTrue(try projector.workState().seen.contains("wt_b:needs_review"))
    }

    // MARK: - 静默顺延 / 多条合并摘要 / 预算

    func testQuietHoursDefersThenMergesPendingEventsIntoOneSummary() async throws {
        await scheduler.attachRunner(runtime)
        try await seedTask(id: "wt_a", filesChanged: 1)
        try await seedTask(id: "wt_b", filesChanged: 0)
        clock.set(date(2026, 12, 21, 23, 40))

        await scheduler.enqueueWorkerEvent(taskID: "wt_a", kind: "needs_review")
        await scheduler.enqueueWorkerEvent(taskID: "wt_b", kind: "needs_review")
        XCTAssertTrue(try workMessages().isEmpty, "静默时段不写气泡")
        let usedBefore = await meter.used("proactive_speak")
        XCTAssertEqual(usedBefore, 0)
        XCTAssertTrue(try projector.workState().seen.contains("wt_a:needs_review"), "静默也记 seen 防重复入队")
        XCTAssertTrue(try projector.workState().seen.contains("wt_b:needs_review"))

        // 次日 08:00 醒来：积压两条合并成一条摘要
        clock.set(date(2026, 12, 22, 8, 0))
        await scheduler.tick()
        let messages = try workMessages()
        XCTAssertEqual(messages.count, 1, "醒来合并成一条，不逐条刷")
        let expected = WorkTools.summaryText(entries: [
            (taskID: "wt_a", kind: "needs_review", filesChanged: 1, additions: 0, deletions: 0, errorCode: nil),
            (taskID: "wt_b", kind: "needs_review", filesChanged: 0, additions: 0, deletions: 0, errorCode: nil),
        ])
        XCTAssertTrue(messages[0].text.contains("工作台有 2 个任务有新进展："), messages[0].text)
        XCTAssertEqual(messages[0].text, expected)
        XCTAssertTrue(messages[0].text.contains("`wt_a` 改完：1 个文件 +0 −0，待你确认"), messages[0].text)
        XCTAssertTrue(messages[0].text.contains("`wt_b` 跑完，没有产出文件改动"), messages[0].text)
        let grounding = messages[0].grounding
        XCTAssertEqual(grounding["kind"]?.stringValue, "work_summary")
        XCTAssertEqual(grounding["tasks"]?.arrayValue?.count, 2)
        XCTAssertEqual(grounding["tasks"]?.arrayValue?[0]["task_id"]?.stringValue, "wt_a")
        let evidence = grounding["evidence_seqs"]?.arrayValue?.compactMap(\.intValue) ?? []
        XCTAssertEqual(evidence.count, 2)

        // 醒来后新的单条事件 → 单条模板气泡（不沿用摘要）
        try await seedTask(id: "wt_c", status: .failed, filesChanged: 0, errorCode: "model_error", lastResult: "炸了")
        await scheduler.enqueueWorkerEvent(taskID: "wt_c", kind: "failed")
        let after = try workMessages()
        XCTAssertEqual(after.count, 2)
        XCTAssertEqual(after[1].text, "`wt_c` 失败（模型出错），已保留 worktree 与改动。")
    }

    func testWorkBubblesCountTowardProactiveDailyBudgetAndDeferOverflow() async throws {
        await scheduler.attachRunner(runtime)
        for id in ["wt_1", "wt_2", "wt_3", "wt_4"] {
            try await seedTask(id: id, filesChanged: 0)
        }
        // 默认主动预算 3 次/天
        for id in ["wt_1", "wt_2", "wt_3"] {
            await scheduler.enqueueWorkerEvent(taskID: id, kind: "needs_review")
        }
        XCTAssertEqual(try workMessages().count, 3, "前 3 条用完主动预算")
        await scheduler.enqueueWorkerEvent(taskID: "wt_4", kind: "needs_review")
        XCTAssertEqual(try workMessages().count, 3, "第 4 条被门 2 预算挡住，留待顺延")
        let used = await meter.used("proactive_speak")
        XCTAssertEqual(used, 3)

        // 次日预算重置，tick 把顺延的 pending 交付（单条模板气泡）
        clock.set(date(2026, 12, 22, 8, 5))
        await scheduler.tick()
        let messages = try workMessages()
        XCTAssertEqual(messages.count, 4)
        XCTAssertEqual(messages.last?.text, "`wt_4` 跑完了，没有产出文件改动。")
    }

    // MARK: - 模板与 grounding 纯函数

    func testTemplateTextsAndGroundingShapes() {
        XCTAssertEqual(WorkTools.errorLabel("model_unavailable"), "模型不可用")
        XCTAssertEqual(WorkTools.errorLabel("model_error"), "模型出错")
        XCTAssertEqual(WorkTools.errorLabel("timeout"), "超时")
        XCTAssertEqual(WorkTools.errorLabel("step_limit"), "达到步数上限")
        XCTAssertEqual(WorkTools.errorLabel("token_limit"), "达到 token 上限")
        XCTAssertEqual(WorkTools.errorLabel("sandbox_unavailable"), "沙箱不可用")
        XCTAssertEqual(WorkTools.errorLabel("worktree_failed"), "worktree 失败")
        XCTAssertEqual(WorkTools.errorLabel("merge_conflict"), "合并冲突")
        XCTAssertEqual(WorkTools.errorLabel("boom"), "boom")
        XCTAssertEqual(WorkTools.errorLabel(""), "未知错误")
        XCTAssertEqual(WorkTools.modelLabel("minimax-m4"), "MiniMax-M4")
        XCTAssertEqual(WorkTools.modelLabel("unknown-x"), "unknown-x")
        XCTAssertEqual(WorkTools.modelLabel(""), "未记录")

        XCTAssertEqual(
            WorkTools.bubbleText(taskID: "wt_xxxx", kind: "needs_review", filesChanged: 3, additions: 86, deletions: 12, errorCode: nil),
            "`wt_xxxx` 改完，3 个文件 +86 −12，等你确认要不要合。"
        )
        XCTAssertEqual(
            WorkTools.bubbleText(taskID: "wt_xxxx", kind: "needs_review", filesChanged: 0, additions: 0, deletions: 0, errorCode: nil),
            "`wt_xxxx` 跑完了，没有产出文件改动。"
        )
        XCTAssertEqual(
            WorkTools.bubbleText(taskID: "wt_xxxx", kind: "failed", filesChanged: 0, additions: 0, deletions: 0, errorCode: "step_limit"),
            "`wt_xxxx` 失败（达到步数上限），已保留 worktree 与改动。"
        )
        XCTAssertEqual(
            WorkTools.bubbleText(taskID: "wt_xxxx", kind: "interrupted", filesChanged: 0, additions: 0, deletions: 0, errorCode: nil),
            "`wt_xxxx` 因退出被中断，可继续接上。"
        )
        XCTAssertEqual(
            WorkTools.bubbleText(taskID: "wt_xxxx", kind: "other", filesChanged: 0, additions: 0, deletions: 0, errorCode: nil),
            "`wt_xxxx` 状态更新：other。"
        )

        let entries: [(taskID: String, kind: String, filesChanged: Int, additions: Int, deletions: Int, errorCode: String?)] = [
            (taskID: "wt_a", kind: "needs_review", filesChanged: 2, additions: 10, deletions: 1, errorCode: nil),
            (taskID: "wt_b", kind: "failed", filesChanged: 0, additions: 0, deletions: 0, errorCode: nil),
            (taskID: "wt_c", kind: "interrupted", filesChanged: 0, additions: 0, deletions: 0, errorCode: nil),
        ]
        let summary = WorkTools.summaryText(entries: entries)
        XCTAssertTrue(summary.hasPrefix("工作台有 3 个任务有新进展：\n"), summary)
        XCTAssertTrue(summary.contains("- `wt_a` 改完：2 个文件 +10 −1，待你确认"), summary)
        XCTAssertTrue(summary.contains("- `wt_b` 失败（未知错误），已保留 worktree 与改动"), summary)
        XCTAssertTrue(summary.contains("- `wt_c` 因退出被中断，可继续接上"), summary)
        XCTAssertEqual(WorkTools.summaryText(entries: []), "")
        XCTAssertEqual(
            WorkTools.summaryText(entries: [entries[0]]),
            "`wt_a` 改完，2 个文件 +10 −1，等你确认要不要合。"
        )

        let grounding = WorkTools.bubbleGrounding(
            taskID: "wt_a", kind: "failed", filesChanged: 2, additions: 10, deletions: 1,
            errorCode: "timeout", evidenceSeqs: [7, 9]
        )
        XCTAssertEqual(grounding["task_id"]?.stringValue, "wt_a")
        XCTAssertEqual(grounding["kind"]?.stringValue, "failed")
        XCTAssertEqual(grounding["status"]?.stringValue, "failed")
        XCTAssertEqual(grounding["files_changed"]?.intValue, 2)
        XCTAssertEqual(grounding["add"]?.intValue, 10)
        XCTAssertEqual(grounding["del"]?.intValue, 1)
        XCTAssertEqual(grounding["error_code"]?.stringValue, "timeout")
        XCTAssertEqual(grounding["evidence_seqs"]?.arrayValue?.compactMap(\.intValue), [7, 9])
        let noError = WorkTools.bubbleGrounding(
            taskID: "wt_a", kind: "needs_review", filesChanged: 0, additions: 0, deletions: 0,
            errorCode: nil, evidenceSeqs: []
        )
        XCTAssertNil(noError["error_code"])

        let summaryGrounding = WorkTools.summaryGrounding(entries: entries, evidenceSeqs: [1, 2, 3])
        XCTAssertEqual(summaryGrounding["kind"]?.stringValue, "work_summary")
        let tasks = summaryGrounding["tasks"]?.arrayValue ?? []
        XCTAssertEqual(tasks.count, 3)
        XCTAssertEqual(tasks[1]["error_code"], nil)
        XCTAssertEqual(tasks[0]["files_changed"]?.intValue, 2)
        XCTAssertEqual(summaryGrounding["evidence_seqs"]?.arrayValue?.compactMap(\.intValue), [1, 2, 3])
    }

    // MARK: - 合并 / 丢弃审批预览模板

    func testApprovalPreviewTemplates() {
        let merge = WorkTools.mergePreview(
            taskID: "wt_a", sourceBranch: "mangoz/wt_a", targetBranch: "main",
            filesChanged: 3, additions: 86, deletions: 12
        )
        XCTAssertEqual(merge.title, "合并 wt_a 到 main？")
        XCTAssertEqual(merge.effect, "irreversible")
        XCTAssertTrue(merge.lines.contains { $0.contains("改动：3 个文件 +86 −12") }, merge.lines.joined())
        XCTAssertTrue(merge.lines.contains { $0.contains("当前没冲突") })
        XCTAssertFalse(merge.note.contains("再问一次"))

        let discard = WorkTools.discardPreview(
            taskID: "wt_a", branch: "mangoz/wt_a", worktree: "/tmp/wt_a", queued: false
        )
        XCTAssertEqual(discard.title, "丢弃 wt_a？")
        XCTAssertTrue(discard.lines.contains { $0.contains("删除 worktree：/tmp/wt_a") })
        XCTAssertFalse(discard.note.contains("再问一次"))
        let discardQueued = WorkTools.discardPreview(
            taskID: "wt_a", branch: "mangoz/wt_a", worktree: "/tmp/wt_a", queued: true
        )
        XCTAssertEqual(discardQueued.title, "取消排队并丢弃 wt_a？")
        XCTAssertTrue(discardQueued.lines.contains { $0.contains("任务还在排队") })
    }
}
