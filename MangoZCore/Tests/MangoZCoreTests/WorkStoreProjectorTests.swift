import XCTest
import MangoZKit
@testable import MangoZCore

/// P8.1：`WorkStore`（`system(op:"work")`）+ `Projector` 折 `meta.work` + `WorkMetaFold`。
final class WorkStoreProjectorTests: XCTestCase {
    private var root: URL!
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
    private let fixedTS = "2023-11-15T14:13:20.000+08:00"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-work-store-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try AppPaths.prepare(root: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var dbURL: URL { AppPaths.databaseURL(root: root) }
    private func makeLog() -> EventLog { EventLog(directory: AppPaths.ledgerDirectory(root: root)) }
    private func makeWriter(_ log: EventLog) -> LedgerWriter {
        LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { "t_0001" }))
    }
    private func makeProjector() throws -> Projector { try Projector(databaseURL: dbURL) }

    private func ts(_ seq: Int64) -> String {
        String(format: "2026-12-18T09:31:%02d.000+08:00", seq % 60)
    }

    private func workEvent(_ seq: Int64, key: String, value: JSONValue) -> LedgerEvent {
        LedgerEvent(
            seq: seq, ts: ts(seq), type: .system, source: .system,
            payload: SystemPayload(op: "work", detail: "", key: key, value: value).json
        )
    }

    // MARK: - 值型

    func testEmptyStateAndConfigDefaults() throws {
        let projector = try makeProjector()
        XCTAssertEqual(try projector.workState(), .empty)
        XCTAssertNil(try projector.metaValue("work"))
        XCTAssertNil(try projector.workTask(id: "wt_0000"))
        XCTAssertEqual(WorkState.empty.config, .defaults)
        XCTAssertEqual(WorkConfig.defaults.concurrency, 3)
        XCTAssertEqual(WorkConfig.defaults.timeoutMin, 90)
        XCTAssertEqual(WorkConfig.defaults.maxSteps, 60)
        XCTAssertEqual(WorkConfig.tokenLimit, 500_000)
        XCTAssertEqual(WorkConfig.defaults.timeoutSeconds, 5_400)
    }

    func testConfigClampsAndRoundTrips() throws {
        let clamped = WorkConfig(concurrency: 99, timeoutMin: 0, maxSteps: -5)
        XCTAssertEqual(clamped.concurrency, WorkConfig.maxConcurrency)
        XCTAssertEqual(clamped.timeoutMin, 1)
        XCTAssertEqual(clamped.maxSteps, 1)
        let low = WorkConfig(concurrency: -1, timeoutMin: 100_000, maxSteps: 100_000)
        XCTAssertEqual(low.concurrency, WorkConfig.minConcurrency)
        XCTAssertEqual(low.timeoutMin, 1_440)
        XCTAssertEqual(low.maxSteps, 1_000)

        let json = WorkConfig(concurrency: 2, timeoutMin: 30, maxSteps: 10).json
        XCTAssertEqual(WorkConfig(json: json), WorkConfig(concurrency: 2, timeoutMin: 30, maxSteps: 10))
        XCTAssertEqual(WorkConfig(json: .object([:])), .defaults)
        XCTAssertEqual(WorkConfig(json: .object(["concurrency": .string("x"), "max_steps": .bool(true)])), .defaults)
        XCTAssertEqual(WorkConfig(json: .object(["concurrency": .int(100)])).concurrency, WorkConfig.maxConcurrency)
        let config = WorkConfig(concurrency: 2, timeoutMin: 30, maxSteps: 10)
        XCTAssertEqual(
            config.canonicalText,
            #"{"concurrency":2,"max_steps":10,"timeout_min":30}"#
        )
    }

    func testTaskJSONRoundTrip() throws {
        let task = WorkTask(
            taskID: "wt_1a2b",
            title: "修 bug",
            prompt: "修掉崩溃",
            instructions: ["补单测", "别动 API"],
            role: "general",
            model: "deepseek-flash",
            repo: "/tmp/repo",
            branch: "mangoz/wt_1a2b",
            worktree: "/tmp/worktrees/repo/wt_1a2b",
            baseline: "abc123",
            status: .needsReview,
            durationSeconds: 42,
            filesChanged: 3,
            errorCode: nil,
            lastResult: "改完了",
            lastAction: "finished",
            mergeCommit: nil,
            createdAt: fixedTS,
            updatedAt: fixedTS
        )
        let decoded = WorkTask(json: task.json)
        XCTAssertEqual(decoded, task)
        XCTAssertEqual(decoded.instructions, ["补单测", "别动 API"])
        XCTAssertEqual(decoded.filesChanged, 3)
        XCTAssertEqual(decoded.durationSeconds, 42)

        // 宽松读：缺 role 默认 general；未知 status 默认 queued；坏字段不炸
        let lenient = WorkTask(json: .object([
            "task_id": .string("wt_x"),
            "status": .string("bogus"),
            "instructions": .array([.string("a"), .int(1)]),
        ]))
        XCTAssertEqual(lenient.role, "general")
        XCTAssertEqual(lenient.status, .queued)
        XCTAssertEqual(lenient.instructions, ["a"])

        // 可选字段缺省不进 json
        let minimal = WorkTask(taskID: "wt_min")
        XCTAssertEqual(minimal.json["instructions"], nil)
        XCTAssertEqual(minimal.json["error_code"], nil)
        XCTAssertEqual(minimal.json["last_result"], nil)
        XCTAssertEqual(minimal.json["merge_commit"], nil)
        XCTAssertEqual(minimal.json["role"], .string("general"))
    }

    func testTaskEventJSONOmitsEmptyFields() {
        let event = WorkTaskEvent(taskID: "wt_1", action: "created", title: "", prompt: "做点事", model: "deepseek-flash")
        let json = event.json
        XCTAssertEqual(json["task_id"], .string("wt_1"))
        XCTAssertEqual(json["action"], .string("created"))
        XCTAssertNil(json["title"], "空字符串不写进事件")
        XCTAssertEqual(json["prompt"], .string("做点事"))
        XCTAssertEqual(json["model"], .string("deepseek-flash"))

        let ids = WorkTaskEvent(taskID: "wt_1", action: "merged", approvalID: "ap_1", receiptID: "rc_1", mergeCommit: "sha1")
        XCTAssertEqual(ids.json["approval_id"], .string("ap_1"))
        XCTAssertEqual(ids.json["rcpt_id"], .string("rc_1"))
        XCTAssertEqual(ids.json["merge_commit"], .string("sha1"))
    }

    // MARK: - 账本事件 → 投影折叠

    func testStoreAppendsWorkEventsWithPayloadShape() async throws {
        let log = makeLog()
        let store = WorkStore(writer: makeWriter(log))
        let projector = try makeProjector()

        let event = try await store.appendTask(WorkTaskEvent(
            taskID: "wt_0001", action: "created", status: .queued, title: "标题", prompt: "任务单",
            role: "general", model: "deepseek-flash", repo: "/tmp/repo", branch: "mangoz/wt_0001",
            worktree: "/tmp/wt", baseline: "abc"
        ))
        XCTAssertEqual(event.type, .system)
        XCTAssertEqual(event.source, .system)
        XCTAssertNil(event.turn)
        let payload = SystemPayload(json: event.payload)
        XCTAssertEqual(payload.op, "work")
        XCTAssertEqual(payload.key, "task")
        XCTAssertEqual(payload.value?["task_id"], .string("wt_0001"))
        XCTAssertEqual(payload.value?["nope"], nil)

        try projector.apply(event)
        let task = try XCTUnwrap(try projector.workTask(id: "wt_0001"))
        XCTAssertEqual(task.status, .queued)
        XCTAssertEqual(task.title, "标题")
        XCTAssertEqual(task.prompt, "任务单")
        XCTAssertEqual(task.role, "general")
        XCTAssertEqual(task.model, "deepseek-flash")
        XCTAssertEqual(task.lastAction, "created")
        XCTAssertEqual(task.createdAt, Timestamp.string(from: fixedDate))

        let configEvent = try await store.appendConfig(WorkConfig(concurrency: 2, timeoutMin: 30, maxSteps: 10))
        XCTAssertEqual(SystemPayload(json: configEvent.payload).key, "config")
        try projector.apply(configEvent)
        XCTAssertEqual(try projector.workState().config, WorkConfig(concurrency: 2, timeoutMin: 30, maxSteps: 10))

        let seenEvent = try await store.appendSeen(["b", "a", "b"])
        XCTAssertEqual(SystemPayload(json: seenEvent.payload).key, "seen")
        try projector.apply(seenEvent)
        XCTAssertEqual(try projector.workState().seen, ["b", "a"], "seen 去重追加，保持顺序")
    }

    func testTaskFoldMergesFieldsAppendsInstructionsAndValidatesStatus() throws {
        let projector = try makeProjector()
        let events: [LedgerEvent] = [
            workEvent(1, key: "task", value: WorkTaskEvent(
                taskID: "wt_1a2b", action: "created", status: .queued,
                title: "标题", prompt: "任务单", model: "deepseek-flash",
                repo: "/tmp/repo", branch: "mangoz/wt_1a2b", worktree: "/tmp/wt", baseline: "abc"
            ).json),
            workEvent(2, key: "task", value: WorkTaskEvent(taskID: "wt_1a2b", action: "started", status: .running).json),
            workEvent(3, key: "task", value: WorkTaskEvent(
                taskID: "wt_1a2b", action: "instructed", status: .running, instruction: "再补一行注释"
            ).json),
            workEvent(4, key: "task", value: WorkTaskEvent(
                taskID: "wt_1a2b", action: "finished", status: .needsReview,
                durationSeconds: 12, filesChanged: 2, lastResult: "改完了"
            ).json),
        ]
        try projector.apply(events)
        let task = try XCTUnwrap(try projector.workTask(id: "wt_1a2b"))
        XCTAssertEqual(task.status, .needsReview)
        XCTAssertEqual(task.instructions, ["再补一行注释"])
        XCTAssertEqual(task.durationSeconds, 12)
        XCTAssertEqual(task.filesChanged, 2)
        XCTAssertEqual(task.lastResult, "改完了")
        XCTAssertEqual(task.lastAction, "finished")
        XCTAssertEqual(task.title, "标题", "非空字段合并；后续事件不清掉旧字段")
        XCTAssertEqual(task.createdAt, ts(1), "created_at 保持首个事件 ts")
        XCTAssertEqual(task.updatedAt, ts(4))
        XCTAssertEqual(task.role, "general", "role 缺省 general")

        // 坏 status / 缺 task_id / 非对象事件忽略
        try projector.apply([
            workEvent(5, key: "task", value: WorkTaskEvent(taskID: "wt_1a2b", action: "x", status: nil).json),
            workEvent(6, key: "task", value: .object([
                "task_id": .string("wt_1a2b"), "action": .string("x"), "status": .string("bogus"),
            ])),
            workEvent(7, key: "task", value: .object(["action": .string("orphan"), "status": .string("running")])),
            workEvent(8, key: "task", value: .string("not-an-object")),
            workEvent(9, key: "unknown-key", value: .object(["task_id": .string("wt_nope")])),
        ])
        let after = try XCTUnwrap(try projector.workTask(id: "wt_1a2b"))
        XCTAssertEqual(after.status, .needsReview, "未知 status 不覆盖")
        XCTAssertEqual(after.lastAction, "x")
        XCTAssertNil(try projector.workTask(id: "wt_nope"))
        XCTAssertEqual(try projector.workState().tasks.count, 1)

        // 直接折 WorkMetaFold：坏 payload 不炸
        var fold = WorkMetaFold()
        fold.apply(key: "task", value: .object(["task_id": .string("")]), ts: ts(1))
        fold.apply(key: "config", value: .object(["concurrency": .string("5"), "max_steps": .int(99999)]), ts: ts(1))
        fold.apply(key: "seen", value: .object(["keys": .array([.string("k1"), .int(2), .string("k1"), .string("")])]), ts: ts(1))
        XCTAssertEqual(fold.state.tasks.count, 0)
        XCTAssertEqual(fold.state.config.concurrency, 3, "坏值忽略")
        XCTAssertEqual(fold.state.config.maxSteps, 1_000, "越界夹到上限")
        XCTAssertEqual(fold.state.seen, ["k1"])
    }

    func testTerminalTasksKeepLatest50() throws {
        let projector = try makeProjector()
        var events: [LedgerEvent] = []
        for index in 0..<55 {
            let id = String(format: "wt_%04x", index)
            events.append(workEvent(Int64(index + 1), key: "task", value: WorkTaskEvent(
                taskID: id, action: "merged", status: .merged, mergeCommit: "sha\(index)"
            ).json))
        }
        try projector.apply(events)
        let state = try projector.workState()
        XCTAssertEqual(state.tasks.count, 50, "终态只留最近 50 条")
        XCTAssertNil(state.task(id: "wt_0000"), "同 ts 按 id 排序丢最旧")
        XCTAssertNotNil(state.task(id: "wt_0036"))
        XCTAssertNotNil(state.task(id: "wt_0036"))
    }

    func testActiveTasksAreNotTrimmedAndSeenKeepsLatest200() throws {
        let projector = try makeProjector()
        var events: [LedgerEvent] = []
        for index in 0..<55 {
            let id = String(format: "wt_a%03d", index)
            events.append(workEvent(Int64(index + 1), key: "task", value: WorkTaskEvent(
                taskID: id, action: "created", status: .queued, prompt: "p\(index)"
            ).json))
        }
        let keys = (0..<250).map { "k\($0)" }
        events.append(workEvent(100, key: "seen", value: .object(["keys": .array(keys.map { .string($0) })])))
        try projector.apply(events)

        let state = try projector.workState()
        XCTAssertEqual(state.tasks.count, 55, "活跃任务全量保留")
        XCTAssertEqual(state.seen.count, WorkMetaFold.maxSeenKeys)
        XCTAssertEqual(state.seen.first, "k50")
        XCTAssertEqual(state.seen.last, "k249")
    }

    func testIncrementalApplyEqualsFullReplayAndSurvivesDbDeletion() async throws {
        let log = makeLog()
        let writer = makeWriter(log)
        let store = WorkStore(writer: writer)

        let created = try await store.appendTask(WorkTaskEvent(
            taskID: "wt_9f3a", action: "created", status: .queued, title: "演示", prompt: "做点事",
            model: "minimax-m4", repo: "/tmp/repo", branch: "mangoz/wt_9f3a",
            worktree: "/tmp/wt", baseline: "abc"
        ))
        let started = try await store.appendTask(WorkTaskEvent(taskID: "wt_9f3a", action: "started", status: .running))
        let finished = try await store.appendTask(WorkTaskEvent(
            taskID: "wt_9f3a", action: "finished", status: .needsReview,
            durationSeconds: 7, filesChanged: 1, lastResult: "完成"
        ))
        let config = try await store.appendConfig(WorkConfig(concurrency: 2, timeoutMin: 30, maxSteps: 20))
        let seen = try await store.appendSeen(["wt_9f3a"])
        let allEvents = [created, started, finished, config, seen]

        let projector = try makeProjector()
        for event in allEvents { try projector.apply(event) }
        let incrementalMeta = try XCTUnwrap(try projector.metaValue("work"))
        let incrementalState = try projector.workState()

        // 全量重放
        try projector.rebuild(from: allEvents)
        XCTAssertEqual(try projector.metaValue("work"), incrementalMeta)
        XCTAssertEqual(try projector.workState(), incrementalState)

        // 删库重开
        projector.close()
        try FileManager.default.removeItem(at: dbURL)
        let reopened = try makeProjector()
        try reopened.rebuild(from: try LedgerReader(log: log).readAll())
        XCTAssertEqual(try reopened.metaValue("work"), incrementalMeta)
        let task = try XCTUnwrap(try reopened.workTask(id: "wt_9f3a"))
        XCTAssertEqual(task.status, .needsReview)
        XCTAssertEqual(task.filesChanged, 1)
        XCTAssertEqual(try reopened.workState().seen, ["wt_9f3a"])
        XCTAssertEqual(try reopened.workState().config, WorkConfig(concurrency: 2, timeoutMin: 30, maxSteps: 20))
        reopened.close()
    }

    func testLegacyLedgerWithoutWorkEventsHasNoWorkMeta() throws {
        let projector = try makeProjector()
        try projector.apply([
            LedgerEvent(
                seq: 1, ts: ts(1), type: .system, source: .system,
                payload: SystemPayload(op: "start", detail: "").json
            ),
            LedgerEvent(
                seq: 2, ts: ts(2), type: .system, source: .system,
                payload: SystemPayload(op: "config", detail: "", key: "models", value: ModelRoutes.defaults.json).json
            ),
        ])
        XCTAssertNil(try projector.metaValue("work"), "无 work 事件不写 meta.work（旧库行为不变）")
        XCTAssertEqual(try projector.workState(), .empty)
    }

    func testPushGuardIsWrittenOnlyWhenPresentAndFoldedThrough() throws {
        let withGuard = WorkTaskEvent(taskID: "wt_1a2b", action: "created", status: .queued, pushGuard: true)
        XCTAssertEqual(withGuard.json["push_guard"], .bool(true))
        XCTAssertNil(WorkTaskEvent(taskID: "wt_1a2b", action: "created").json["push_guard"])

        let projector = try makeProjector()
        try projector.apply([
            workEvent(1, key: "task", value: WorkTaskEvent(
                taskID: "wt_1a2b", action: "created", status: .queued, prompt: "做点事", pushGuard: true
            ).json),
            workEvent(2, key: "task", value: WorkTaskEvent(taskID: "wt_1a2b", action: "started", status: .running).json),
        ])
        let task = try XCTUnwrap(try projector.workTask(id: "wt_1a2b"))
        XCTAssertEqual(task.pushGuard, true, "后续事件不清掉 push_guard")
        XCTAssertEqual(task.json["push_guard"], .bool(true))
        // 显式 false（已有用户 hook 等未装上的仓库）同样落盘
        try projector.apply([
            workEvent(3, key: "task", value: WorkTaskEvent(
                taskID: "wt_2b3c", action: "created", status: .queued, pushGuard: false
            ).json)
        ])
        XCTAssertEqual(try XCTUnwrap(try projector.workTask(id: "wt_2b3c")).pushGuard, false)
    }

    func testEmptyErrorCodeClearsPreviousFailureWhileOtherEmptyStringsAreIgnored() throws {
        let projector = try makeProjector()
        try projector.apply([
            workEvent(1, key: "task", value: WorkTaskEvent(
                taskID: "wt_fail", action: "created", status: .queued, title: "标题", prompt: "做点事"
            ).json),
            workEvent(2, key: "task", value: WorkTaskEvent(
                taskID: "wt_fail", action: "failed", status: .failed,
                errorCode: "model_error", lastResult: "模型出错"
            ).json),
        ])
        let failed = try XCTUnwrap(try projector.workTask(id: "wt_fail"))
        XCTAssertEqual(failed.errorCode, "model_error")
        XCTAssertEqual(failed.lastResult, "模型出错")

        // 空串 error_code = 显式清除；空 title/prompt 等仍忽略（不覆盖旧值）
        try projector.apply([
            workEvent(3, key: "task", value: WorkTaskEvent(
                taskID: "wt_fail", action: "resumed", status: .running, title: "", prompt: "", errorCode: ""
            ).json),
        ])
        let resumed = try XCTUnwrap(try projector.workTask(id: "wt_fail"))
        XCTAssertNil(resumed.errorCode, "error_code: \"\" 清除上次失败原因")
        XCTAssertEqual(resumed.status, .running)
        XCTAssertEqual(resumed.title, "标题", "空 title 不覆盖")
        XCTAssertEqual(resumed.prompt, "做点事", "空 prompt 不覆盖")
        XCTAssertNil(resumed.json["error_code"])
    }

    func testCorruptMetaWorkFallsBackToEmpty() throws {
        let projector = try makeProjector()
        try projector.apply([
            workEvent(1, key: "task", value: WorkTaskEvent(taskID: "wt_1", action: "created", prompt: "x").json)
        ])
        // 直接改坏 meta.work 文本
        try projector.box.execute("UPDATE meta SET value = 'not json' WHERE key = 'work';")
        XCTAssertEqual(try projector.workState(), .empty)
        XCTAssertNil(try projector.workTask(id: "wt_1"))
    }
}
