import XCTest
import MangoZKit
@testable import MangoZCore

/// P3.3：后台任务登记表（内存）+ `job`（P7.6 合并：`action: start / status / cancel`）通过闸门的行为。
final class JobToolsTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-jobs-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: base.appending(path: "home", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: base.appending(path: "work", directoryHint: .isDirectory), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func waitUntil(timeout: TimeInterval = 4, _ condition: @escaping @Sendable () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return false
    }

    func testRegistryStartsStatusAndReportsOutput() async throws {
        let registry = JobRegistry(idGen: IDGen(turn: { "t_0001" }, entity: { $0 + "1234abcd" }))
        let id = try await registry.start(command: "echo job-hello", cwd: base)
        XCTAssertTrue(id.hasPrefix("job_"), id)
        let exited = await waitUntil { await registry.status(id)?.state != "running" }
        XCTAssertTrue(exited, "任务应在超时内退出")
        let fetched = await registry.status(id)
        let job = try XCTUnwrap(fetched)
        XCTAssertEqual(job.state, "exited")
        XCTAssertEqual(job.exitCode, 0)
        XCTAssertTrue(job.output.contains("job-hello"), job.output)
        let count = await registry.count()
        XCTAssertEqual(count, 1)

        let unknown = await registry.status("job_missing")
        XCTAssertNil(unknown)
        XCTAssertTrue(JobRegistry.statusText(for: nil).contains("任务不在了"))
        XCTAssertTrue(JobRegistry.statusText(for: job).contains("job-hello"))
        XCTAssertTrue(JobRegistry.statusText(for: job).contains("exited"))
    }

    func testRegistryCancelsRunningJob() async throws {
        let registry = JobRegistry()
        let id = try await registry.start(command: "sleep 5", cwd: base)
        let cancelled = await registry.cancel(id)
        XCTAssertTrue(cancelled)
        let stopped = await waitUntil { await registry.status(id)?.state != "running" }
        XCTAssertTrue(stopped, "取消后应很快退出")
        let fetched = await registry.status(id)
        let job = try XCTUnwrap(fetched)
        XCTAssertEqual(job.state, "cancelled")
        // 重复取消 / 取消不存在
        let again = await registry.cancel(id)
        XCTAssertFalse(again)
        let missing = await registry.cancel("job_missing")
        XCTAssertFalse(missing)
    }

    // MARK: - 通过执行器

    private func makeExecutor() throws -> (ToolExecutor, Projector, LedgerReader, JobRegistry) {
        let log = EventLog(directory: base.appending(path: "ledger", directoryHint: .isDirectory))
        let clock = FixedClock(Date(timeIntervalSince1970: 1_800_000_000))
        let writer = LedgerWriter(log: log, clock: clock, idGen: IDGen(turn: { "t_0001" }))
        let projector = try Projector(databaseURL: base.appending(path: "db/mangoz.sqlite"))
        let reader = LedgerReader(log: log)
        let jobs = JobRegistry()
        let executor = ToolExecutor(
            writer: writer, reader: reader, projector: projector, clock: clock,
            idGen: IDGen(turn: { "t_0001" }, entity: { $0 + "0000abcd" }),
            home: base.appending(path: "home", directoryHint: .isDirectory),
            workspaceRoots: [base.appending(path: "work", directoryHint: .isDirectory)],
            deepSeekKeyProvider: { nil }, webRetry: .immediate(),
            jobs: jobs
        )
        return (executor, projector, reader, jobs)
    }

    func testJobStartRequiresApprovalAndDoesNotLaunch() async throws {
        let (executor, projector, reader, jobs) = try makeExecutor()
        let execution = try await executor.execute(
            callID: "call_1", tool: "job",
            arguments: .object([
                "action": .string("start"),
                "command": .string("echo should-not-run"), "cwd": .string("."),
            ]),
            turn: "t_0001"
        )
        XCTAssertEqual(execution.status, .pendingApproval)
        let approval = try XCTUnwrap(try projector.approvals().last)
        XCTAssertEqual(approval.tool, "job")
        XCTAssertTrue(approval.preview.lines.contains { $0.contains("echo should-not-run") })
        let count = await jobs.count()
        XCTAssertEqual(count, 0, "出卡阶段不能起进程")
        let events = try reader.readAll()
        XCTAssertEqual(events.map(\.type), [.toolCall, .toolResult, .approval])
    }

    func testJobRejectsBadActionAndMissingArgs() async throws {
        let (executor, _, _, jobs) = try makeExecutor()
        let badAction = try await executor.execute(
            callID: "call_1", tool: "job",
            arguments: .object(["action": .string("restart")]), turn: "t_0001"
        )
        XCTAssertEqual(badAction.status, .error)
        XCTAssertEqual(badAction.errorKind, .toolInvalidArgs)
        let noCommand = try await executor.execute(
            callID: "call_2", tool: "job",
            arguments: .object(["action": .string("start")]), turn: "t_0001"
        )
        XCTAssertEqual(noCommand.status, .error)
        XCTAssertEqual(noCommand.errorKind, .toolInvalidArgs)
        let noID = try await executor.execute(
            callID: "call_3", tool: "job",
            arguments: .object(["action": .string("status")]), turn: "t_0001"
        )
        XCTAssertEqual(noID.status, .error)
        XCTAssertEqual(noID.errorKind, .toolInvalidArgs)
        let count = await jobs.count()
        XCTAssertEqual(count, 0)
    }

    func testJobStatusAndCancelUnknownReportsGone() async throws {
        let (executor, _, _, _) = try makeExecutor()
        let status = try await executor.execute(
            callID: "call_1", tool: "job",
            arguments: .object(["action": .string("status"), "job_id": .string("job_missing")]),
            turn: "t_0001"
        )
        XCTAssertEqual(status.status, .ok)
        XCTAssertTrue(status.content.contains("任务不在了"), status.content)
        XCTAssertNil(status.approvalID)

        let cancel = try await executor.execute(
            callID: "call_2", tool: "job",
            arguments: .object(["action": .string("cancel"), "job_id": .string("job_missing")]),
            turn: "t_0001"
        )
        XCTAssertEqual(cancel.status, .error)
        XCTAssertEqual(cancel.errorKind, .toolFailed)
        XCTAssertTrue(cancel.message?.contains("任务不在了") ?? false, cancel.message ?? "")
    }

    func testJobStatusReportsRunningJob() async throws {
        let (executor, _, _, jobs) = try makeExecutor()
        let id = try await jobs.start(command: "echo job-ok", cwd: base)
        let deadline = Date().addingTimeInterval(4)
        var state = ""
        while Date() < deadline {
            state = await jobs.status(id)?.state ?? ""
            if state != "running" { break }
            try? await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(state, "exited")
        let status = try await executor.execute(
            callID: "call_1", tool: "job",
            arguments: .object(["action": .string("status"), "job_id": .string(id)]),
            turn: "t_0001"
        )
        XCTAssertEqual(status.status, .ok)
        XCTAssertTrue(status.content.contains("job-ok"), status.content)
        XCTAssertTrue(status.modelContent.contains("<untrusted source=\"job_status\">"), status.modelContent)
    }
}
