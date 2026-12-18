import XCTest
import MangoZKit
@testable import MangoZCore

private final class IDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return String(format: "t_%04x", value)
    }
}

private final class CallBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class OrderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ item: String) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }
    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private final class MockModelClient: ModelClient, @unchecked Sendable {
    typealias Handler = @Sendable (ModelRequest) async throws -> ModelResponse
    private let lock = NSLock()
    private var recorded: [ModelRequest] = []
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var requests: [ModelRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recorded.count
    }

    func complete(_ request: ModelRequest) async throws -> ModelResponse {
        record(request)
        return try await handler(request)
    }

    private func record(_ request: ModelRequest) {
        lock.lock()
        recorded.append(request)
        lock.unlock()
    }
}

final class AgentRuntimeTests: XCTestCase {
    private var root: URL!
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "mangoz-runtime-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeLog() -> EventLog {
        EventLog(directory: AppPaths.ledgerDirectory(root: root))
    }

    private func makeWriter(log: EventLog, ids: IDBox = IDBox()) -> LedgerWriter {
        LedgerWriter(log: log, clock: FixedClock(fixedDate), idGen: IDGen(turn: { ids.next() }))
    }

    private func makeProjector() throws -> Projector {
        try Projector(databaseURL: AppPaths.databaseURL(root: root))
    }

    private func makeRuntime(model: any ModelClient, writer: LedgerWriter, projector: Projector) -> AgentRuntime {
        AgentRuntime(
            root: root, writer: writer, projector: projector, model: model,
            clock: FixedClock(fixedDate)
        )
    }

    func testSendWritesThreeEventsSnapshotAndReturnsReply() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let projector = try makeProjector()
        let mock = MockModelClient { _ in
            ModelResponse(text: "早。", finishReason: "stop", usage: TokenUsage(prompt: 12, completion: 3))
        }
        let runtime = makeRuntime(model: mock, writer: writer, projector: projector)

        let result = try await runtime.send("早", channel: "s")

        XCTAssertEqual(result.turn, "t_0001")
        XCTAssertEqual(result.userSeq, 1)
        XCTAssertEqual(result.snapshotSeq, 2)
        XCTAssertEqual(result.assistantSeq, 3)
        XCTAssertEqual(result.reply, "早。")
        XCTAssertEqual(result.usage, TokenUsage(prompt: 12, completion: 3))
        XCTAssertEqual(result.ctxHash.count, 64)

        let events = try LedgerReader(log: log).readAll()
        XCTAssertEqual(events.map(\.seq), [1, 2, 3])
        XCTAssertEqual(events.map(\.type), [.userMessage, .contextSnapshot, .assistantMessage])
        XCTAssertEqual(events.map(\.source), [.user, .system, .assistant])
        XCTAssertEqual(Set(events.map(\.turn)), ["t_0001"])
        XCTAssertEqual(UserMessagePayload(json: events[0].payload), UserMessagePayload(text: "早", channel: "s"))

        let snapshot = ContextSnapshotPayload(json: events[1].payload)
        XCTAssertEqual(snapshot.hash, result.ctxHash)
        XCTAssertEqual(snapshot.systemVersion, "p1-draft")
        XCTAssertEqual(snapshot.blocks.map(\.name), ["system", "history", "current"])

        let assistant = AssistantMessagePayload(json: events[2].payload)
        XCTAssertEqual(assistant.kind, "chat")
        XCTAssertEqual(assistant.text, "早。")
        XCTAssertEqual(assistant.ctxHash, result.ctxHash)
        XCTAssertEqual(assistant.usage, TokenUsage(prompt: 12, completion: 3))
        XCTAssertEqual(assistant.grounding, .null)

        XCTAssertEqual(try projector.lastSeq(), 3)
        XCTAssertEqual(try projector.messages().map(\.role), ["user", "assistant"])
        XCTAssertEqual(try projector.messages().map(\.seq), [1, 3])

        XCTAssertEqual(mock.requests.count, 1)
        let request = try XCTUnwrap(mock.requests.first)
        XCTAssertEqual(request.model, "MiniMax-M4")
        XCTAssertFalse(request.stream)
        XCTAssertEqual(request.messages.map(\.role), ["system", "user"])
        XCTAssertEqual(request.messages[1].content, "【此刻】\(Timestamp.minuteString(from: fixedDate)) · 渠道 S\n\n【用户说】早")

        // 快照 gz 落盘且内容 == 实际发出去的 messages
        let store = SnapshotStore(directory: AppPaths.snapshotsDirectory(root: root))
        let snapshotURL = store.fileURL(forHash: result.ctxHash)
        let raw = try Data(contentsOf: snapshotURL)
        XCTAssertEqual(Array(raw.prefix(2)), [0x1F, 0x8B])
        let document = try XCTUnwrap(try store.read(hash: result.ctxHash))
        XCTAssertEqual(document.hash, result.ctxHash)
        XCTAssertEqual(document.systemVersion, "p1-draft")
        XCTAssertEqual(document.model, "MiniMax-M4")
        XCTAssertEqual(document.messages, request.messages)
        XCTAssertEqual(document.blocks, snapshot.blocks)
    }

    func testSecondTurnIncludesFirstTurnHistory() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let projector = try makeProjector()
        let mock = MockModelClient { request in
            let reply = request.messages.count == 2 ? "早。" : "在。"
            return ModelResponse(text: reply, usage: TokenUsage(prompt: 10, completion: 2))
        }
        let runtime = makeRuntime(model: mock, writer: writer, projector: projector)

        let first = try await runtime.send("早", channel: "s")
        let second = try await runtime.send("在吗", channel: "m")

        XCTAssertEqual(first.turn, "t_0001")
        XCTAssertEqual(second.turn, "t_0002")
        XCTAssertNotEqual(first.ctxHash, second.ctxHash)

        let requests = mock.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].messages.map(\.role), ["system", "user"])
        XCTAssertEqual(requests[1].messages.map(\.role), ["system", "user", "assistant", "user"])
        XCTAssertEqual(requests[1].messages[1].content, "早")
        XCTAssertEqual(requests[1].messages[2].content, "早。")
        XCTAssertEqual(requests[1].messages[3].content, "【此刻】\(Timestamp.minuteString(from: fixedDate)) · 渠道 M\n\n【用户说】在吗")

        let events = try LedgerReader(log: log).readAll()
        XCTAssertEqual(events.map(\.seq), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(events.map(\.type), [
            .userMessage, .contextSnapshot, .assistantMessage,
            .userMessage, .contextSnapshot, .assistantMessage,
        ])
        XCTAssertEqual(try projector.messages().map(\.text), ["早", "早。", "在吗", "在。"])
    }

    func testModelFailureWritesNoAssistantMessageAndNextSendIsNewTurn() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let projector = try makeProjector()
        let calls = CallBox()
        let mock = MockModelClient { _ in
            if calls.next() == 1 {
                throw ModelClientError.server(status: 500, message: "boom")
            }
            return ModelResponse(text: "好。", usage: TokenUsage(prompt: 5, completion: 2))
        }
        let runtime = makeRuntime(model: mock, writer: writer, projector: projector)

        do {
            _ = try await runtime.send("早", channel: "s")
            XCTFail("失败必须抛出")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .server(status: 500, message: "boom"))
        }

        let afterFailure = try LedgerReader(log: log).readAll()
        XCTAssertEqual(afterFailure.map(\.seq), [1, 2])
        XCTAssertEqual(afterFailure.map(\.type), [.userMessage, .contextSnapshot])
        XCTAssertEqual(try projector.messages().map(\.role), ["user"])
        XCTAssertEqual(try projector.lastSeq(), 2)
        XCTAssertEqual(calls.value, 1, "不自动重试")

        let second = try await runtime.send("再试一次", channel: "s")
        XCTAssertEqual(second.turn, "t_0002")
        XCTAssertEqual(second.userSeq, 3)
        XCTAssertEqual(second.assistantSeq, 5)
        XCTAssertEqual(calls.value, 2)

        let final = try LedgerReader(log: log).readAll()
        XCTAssertEqual(final.map(\.seq), [1, 2, 3, 4, 5])
        XCTAssertEqual(final.map(\.type), [
            .userMessage, .contextSnapshot,
            .userMessage, .contextSnapshot, .assistantMessage,
        ])
        XCTAssertEqual(mock.requests.count, 2)
        // 失败的那轮没有 assistant 消息，历史里只有用户那句
        XCTAssertEqual(mock.requests[1].messages.map(\.role), ["system", "user", "user"])
    }

    func testOnUserAppendedFiresAfterUserMessageAndBeforeModelCall() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let projector = try makeProjector()
        let order = OrderBox()
        let mock = MockModelClient { _ in
            order.append("model")
            return ModelResponse(text: "好。", usage: TokenUsage(prompt: 1, completion: 1))
        }
        let runtime = makeRuntime(model: mock, writer: writer, projector: projector)

        let result = try await runtime.send("早", channel: "m", onUserAppended: { @MainActor in
            order.append("user")
        })
        XCTAssertEqual(order.values, ["user", "model"])
        XCTAssertEqual(result.userSeq, 1)
        XCTAssertEqual(result.assistantSeq, 3)
    }

    func testEmptyReplyFromModelIsRejected() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let projector = try makeProjector()
        let mock = MockModelClient { _ in ModelResponse(text: "  \n", usage: TokenUsage()) }
        let runtime = makeRuntime(model: mock, writer: writer, projector: projector)

        do {
            _ = try await runtime.send("早", channel: "s")
            XCTFail("空回复必须抛出")
        } catch {
            XCTAssertEqual(error as? ModelClientError, .emptyReply)
        }
        let events = try LedgerReader(log: log).readAll()
        XCTAssertEqual(events.map(\.type), [.userMessage, .contextSnapshot])
    }

    func testTurnsAreSerialized() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let projector = try makeProjector()
        let mock = MockModelClient { request in
            if request.messages.count == 2 {
                try await Task.sleep(nanoseconds: 150_000_000)
            }
            return ModelResponse(text: "回\(request.messages.count)", usage: TokenUsage(prompt: 1, completion: 1))
        }
        let runtime = makeRuntime(model: mock, writer: writer, projector: projector)

        let first = Task { try await runtime.send("第一句") }
        var spins = 0
        while mock.callCount == 0 && spins < 200 {
            try await Task.sleep(nanoseconds: 5_000_000)
            spins += 1
        }
        XCTAssertEqual(mock.callCount, 1)

        let second = Task { try await runtime.send("第二句") }
        try await Task.sleep(nanoseconds: 40_000_000)

        let mid = try LedgerReader(log: log).readAll()
        XCTAssertEqual(mid.map(\.seq), [1, 2], "第一个回合没结束前，第二个回合不得落 user_message")

        let r1 = try await first.value
        let r2 = try await second.value
        XCTAssertEqual(r1.turn, "t_0001")
        XCTAssertEqual(r2.turn, "t_0002")
        XCTAssertEqual(r1.reply, "回2")
        XCTAssertEqual(r2.reply, "回4")

        let final = try LedgerReader(log: log).readAll()
        XCTAssertEqual(final.map(\.seq), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(final.map(\.type), [
            .userMessage, .contextSnapshot, .assistantMessage,
            .userMessage, .contextSnapshot, .assistantMessage,
        ])
        XCTAssertEqual(mock.requests.count, 2)
        XCTAssertEqual(mock.requests[1].messages.map(\.role), ["system", "user", "assistant", "user"])
    }

    func testProjectionFailureAfterLedgerWriteDoesNotRollbackLedger() async throws {
        let log = makeLog()
        let writer = makeWriter(log: log)
        let projector = try makeProjector()
        projector.close()
        let mock = MockModelClient { _ in ModelResponse(text: "早。", usage: TokenUsage()) }
        let runtime = makeRuntime(model: mock, writer: writer, projector: projector)

        do {
            _ = try await runtime.send("早", channel: "s")
            XCTFail("投影失败必须抛出")
        } catch {
            // expected
        }
        let events = try LedgerReader(log: log).readAll()
        XCTAssertEqual(events.map(\.seq), [1])
        XCTAssertEqual(events.map(\.type), [.userMessage])
        XCTAssertEqual(mock.requests.count, 0, "投影都失败了，不该发请求")
    }
}
