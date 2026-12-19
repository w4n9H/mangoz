import XCTest
import Darwin
import MangoZKit
@testable import MangoZCore

private final class CancelTurnIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return String(format: "t_%04x", value)
    }
}

/// 第一次请求永远卡住（直到被取消）；之后的请求正常回一句。
private final class HangingModelClient: ModelClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return _count
    }

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        lock.lock()
        _count += 1
        let index = _count
        lock.unlock()
        if index == 1 {
            try await Task.sleep(nanoseconds: 30_000_000_000)
        }
        return ModelResponse(text: "好。", usage: TokenUsage(prompt: 1, completion: 1))
    }
}

/// 第一步回一个 `shell.run` 工具调用（读类：`cat <fifo>` 会一直阻塞），第二步正常回话。
private final class ShellToolModelClient: ModelClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    private let arguments: String

    init(arguments: String) {
        self.arguments = arguments
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return _count
    }

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        lock.lock()
        _count += 1
        let index = _count
        lock.unlock()
        if index == 1 {
            return ModelResponse(
                text: "", finishReason: "tool_calls", usage: TokenUsage(prompt: 1, completion: 1),
                toolCalls: [ModelToolCall(id: "c1", name: "shell.run", arguments: arguments)]
            )
        }
        return ModelResponse(text: "不该到这。", usage: TokenUsage(prompt: 1, completion: 1))
    }
}

/// P3.4：取消（`cancelCurrentTurn`）——模型 await 中取消 / 工具执行中取消（杀进程组 + `tool_result(cancelled)`）；取消后不写 assistant。
final class CancelTests: XCTestCase {
    private var base: URL!
    private var home: URL!
    private var work: URL!
    private var log: EventLog!
    private var turnIDs: CancelTurnIDBox!
    private var writer: LedgerWriter!
    private var projector: Projector!
    private var reader: LedgerReader!
    private var persona: PersonaSpec!
    private let fixedDate = Date(timeIntervalSince1970: 1_800_100_000)

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-cancel-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = base.appending(path: "home", directoryHint: .isDirectory)
        work = base.appending(path: "work", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        persona = try TestFixtures.loadPersona()

        let ids = CancelTurnIDBox()
        turnIDs = ids
        log = EventLog(directory: base.appending(path: "ledger", directoryHint: .isDirectory))
        writer = LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { ids.next() }))
        projector = try Projector(databaseURL: base.appending(path: "db/mangoz.sqlite"))
        reader = LedgerReader(log: log)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func makeRuntime(model: any ModelClient) -> AgentRuntime {
        let executor = ToolExecutor(
            writer: writer, reader: reader, projector: projector,
            clock: FixedClock(fixedDate),
            idGen: IDGen(turn: { "t_0001" }, entity: { $0 + "0000abcd" }),
            home: home, workspaceRoots: [work],
            deepSeekKeyProvider: { nil },
            webRetry: .immediate(), approvalTTL: 1800
        )
        return AgentRuntime(
            root: base, writer: writer, projector: projector, model: model,
            clock: FixedClock(fixedDate), persona: persona,
            tools: executor, deepSeekKeyProvider: { nil }
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 4,
        _ condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    func testCancelDuringModelAwaitStopsTurnAndReleasesGate() async throws {
        let mock = HangingModelClient()
        let runtime = makeRuntime(model: mock)
        let task = Task { try await runtime.send("早", channel: "s") }
        let started = await waitUntil { mock.count == 1 }
        XCTAssertTrue(started, "模型请求应已发出")

        await runtime.cancelCurrentTurn()
        do {
            _ = try await task.value
            XCTFail("取消必须抛出")
        } catch {
            XCTAssertEqual(error as? AgentRuntimeError, .cancelled)
        }
        XCTAssertEqual(mock.count, 1, "取消后不再进入下一步（没有重试 / 第二次请求）")

        let events = try reader.readAll()
        XCTAssertEqual(events.map(\.type), [.userMessage, .contextSnapshot], "取消后无 assistant_message / 无半条回复")
        XCTAssertEqual(try projector.messages().map(\.role), ["user"])

        // 空转取消是无害的；并且串行闸已释放，下一回合能正常跑完
        await runtime.cancelCurrentTurn()
        let next = try await runtime.send("还在吗", channel: "s")
        XCTAssertEqual(next.reply, "好。")
        XCTAssertEqual(next.turn, "t_0002")
        XCTAssertEqual(next.userSeq, 3)
        XCTAssertEqual(next.assistantSeq, 5)
        let final = try reader.readAll()
        XCTAssertEqual(final.map(\.seq), [1, 2, 3, 4, 5])
        XCTAssertEqual(final.map(\.type), [
            .userMessage, .contextSnapshot,
            .userMessage, .contextSnapshot, .assistantMessage,
        ])
    }

    func testCancelDuringShellToolKillsProcessAndWritesCancelledResult() async throws {
        let fifo = work.appending(path: "blocked.fifo")
        XCTAssertEqual(mkfifo(fifo.path, S_IRUSR | S_IWUSR), 0, "创建 FIFO 失败")
        let args = "{\"command\":\"cat blocked.fifo\",\"cwd\":\"\(work.path)\"}"
        let mock = ShellToolModelClient(arguments: args)
        let runtime = makeRuntime(model: mock)

        let startedAt = Date()
        let task = Task { try await runtime.send("看住它", channel: "s") }
        let hasCall = await waitUntil {
            guard let events = try? self.reader.readAll() else { return false }
            return events.contains { $0.type == .toolCall }
        }
        XCTAssertTrue(hasCall, "tool_call 应已落账")
        // 给子进程一点时间真正起起来（cat 会阻塞在 FIFO 上直到有写端）
        try await Task.sleep(for: .milliseconds(250))
        await runtime.cancelCurrentTurn()

        do {
            _ = try await task.value
            XCTFail("取消必须抛出")
        } catch {
            XCTAssertEqual(error as? AgentRuntimeError, .cancelled)
        }
        let elapsed = Date().timeIntervalSince(startedAt)
        XCTAssertLessThan(elapsed, 4, "取消要杀掉子进程，不能傻等 30 秒工具超时 / 永远卡住")

        let events = try reader.readAll()
        XCTAssertEqual(events.map(\.type), [.userMessage, .contextSnapshot, .toolCall, .toolResult])
        let output = ToolResultPayload(json: events[3].payload)
        XCTAssertEqual(output.callID, "c1")
        XCTAssertEqual(output.tool, "shell.run")
        XCTAssertEqual(output.status, .cancelled)
        XCTAssertEqual(output.errorKind, .cancelled)
        XCTAssertEqual(output.message, "已停止")
        XCTAssertEqual(events[3].originSeq, events[2].seq)
        XCTAssertFalse(events.contains { $0.type == .assistantMessage }, "取消不写 done / 半条回复")
        XCTAssertEqual(mock.count, 1, "取消后不再请求下一步")
    }
}
