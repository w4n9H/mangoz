import XCTest
@testable import MangoZCore

private final class BackendMockClient: ModelClient, @unchecked Sendable {
    typealias Handler = @Sendable (ModelRequest) async throws -> ModelResponse
    private let lock = NSLock()
    private var recorded: [ModelRequest] = []
    private let handler: Handler

    init(_ handler: @escaping Handler) {
        self.handler = handler
    }

    var requests: [ModelRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        lock.lock()
        recorded.append(request)
        lock.unlock()
        return try await handler(request)
    }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// P8.1：`WorkerModelCatalog` + `NativeWorkerBackend`（key / 沙箱 fail closed / 思考档 / 取消）。
final class WorkerBackendTests: XCTestCase {
    private var base: URL!
    private var worktree: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory
            .appending(path: "mangoz-backend-\(UUID().uuidString)", directoryHint: .isDirectory)
        worktree = base.appending(path: "worktree", directoryHint: .isDirectory)
        try fm.createDirectory(at: worktree, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? fm.removeItem(at: base) }
    }

    private func makeSpec(
        taskID: String = "wt_native", model: String = "deepseek-flash", thinking: ThinkingLevel? = .low
    ) -> WorkerRunSpec {
        WorkerRunSpec(
            taskID: taskID,
            worktree: worktree,
            taskTmp: base.appending(path: "tmp/\(taskID)"),
            prompt: "任务：测试\n\n做点事",
            model: model,
            thinking: thinking,
            sandboxProfileURL: base.appending(path: "sandbox/\(taskID).sb"),
            mainGitDir: base.appending(path: "repo/.git"),
            home: base.appending(path: "home")
        )
    }

    // MARK: - 模型目录

    func testCatalogOptionsAndRequestIDs() {
        XCTAssertEqual(WorkerModelCatalog.all.map(\.id), ["deepseek-flash", "minimax-m3.1-flash", "minimax-m4"])
        XCTAssertEqual(WorkerModelCatalog.defaultModelID, "deepseek-flash")
        let flash = WorkerModelCatalog.option(forID: "deepseek-flash")
        XCTAssertEqual(flash?.displayName, "DeepSeek-Flash")
        XCTAssertEqual(WorkerModelCatalog.option(forID: "minimax-m3.1-flash")?.displayName, "MiniMax-M3.1-Flash")
        XCTAssertEqual(WorkerModelCatalog.option(forID: "minimax-m4")?.displayName, "MiniMax-M4")
        XCTAssertEqual(flash?.requestID, "DeepSeek-Flash")
        XCTAssertEqual(flash?.badge, "Flash")
        XCTAssertEqual(flash?.thinking, ModelCatalog.deepSeekFlash.defaultThinking)
        XCTAssertEqual(WorkerModelCatalog.option(forID: "minimax-m4")?.requestID, "MiniMax-M4")
        XCTAssertEqual(WorkerModelCatalog.option(forID: "minimax-m3.1-flash")?.requestID, "MiniMax-M3.1-Flash")
        XCTAssertNil(WorkerModelCatalog.option(forID: "MiniMax-M4"))
        for option in WorkerModelCatalog.all {
            XCTAssertEqual(WorkerModelCatalog.id(forRequestID: option.requestID), option.id)
            XCTAssertNotNil(ModelCatalog.spec(requestID: option.requestID))
        }
        XCTAssertNil(WorkerModelCatalog.id(forRequestID: "MiniMax-M3"))
        let configured = flash?.with(keyConfigured: true)
        XCTAssertEqual(configured?.keyConfigured, true)
        XCTAssertEqual(configured?.id, flash?.id)
        XCTAssertEqual(configured?.with(thinking: .off).thinking, .off)
        XCTAssertEqual(configured?.json["configured"], .bool(true))
        XCTAssertEqual(configured?.json["thinking"], .string("low"))
    }

    func testDefaultSelectionFromRoutes() {
        let defaults = WorkerModelCatalog.defaultSelection(from: .defaults)
        XCTAssertEqual(defaults.modelID, "deepseek-flash")
        XCTAssertEqual(defaults.thinking, .low)

        var custom = ModelRoutes.defaults
        custom[.worker] = ModelRoute(model: "MiniMax-M4", thinking: .high)
        let m4 = WorkerModelCatalog.defaultSelection(from: custom)
        XCTAssertEqual(m4.modelID, "minimax-m4")
        XCTAssertEqual(m4.thinking, .high)

        var unknownModel = ModelRoutes.defaults
        unknownModel[.worker] = ModelRoute(model: "MiniMax-M3", thinking: .low)
        let fallback = WorkerModelCatalog.defaultSelection(from: unknownModel)
        XCTAssertEqual(fallback.modelID, "deepseek-flash")
        XCTAssertEqual(fallback.thinking, .low)

        var unsupportedThinking = ModelRoutes.defaults
        unsupportedThinking[.worker] = ModelRoute(model: "MiniMax-M4", thinking: .off)
        let thinkingFallback = WorkerModelCatalog.defaultSelection(from: unsupportedThinking)
        XCTAssertEqual(thinkingFallback.modelID, "deepseek-flash")
        XCTAssertEqual(thinkingFallback.thinking, .low)
    }

