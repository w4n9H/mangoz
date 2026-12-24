import XCTest
@testable import MangoZCore

private final class FakeEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [WorkerEvent] = []
    func append(_ event: WorkerEvent) {
        lock.lock()
        items.append(event)
        lock.unlock()
    }
    var values: [WorkerEvent] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

/// P8.1：`FakeWorkerBackend`（剧本化：写文件 / noop / 失败 / 卡住 / 取消 / 越界拒绝）。
final class FakeWorkerBackendTests: XCTestCase {
    private var base: URL!
    private var worktree: URL!
    private var taskTmp: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory
            .appending(path: "mangoz-fake-\(UUID().uuidString)", directoryHint: .isDirectory)
        worktree = base.appending(path: "worktree", directoryHint: .isDirectory)
        taskTmp = base.appending(path: "tmp/wt_fake", directoryHint: .isDirectory)
        let dirs: [URL] = [worktree, taskTmp]
        for dir in dirs { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws {
        if let base { try? fm.removeItem(at: base) }
    }

    private func makeSpec(taskID: String = "wt_fake", prompt: String = "任务：假 worker") -> WorkerRunSpec {
        WorkerRunSpec(
            taskID: taskID,
            worktree: worktree,
            taskTmp: taskTmp,
            prompt: prompt,
            model: "deepseek-flash",
            thinking: .low,
            sandboxProfileURL: base.appending(path: "wt_fake.sb"),
            mainGitDir: base.appending(path: "repo/.git"),
            home: base.appending(path: "home")
        )
    }

    func testDefaultScriptWritesFileAndRecordsSpec() async throws {
        let backend = FakeWorkerBackend()
        XCTAssertEqual(backend.kind, "fake")
        let models = await backend.availableModels()
        XCTAssertEqual(models.count, 3)
        XCTAssertTrue(models.allSatisfy(\.keyConfigured))

        let events = FakeEventBox()
        let spec = makeSpec()
        let outcome = await backend.run(spec) { events.append($0) }
        XCTAssertEqual(outcome, .finished(note: "假 worker 完成"))
        XCTAssertEqual(events.values, [
            .step(1), .tool(name: "write"), .finished(note: "假 worker 完成"),
        ])
        let content = try String(
            contentsOf: worktree.appending(path: "WORKER_FAKE.md"), encoding: .utf8
        )
        XCTAssertTrue(content.contains("由假 worker 写入"))
        XCTAssertEqual(backend.recordedSpecs, [spec])
    }

    func testNoopScript() async {
        let backend = FakeWorkerBackend(script: .noop)
        let events = FakeEventBox()
        let outcome = await backend.run(makeSpec()) { events.append($0) }
        XCTAssertEqual(outcome, .finished(note: nil))
        XCTAssertEqual(events.values, [.step(1), .finished(note: nil)])
        XCTAssertFalse(fm.fileExists(atPath: worktree.appending(path: "WORKER_FAKE.md").path))
    }

    func testScriptsAreConsumedInOrderAndLastRepeats() async throws {
        let backend = FakeWorkerBackend(scripts: [
            .writeFile(path: "first.md", content: "one", note: "第一次"),
            .noop,
        ])
        let first = await backend.run(makeSpec(taskID: "wt_a")) { _ in }
        XCTAssertEqual(first, .finished(note: "第一次"))
        XCTAssertEqual(try String(contentsOf: worktree.appending(path: "first.md"), encoding: .utf8), "one")

        let second = await backend.run(makeSpec(taskID: "wt_b")) { _ in }
        XCTAssertEqual(second, .finished(note: nil))
        let third = await backend.run(makeSpec(taskID: "wt_c")) { _ in }
        XCTAssertEqual(third, .finished(note: nil), "多剧本用完后重复最后一个")
        XCTAssertEqual(backend.recordedSpecs.map(\.taskID), ["wt_a", "wt_b", "wt_c"])
    }

    func testFailScript() async {
        let backend = FakeWorkerBackend(script: .fail(code: "model_error", reason: "炸了"))
        let events = FakeEventBox()
        let outcome = await backend.run(makeSpec()) { events.append($0) }
        XCTAssertEqual(outcome, .failed(code: "model_error", reason: "炸了"))
        XCTAssertEqual(events.values, [.step(1)])
        XCTAssertEqual(backend.recordedSpecs.count, 1)
    }

    func testWriteFileRejectsEscapePaths() async {
        let parent = FakeWorkerBackend(script: .writeFile(path: "../evil.txt", content: "x", note: nil))
        let escaped = await parent.run(makeSpec()) { _ in }
        guard case .failed(let code, let reason) = escaped else {
            return XCTFail("应失败：\(escaped)")
        }
        XCTAssertEqual(code, "worktree_failed")
        XCTAssertTrue(reason.contains("越界"))
        XCTAssertFalse(fm.fileExists(atPath: base.appending(path: "evil.txt").path))

        let absolute = FakeWorkerBackend(script: .writeFile(path: "/tmp/mangoz-fake-evil.txt", content: "x", note: nil))
        let absOutcome = await absolute.run(makeSpec()) { _ in }
        guard case .failed(let absCode, _) = absOutcome else {
            return XCTFail("应失败：\(absOutcome)")
        }
        XCTAssertEqual(absCode, "worktree_failed")
        XCTAssertFalse(fm.fileExists(atPath: "/tmp/mangoz-fake-evil.txt"))
        XCTAssertFalse(fm.fileExists(atPath: worktree.appending(path: "tmp/mangoz-fake-evil.txt").path), "绝对路径直接拒，不当相对路径落进 worktree")
    }

    func testWriteFileCreatesParentDirectories() async throws {
        let backend = FakeWorkerBackend(script: .writeFile(path: "nested/dir/out.md", content: "hi", note: nil))
        let outcome = await backend.run(makeSpec()) { _ in }
        XCTAssertEqual(outcome, .finished(note: nil))
        XCTAssertEqual(
            try String(contentsOf: worktree.appending(path: "nested/dir/out.md"), encoding: .utf8),
            "hi"
        )
    }

    func testCancelBeforeRunReturnsCancelled() async {
        let backend = FakeWorkerBackend(script: .noop)
        await backend.cancel(taskID: "wt_fake")
        let events = FakeEventBox()
        let outcome = await backend.run(makeSpec()) { events.append($0) }
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertTrue(events.values.isEmpty)
    }

    func testCancelDuringHangReturnsCancelled() async {
        let backend = FakeWorkerBackend(script: .hang)
        let start = Date()
        let task = Task { await backend.run(self.makeSpec()) { _ in } }
        try? await Task.sleep(for: .milliseconds(80))
        await backend.cancel(taskID: "wt_fake")
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)
    }
}