    // MARK: - NativeWorkerBackend

    func testAvailableModelsDependsOnKey() async {
        let client = BackendMockClient { _ in ModelResponse(text: "x", finishReason: "stop") }
        let withoutKey = NativeWorkerBackend(client: client, keyAvailable: { false }, probe: { SandboxStatus(available: true) })
        let none = await withoutKey.availableModels()
        XCTAssertTrue(none.isEmpty)

        let withKey = NativeWorkerBackend(client: client, keyAvailable: { true }, probe: { SandboxStatus(available: true) })
        let all = await withKey.availableModels()
        XCTAssertEqual(all.map(\.id), ["deepseek-flash", "minimax-m3.1-flash", "minimax-m4"])
        XCTAssertTrue(all.allSatisfy(\.keyConfigured))
    }

    func testRunUnknownModelFailsWithoutCallingClient() async {
        let client = BackendMockClient { _ in
            XCTFail("不应调用模型")
            return ModelResponse(text: "x", finishReason: "stop")
        }
        let backend = NativeWorkerBackend(client: client, keyAvailable: { true }, probe: { SandboxStatus(available: true) })
        let outcome = await backend.run(makeSpec(model: "nope")) { _ in }
        guard case .failed(let code, let reason) = outcome else {
            return XCTFail("应失败：\(outcome)")
        }
        XCTAssertEqual(code, "model_unavailable")
        XCTAssertTrue(reason.contains("未知 worker 模型"))
        XCTAssertTrue(client.requests.isEmpty)
    }

    func testRunWithoutKeyFailsModelUnavailable() async {
        let probeCalled = FlagBox()
        let client = BackendMockClient { _ in
            XCTFail("不应调用模型")
            return ModelResponse(text: "x", finishReason: "stop")
        }
        let backend = NativeWorkerBackend(
            client: client,
            keyAvailable: { false },
            probe: {
                probeCalled.set()
                return SandboxStatus(available: true)
            }
        )
        let outcome = await backend.run(makeSpec()) { _ in }
        guard case .failed(let code, let reason) = outcome else {
            return XCTFail("应失败：\(outcome)")
        }
        XCTAssertEqual(code, "model_unavailable")
        XCTAssertTrue(reason.contains("key"))
        XCTAssertFalse(probeCalled.isSet)
        XCTAssertTrue(client.requests.isEmpty)
    }

    func testRunFailsClosedWhenSandboxUnavailable() async {
        let client = BackendMockClient { _ in
            XCTFail("沙箱不可用时不应调用模型")
            return ModelResponse(text: "x", finishReason: "stop")
        }
        let backend = NativeWorkerBackend(
            client: client,
            keyAvailable: { true },
            probe: { SandboxStatus(available: false, reason: "sandbox_apply: Operation not permitted") },
            allowNoSandbox: false
        )
        var events: [WorkerEvent] = []
        let outcome = await backend.run(makeSpec()) { events.append($0) }
        guard case .failed(let code, let reason) = outcome else {
            return XCTFail("应失败：\(outcome)")
        }
        XCTAssertEqual(code, "sandbox_unavailable")
        XCTAssertTrue(reason.contains("sandbox_apply: Operation not permitted"))
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(client.requests.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: base.appending(path: "sandbox/wt_native.sb").path), "未写 profile")
    }

    func testRunSuccessWithInjectedProbeWritesProfileAndUsesRoute() async throws {
        let client = BackendMockClient { _ in
            ModelResponse(text: "干完了", finishReason: "stop", usage: TokenUsage(prompt: 10, completion: 5))
        }
        let backend = NativeWorkerBackend(
            client: client,
            keyAvailable: { true },
            probe: { SandboxStatus(available: true) },
            allowNoSandbox: false
        )
        let spec = makeSpec(thinking: .off)
        var events: [WorkerEvent] = []
        let outcome = await backend.run(spec) { events.append($0) }
        XCTAssertEqual(outcome, .finished(note: "干完了"))
        XCTAssertEqual(events, [.step(1), .finished(note: "干完了")])

        let request = try XCTUnwrap(client.requests.first)
        XCTAssertEqual(request.model, "DeepSeek-Flash", "稳定 id 映射到请求 id")
        XCTAssertEqual(request.thinking, .off, "spec 里该模型支持的思考档优先")
        XCTAssertEqual(request.messages.first?.content, WorkPrompt.systemPrompt(role: "general"))

        let profileURL = base.appending(path: "sandbox/wt_native.sb")
        XCTAssertTrue(fm.fileExists(atPath: profileURL.path), "sandboxed 时写 profile")
        let profileText = try String(contentsOf: profileURL, encoding: .utf8)
        XCTAssertTrue(profileText.contains("(deny file-write*)"))
        XCTAssertTrue(profileText.contains(worktree.resolvingSymlinksInPath().path))
        XCTAssertTrue(fm.fileExists(atPath: base.appending(path: "tmp/wt_native").path), "任务 TMPDIR 已建")

        // tokens 已清理：完成后再 cancel 不炸
        await backend.cancel(taskID: "wt_native")
    }

    func testRunUnsupportedThinkingFallsBackToModelDefault() async throws {
        let client = BackendMockClient { _ in ModelResponse(text: "ok", finishReason: "stop") }
        let backend = NativeWorkerBackend(
            client: client, keyAvailable: { true }, probe: { SandboxStatus(available: true) }, allowNoSandbox: true
        )
        let outcome = await backend.run(makeSpec(model: "minimax-m4", thinking: .off)) { _ in }
        XCTAssertEqual(outcome, .finished(note: "ok"))
        XCTAssertEqual(client.requests.first?.thinking, .medium, "M4 不支持 off → 回落模型默认 medium")
    }

    func testRunM4UsesMediumThinkingByDefault() async throws {
        let client = BackendMockClient { _ in ModelResponse(text: "ok", finishReason: "stop") }
        let backend = NativeWorkerBackend(
            client: client, keyAvailable: { true }, probe: { SandboxStatus(available: true) }, allowNoSandbox: true
        )
        let outcome = await backend.run(makeSpec(model: "minimax-m4", thinking: nil)) { _ in }
        XCTAssertEqual(outcome, .finished(note: "ok"))
        let request = try XCTUnwrap(client.requests.first)
        XCTAssertEqual(request.model, "MiniMax-M4")
        XCTAssertEqual(request.thinking, .medium)
    }

    func testRunAllowNoSandboxSkipsProbeAndProfile() async {
        let probeCalled = FlagBox()
        let client = BackendMockClient { _ in ModelResponse(text: "ok", finishReason: "stop") }
        let backend = NativeWorkerBackend(
            client: client,
            keyAvailable: { true },
            probe: {
                probeCalled.set()
                return SandboxStatus(available: false, reason: "x")
            },
            allowNoSandbox: true
        )
        let outcome = await backend.run(makeSpec()) { _ in }
        XCTAssertEqual(outcome, .finished(note: "ok"))
        XCTAssertFalse(probeCalled.isSet, "MANGOZ_WORK_NO_SANDBOX=1 调试钩子跳过自检")
        XCTAssertFalse(fm.fileExists(atPath: base.appending(path: "sandbox/wt_native.sb").path))
        XCTAssertTrue(fm.fileExists(atPath: base.appending(path: "tmp/wt_native").path))
    }

    func testCancelDuringRunStopsLoop() async {
        let client = BackendMockClient { _ in
            try await Task.sleep(for: .seconds(5))
            return ModelResponse(text: "不该到这里", finishReason: "stop")
        }
        let backend = NativeWorkerBackend(
            client: client, keyAvailable: { true }, probe: { SandboxStatus(available: true) }, allowNoSandbox: true
        )
        let start = Date()
        let task = Task { await backend.run(self.makeSpec()) { _ in } }
        try? await Task.sleep(for: .milliseconds(80))
        await backend.cancel(taskID: "wt_native")
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3.0)
    }

    // MARK: - 联网工具注入（P8.3+）

    func testWebToolsOfferedOnlyWhenDeepSeekKeyPresent() async throws {
        let client = BackendMockClient { _ in ModelResponse(text: "ok", finishReason: "stop") }
        let withWeb = NativeWorkerBackend(
            client: client, keyAvailable: { true }, webKeyProvider: { "sk-ds" },
            probe: { SandboxStatus(available: true) }, allowNoSandbox: true
        )
        let withOutcome = await withWeb.run(makeSpec(taskID: "wt_web")) { _ in }
        XCTAssertEqual(withOutcome, .finished(note: "ok"))
        let withRequest = try XCTUnwrap(client.requests.last)
        XCTAssertEqual(withRequest.tools.count, 8)
        XCTAssertTrue(withRequest.messages[0].content.contains("web_search / web_fetch"), withRequest.messages[0].content)

        let noWeb = NativeWorkerBackend(
            client: client, keyAvailable: { true }, webKeyProvider: { nil },
            probe: { SandboxStatus(available: true) }, allowNoSandbox: true
        )
        let noOutcome = await noWeb.run(makeSpec(taskID: "wt_noweb")) { _ in }
        XCTAssertEqual(noOutcome, .finished(note: "ok"))
        let noRequest = try XCTUnwrap(client.requests.last)
        XCTAssertEqual(noRequest.tools.count, 6)
        XCTAssertEqual(noRequest.messages[0].content, WorkPrompt.systemPrompt(role: "general"))
    }
}
